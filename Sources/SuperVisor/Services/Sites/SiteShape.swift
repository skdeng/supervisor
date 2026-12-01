import Foundation

/// How a granted site's page fills in over time, as counts: what a read returned, then what the
/// same page held at each look until `duration` had passed since its load began.
///
/// It reaches a page as a run does: the grant's start page, then offered links only, at most
/// `SiteAccess.linksPerVisit` of them, each loaded by its address under the grant's navigation
/// policy. At a start page that does not show the session signed in it follows nothing, and
/// watches that page for `duration` for one that shows it late. **It never signs
/// in and never writes to the site registry**, so it cannot use up a sign-in attempt or mark a
/// site as needing the person.
///
/// Nothing a page wrote is kept: every value is a count, a flag, a status, or a timing. The page
/// can still influence them (its scripts decide what it holds), so they are measurements for a
/// person to read.
@MainActor
enum SiteShape {
    /// How a measurement ended.
    enum Outcome: String, Sendable {
        case measured
        /// The start page does not show the grant's session signed in. A session held
        /// only in another process's memory may not be visible here, so this does not show it
        /// has ended.
        case signedOut
        /// No offered link on the page matched the one asked for.
        case linkNotFound
        case tooManyLinks
        /// A load failed or left the site's hosts; `Report.failure` names which.
        case failed
    }

    /// What one read returned: the wait a run gets, and what it would have been given.
    struct Read: Equatable, Sendable {
        let seconds: Double
        let status: Int?
        let textLength: Int
        let offeredLinks: Int
        let asksForSignIn: Bool?
        let hasChallenge: Bool?
        let condition: PageCondition?
    }

    /// One look at the last page reached, after its read.
    struct Look: Equatable, Sendable {
        /// Seconds since the page's load began.
        let seconds: Double
        /// Whether the page answered. Every count is zero when it did not.
        let answered: Bool
        var complete = false
        /// The length of the text a read takes (`innerText` of the body).
        var textLength = 0
        /// The length of all the body's text, hidden text included, scripts and styles left out.
        var allTextLength = 0
        var elements = 0
        var links = 0
        var frames = 0
        /// Frames at least 200 by 100 points that are displayed.
        var largeFrames = 0
        /// Visible text length of the frames whose document the page may read.
        var readableFrameTextLength = 0
        /// Elements with an open shadow root. A closed one cannot be seen.
        var openShadowRoots = 0
        /// The length of the text in open shadow roots, scripts and styles left out.
        var shadowTextLength = 0
        var resources = 0
    }

    struct Report: Equatable, Sendable {
        var outcome = Outcome.measured
        var failure: String?
        /// The start page's read, then one for each link followed.
        var reads: [Read] = []
        var looks: [Look] = []
        /// For `signedOut`, the seconds since the load began at the first look that found the
        /// start page showing the session signed in; nil when none did.
        var signedInAfter: Double?
        var status: Int?
        /// Whether the last page asks for a sign-in, or shows a challenge, at the last look.
        var asksForSignIn: Bool?
        var hasChallenge: Bool?
    }

    /// Measures the page reached from the start page of `grant` through `links`.
    static func measure(
        grant: SiteGrant,
        links: [String],
        browser: SiteBrowser,
        duration: Duration = .seconds(30),
        interval: Duration = .seconds(1)
    ) async -> Report {
        var report = Report()
        guard links.count <= SiteAccess.linksPerVisit else {
            report.outcome = .tooManyLinks
            return report
        }
        let broker = SignInBroker(browser: browser)
        do {
            var began = ContinuousClock.now
            var page = try await browser.open(grant.startURL)
            let loadedSignedIn = SignInRules.isSignedIn(page: try await broker.probe(), grant: grant)
            if loadedSignedIn { page = try await browser.readFilledIn() }
            var opened = ContinuousClock.now - began
            let start = try await broker.probe()
            report.reads.append(read(page, after: opened, probe: start, browser: browser))
            guard loadedSignedIn, !SignInRules.requestsSignIn(page: start, grant: grant) else {
                report.outcome = .signedOut
                try await watch(
                    browser, since: began, for: duration, every: interval, into: &report,
                    signedInTo: grant
                )
                return report
            }
            for wanted in links {
                guard let link = link(wanted, in: page.links) else {
                    report.outcome = .linkNotFound
                    return report
                }
                began = ContinuousClock.now
                _ = try await browser.open(link.url)
                page = try await browser.readFilledIn()
                opened = ContinuousClock.now - began
                report.reads.append(read(page, after: opened, probe: try? await broker.probe(), browser: browser))
            }

            try await watch(browser, since: began, for: duration, every: interval, into: &report)

            report.status = browser.mainFrameStatus
            let last = try? await broker.probe()
            report.asksForSignIn = last.map(SignInRules.asksForSignIn)
            report.hasChallenge = last?.hasChallenge
        } catch {
            report.outcome = .failed
            report.failure = (error as? SiteBrowser.Failure)?.caseName ?? "unexpected"
        }
        return report
    }

    /// The first offered link `wanted` names: by the path of its address when `wanted` begins
    /// with a slash, else by its text in any case.
    static func link(_ wanted: String, in links: [PageLink]) -> PageLink? {
        if wanted.hasPrefix("/") {
            return links.first { $0.url.path(percentEncoded: false) == wanted }
        }
        return links.first { $0.text.caseInsensitiveCompare(wanted) == .orderedSame }
    }

    /// Looks at the open page until `duration` has passed since `began`, and once more. Given a
    /// grant, it also notes when the page first shows that grant's session signed in. A look
    /// takes a script's failure as a page that did not answer, so a browser that has closed is
    /// told apart here, and ends the watch.
    private static func watch(
        _ browser: SiteBrowser,
        since began: ContinuousClock.Instant,
        for duration: Duration,
        every interval: Duration,
        into report: inout Report,
        signedInTo grant: SiteGrant? = nil
    ) async throws {
        let broker = SignInBroker(browser: browser)
        var isLast = false
        while true {
            let look = await look(at: browser, since: began)
            if browser.isClosed { throw SiteBrowser.Failure.closed }
            report.looks.append(look)
            if let grant, report.signedInAfter == nil,
               let probe = try? await broker.probe(),
               SignInRules.isSignedIn(page: probe, grant: grant) {
                report.signedInAfter = look.seconds
            }
            if isLast { return }
            try await Task.sleep(for: interval)
            isLast = ContinuousClock.now - began >= duration
        }
    }

    private static func read(
        _ page: PageSnapshot,
        after opened: Duration,
        probe: PageProbe?,
        browser: SiteBrowser
    ) -> Read {
        Read(
            seconds: opened / .seconds(1),
            status: browser.mainFrameStatus,
            textLength: page.text.count,
            offeredLinks: page.links.count,
            asksForSignIn: probe.map(SignInRules.asksForSignIn),
            hasChallenge: probe?.hasChallenge,
            condition: page.condition
        )
    }

    static func look(at browser: SiteBrowser, since began: ContinuousClock.Instant) async -> Look {
        let value = try? await browser.run(script, timeout: .seconds(2))
        let seconds = (ContinuousClock.now - began) / .seconds(1)
        guard let value, let complete = value["complete"]?.bool else {
            return Look(seconds: seconds, answered: false)
        }
        func count(_ key: String) -> Int { value[key]?.int ?? 0 }
        return Look(
            seconds: seconds,
            answered: true,
            complete: complete,
            textLength: count("text"),
            allTextLength: count("allText"),
            elements: count("elements"),
            links: count("links"),
            frames: count("frames"),
            largeFrames: count("largeFrames"),
            readableFrameTextLength: count("frameText"),
            openShadowRoots: count("shadowRoots"),
            shadowTextLength: count("shadowText"),
            resources: count("resources")
        )
    }

    /// Returns numbers and one flag, and changes nothing on the page. Shadow roots are walked
    /// however deeply they nest.
    private static let script = """
        const skipped = new Set(['SCRIPT', 'STYLE', 'NOSCRIPT', 'TEMPLATE']);
        const textIn = (root) => {
          const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT);
          let length = 0;
          while (walker.nextNode()) {
            const parent = walker.currentNode.parentElement;
            if (parent && skipped.has(parent.tagName)) continue;
            length += walker.currentNode.data.trim().length;
          }
          return length;
        };
        let shadowRoots = 0;
        let shadowText = 0;
        const frames = [];
        const visit = (root) => {
          for (const element of root.querySelectorAll('*')) {
            if (element.tagName === 'IFRAME' || element.tagName === 'FRAME') frames.push(element);
            if (element.shadowRoot) {
              shadowRoots += 1;
              shadowText += textIn(element.shadowRoot);
              visit(element.shadowRoot);
            }
          }
        };
        visit(document);
        let largeFrames = 0;
        let frameText = 0;
        for (const frame of frames) {
          const box = frame.getBoundingClientRect();
          const style = getComputedStyle(frame);
          if (box.width >= 200 && box.height >= 100
              && style.visibility !== 'hidden' && style.display !== 'none') largeFrames += 1;
          try {
            const inner = frame.contentDocument;
            if (inner && inner.body) frameText += inner.body.innerText.length;
          } catch (error) {}
        }
        return {
          complete: document.readyState === 'complete',
          text: document.body ? document.body.innerText.length : 0,
          allText: document.body ? textIn(document.body) : 0,
          elements: document.querySelectorAll('*').length,
          links: document.querySelectorAll('a[href]').length,
          frames: frames.length,
          largeFrames: largeFrames,
          frameText: frameText,
          shadowRoots: shadowRoots,
          shadowText: shadowText,
          resources: performance.getEntriesByType('resource').length
        };
        """
}
