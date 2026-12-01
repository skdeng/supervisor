import Foundation
import Testing
import WebKit

@testable import SuperVisor

@Suite("Page fill-in", .serialized)
@MainActor
struct PageFillInTests {
    /// Short polls with the little-text rule on. The quiet is far longer than the polls `open`
    /// settles on, and far shorter than the limit.
    private static func settling(
        quiet: Duration = .seconds(1),
        limit: Duration = .seconds(8)
    ) -> SiteBrowser.Settling {
        var settling = SiteBrowser.Settling.fast
        settling.fillInQuiet = quiet
        settling.settleLimit = limit
        settling.littleText = 500
        return settling
    }

    private func browser(_ site: TestSite, settling: SiteBrowser.Settling = settling()) -> SiteBrowser {
        SiteBrowser(
            policy: SiteNavigationPolicy(browseHosts: ["example.com"]),
            dataStore: .nonPersistent(),
            simulatedPages: site.answer,
            settling: settling
        )
    }

    private func url(_ path: String) -> URL { URL(string: "https://example.com" + path)! }

    /// A script that adds `count` characters to the page after `milliseconds`.
    private static func adding(_ count: Int, after milliseconds: Int) -> String {
        """
        setTimeout(() => {
          const p = document.createElement('p');
          p.textContent = 'x'.repeat(\(count));
          document.body.appendChild(p);
        }, \(milliseconds));
        """
    }

    /// Sets `script` off on the open page. A change made this way comes after `open` has read
    /// the page, however slowly the test runs.
    private func start(_ script: String, in browser: SiteBrowser) async throws {
        _ = try await browser.run(script + "\nreturn true;")
    }

    /// A navigation for the delegate to be told of, from a web view of its own.
    private func navigation(_ spare: WKWebView) throws -> WKNavigation {
        try #require(spare.loadHTMLString("", baseURL: nil))
    }

    private static let cancelled = NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)

    // MARK: The standard values

    @Test("A site visit waits for two seconds of quiet, and for 500 characters within the settle limit")
    func standardValues() {
        let standard = SiteBrowser.Settling.standard
        #expect(standard.fillInQuiet == .seconds(2))
        #expect(standard.littleText == 500)
        #expect(standard.settleLimit == .seconds(12))
        #expect(standard.totalLimit == .seconds(30))
        #expect(standard.stablePolls == 2)
        #expect(standard.pollInterval == .milliseconds(400))
    }

    @Test("Quiet counts from the last change of length, and a page still loading starts it again")
    func textQuiet() {
        let start = ContinuousClock.now
        var quiet = SiteBrowser.TextQuiet()
        #expect(!quiet.hasHeld(for: .zero, at: start))

        quiet.record(length: 10, at: start)
        quiet.record(length: 10, at: start + .seconds(1))
        #expect(!quiet.hasHeld(for: .seconds(2), at: start + .seconds(1)))
        #expect(quiet.hasHeld(for: .seconds(2), at: start + .seconds(2)))

        quiet.record(length: 11, at: start + .seconds(2))
        #expect(!quiet.hasHeld(for: .seconds(2), at: start + .seconds(3)))

        quiet.reset()
        #expect(quiet.length == nil)
        #expect(!quiet.hasHeld(for: .zero, at: start + .seconds(9)))
    }

    // MARK: Waiting

    @Test("A page that holds one word for longer than the quiet is read once its content comes", .timeLimit(.minutes(1)))
    func littleTextIsWaitedOn() async throws {
        let site = TestSite()
        site.route("/a", page: TestPages.page("A", "<p>Feedback</p>"))
        let browser = browser(site)
        defer { browser.close() }

        // `open` alone keeps its own timing and reads the one word.
        #expect(try await browser.open(url("/a")).text == "Feedback")
        try await start(Self.adding(600, after: 3_000), in: browser)
        let page = try await browser.readFilledIn()

        #expect(page.text.count > 600)
        #expect(page.condition == nil)
    }

    @Test("A page with enough text that grows within the quiet is read with what was added", .timeLimit(.minutes(1)))
    func growthIsWaitedFor() async throws {
        let site = TestSite()
        let body = "<p>\(String(repeating: "y", count: 600))</p>"
        site.route("/a", page: TestPages.page("A", body))
        let browser = browser(site, settling: Self.settling(quiet: .seconds(3), limit: .seconds(20)))
        defer { browser.close() }

        #expect(try await browser.open(url("/a")).text.count == 600)
        try await start(Self.adding(300, after: 500), in: browser)
        let page = try await browser.readFilledIn()

        #expect(page.text.count > 900)
        #expect(page.condition == nil)
    }

    @Test("A page with enough text is read without waiting for the limit", .timeLimit(.minutes(1)))
    func enoughTextEndsTheWait() async throws {
        let site = TestSite()
        site.route("/a", page: TestPages.page("A", "<p>\(String(repeating: "y", count: 500))</p>"))
        let browser = browser(site, settling: Self.settling(quiet: .milliseconds(200), limit: .seconds(25)))
        defer { browser.close() }

        let started = ContinuousClock.now
        _ = try await browser.open(url("/a"))
        let read = try await browser.waitToFillIn()
        #expect(read.isStill)
        #expect(!read.hasLittleText)
        #expect(ContinuousClock.now - started < .seconds(12))
    }

    @Test("A short page is waited on until the settle limit, counted from its load, and said to have little text", .timeLimit(.minutes(1)))
    func shortPage() async throws {
        let site = TestSite()
        site.route("/a", page: TestPages.page("A", "<p>No trips.</p>"))
        let browser = browser(site, settling: Self.settling(quiet: .milliseconds(200), limit: .seconds(3)))
        defer { browser.close() }

        let started = ContinuousClock.now
        _ = try await browser.open(url("/a"))
        let page = try await browser.readFilledIn()
        #expect(ContinuousClock.now - started >= .seconds(3))
        #expect(page.text == "No trips.")
        #expect(page.condition == .littleText)

        // The limit has passed for this page, so another wait on it adds nothing.
        let again = ContinuousClock.now
        #expect(try await browser.waitToFillIn().isStill)
        #expect(ContinuousClock.now - again < .seconds(2))
    }

    @Test("The limit on one open ends the wait for a page that has loaded", .timeLimit(.minutes(1)))
    func totalLimit() async throws {
        let site = TestSite()
        site.route("/a", page: TestPages.page("A", "<p>short</p>"))
        var settling = Self.settling(quiet: .milliseconds(200), limit: .seconds(50))
        settling.totalLimit = .seconds(6)
        let browser = browser(site, settling: settling)
        defer { browser.close() }

        let started = ContinuousClock.now
        _ = try await browser.open(url("/a"))
        #expect(try await browser.waitToFillIn().hasLittleText)
        #expect(ContinuousClock.now - started < .seconds(25))

        // Another open has a limit of its own, so text that comes within it is read.
        _ = try await browser.open(url("/a"))
        try await start(Self.adding(600, after: 1_000), in: browser)
        #expect(try await browser.waitToFillIn().page.text.count > 600)
    }

    @Test("Spaces and unseen characters are not text to the wait or to its condition", .timeLimit(.minutes(1)))
    func blankCharacters() async throws {
        let blanks = String(repeating: "&nbsp;&#x200B;", count: 600)
        let site = TestSite()
        site.route("/a", page: TestPages.page("A", "<pre>Label\(blanks)</pre>"))
        let browser = browser(site, settling: Self.settling(quiet: .milliseconds(300), limit: .seconds(6)))
        defer { browser.close() }

        _ = try await browser.open(url("/a"))
        try await start(Self.adding(600, after: 2_500), in: browser)
        let page = try await browser.readFilledIn()

        #expect(page.text.contains("xxx"))
        #expect(page.condition == nil)
    }

    @Test("A page has little text below 500 characters and not at 500", .timeLimit(.minutes(1)), arguments: [499, 500])
    func boundary(count: Int) async throws {
        let site = TestSite()
        site.route("/a", page: TestPages.page("A", "<p>\(String(repeating: "y", count: count))</p>"))
        let browser = browser(site, settling: Self.settling(quiet: .milliseconds(200), limit: .seconds(2)))
        defer { browser.close() }

        _ = try await browser.open(url("/a"))
        #expect(try await browser.readFilledIn().condition == (count < 500 ? .littleText : nil))
    }

    @Test("A load cancelled before it replaces the page leaves the page to be read, with its own status", .timeLimit(.minutes(1)))
    func cancelledLoad() async throws {
        let site = TestSite()
        site.route("/a", page: TestPages.page("A", "<p>\(String(repeating: "y", count: 600))</p>"))
        var settling = Self.settling(quiet: .milliseconds(200), limit: .seconds(3))
        settling.totalLimit = .seconds(20)
        let browser = browser(site, settling: settling)
        defer { browser.close() }
        _ = try await browser.open(url("/a"))
        let status = browser.mainFrameStatus

        let spare = WKWebView()
        let load = try navigation(spare)
        let started = ContinuousClock.now
        browser.webView(browser.webView, didStartProvisionalNavigation: load)
        browser.noteMainFrameResponse(try #require(HTTPURLResponse(
            url: url("/b"), statusCode: 503, httpVersion: nil, headerFields: nil
        )))
        browser.webView(browser.webView, didFailProvisionalNavigation: load, withError: Self.cancelled)
        let page = try await browser.readFilledIn()

        #expect(page.title == "A")
        #expect(page.condition == nil)
        #expect(browser.mainFrameStatus == status)
        #expect(ContinuousClock.now - started < .seconds(15))
    }

    @Test("A load that another replaced is not the end of the one under way", .timeLimit(.minutes(1)))
    func supersededLoad() async throws {
        let site = TestSite()
        site.route("/a", page: TestPages.page("A", "<p>\(String(repeating: "y", count: 600))</p>"))
        var settling = Self.settling(quiet: .milliseconds(200), limit: .seconds(1))
        settling.totalLimit = .seconds(5)
        let browser = browser(site, settling: settling)
        defer { browser.close() }
        _ = try await browser.open(url("/a"))

        let spares = [WKWebView(), WKWebView()]
        let first = try navigation(spares[0])
        let second = try navigation(spares[1])
        browser.webView(browser.webView, didStartProvisionalNavigation: first)
        browser.webView(browser.webView, didStartProvisionalNavigation: second)
        browser.webView(browser.webView, didFailProvisionalNavigation: first, withError: Self.cancelled)

        await #expect(throws: SiteBrowser.Failure.timedOut) { try await browser.waitToFillIn() }
    }

    @Test("A page that finishes after another load began is read once that load is cancelled", .timeLimit(.minutes(1)))
    func finishesDuringAnotherLoad() async throws {
        let site = TestSite()
        site.route("/a", page: TestPages.page("A", "<p>\(String(repeating: "y", count: 600))</p>"))
        let browser = browser(site, settling: Self.settling(quiet: .milliseconds(200)))
        defer { browser.close() }
        _ = try await browser.open(url("/a"))

        let spares = [WKWebView(), WKWebView()]
        let shown = try navigation(spares[0])
        let next = try navigation(spares[1])
        browser.webView(browser.webView, didStartProvisionalNavigation: shown)
        browser.webView(browser.webView, didCommit: shown)
        browser.webView(browser.webView, didStartProvisionalNavigation: next)
        browser.webView(browser.webView, didFinish: shown)
        browser.webView(browser.webView, didFailProvisionalNavigation: next, withError: Self.cancelled)

        #expect(try await browser.waitToFillIn().page.title == "A")
    }

    @Test("The status of a response is the page's once its load commits, and an error is its condition", .timeLimit(.minutes(1)))
    func errorStatus() async throws {
        let site = TestSite()
        site.route("/a", page: TestPages.page("A", "<p>\(String(repeating: "y", count: 600))</p>"))
        let browser = browser(site, settling: Self.settling(quiet: .milliseconds(200)))
        defer { browser.close() }
        _ = try await browser.open(url("/a"))

        let spare = WKWebView()
        let load = try navigation(spare)
        browser.webView(browser.webView, didStartProvisionalNavigation: load)
        browser.noteMainFrameResponse(try #require(HTTPURLResponse(
            url: url("/a"), statusCode: 503, httpVersion: nil, headerFields: nil
        )))
        #expect(browser.mainFrameStatus != 503)
        browser.webView(browser.webView, didCommit: load)
        #expect(browser.mainFrameStatus == 503)
        browser.webView(browser.webView, didFinish: load)

        #expect(try await browser.readFilledIn().condition == .httpError(503))
    }

    @Test("A page that never holds still is read at the limit and said to be changing", .timeLimit(.minutes(1)))
    func changingPage() async throws {
        let site = TestSite()
        site.route("/a", page: TestPages.page("A", "<p id=\"t\">x</p>", script: """
            setInterval(() => { document.getElementById('t').textContent += 'xxxxxxxxxx'; }, 10);
            """))
        let browser = browser(site, settling: Self.settling(limit: .seconds(2)))
        defer { browser.close() }

        _ = try await browser.open(url("/a"))
        #expect(try await browser.readFilledIn().condition == .stillChanging)
    }

    /// A simulated site answers a fragment of the open page with a load of the page, so a move
    /// that stays in the document, which loads nothing, is not covered here.
    @Test("Each open is given a wait of its own, however long ago the one before it loaded", .timeLimit(.minutes(1)))
    func eachOpenWaits() async throws {
        let site = TestSite()
        site.route("/a", page: TestPages.page("A", "<p>list</p>", script: """
            if (location.hash) { \(Self.adding(600, after: 1_500)) }
            """))
        let browser = browser(site, settling: Self.settling(quiet: .milliseconds(500), limit: .seconds(4)))
        defer { browser.close() }

        _ = try await browser.open(url("/a"))
        #expect(try await browser.readFilledIn().condition == .littleText)
        _ = try await browser.open(url("/a#detail"))

        #expect(try await browser.readFilledIn().text.count > 600)
    }

    @Test("A page the site moves to during the wait is the one read", .timeLimit(.minutes(1)))
    func movesOn() async throws {
        let site = TestSite()
        site.route("/a", page: TestPages.page("A", "<p>wait</p>"))
        site.route("/b", page: TestPages.page("B", "<p>\(String(repeating: "b", count: 600))</p>"))
        let browser = browser(site)
        defer { browser.close() }

        #expect(try await browser.open(url("/a")).title == "A")
        try await start("setTimeout(() => location.replace('/b'), 1000);", in: browser)
        let page = try await browser.readFilledIn()

        #expect(page.title == "B")
        #expect(page.url.path == "/b")
    }

    @Test("A page that tries to leave the site during the wait fails as it does while it opens", .timeLimit(.minutes(1)))
    func leavesSite() async throws {
        let site = TestSite()
        site.route("/a", page: TestPages.page("A", "<p>wait</p>"))
        let browser = browser(site)
        defer { browser.close() }

        _ = try await browser.open(url("/a"))
        try await start("setTimeout(() => location.replace('https://evil.test/'), 1000);", in: browser)
        await #expect(throws: SiteBrowser.Failure.leftSite) { try await browser.readFilledIn() }
        #expect(site.requests.allSatisfy { $0.host == "example.com" })
    }

    @Test("Closing the browser ends the wait", .timeLimit(.minutes(1)))
    func closeEndsWait() async throws {
        let site = TestSite()
        site.route("/a", page: TestPages.page("A", "<p>short</p>"))
        let browser = browser(site, settling: Self.settling(limit: .seconds(50)))
        _ = try await browser.open(url("/a"))

        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1))
            browser.close()
        }
        let started = ContinuousClock.now
        await #expect(throws: SiteBrowser.Failure.closed) { try await browser.waitToFillIn() }
        #expect(ContinuousClock.now - started < .seconds(20))
    }

    // MARK: Conditions

    @Test("The first condition that holds is the one given")
    func conditionOrder() {
        func condition(
            _ status: Int? = 200, form: Bool = false, changing: Bool = false,
            little: Bool = false, unread: Bool = false
        ) -> PageCondition? {
            PageCondition(
                status: status, asksForSignIn: form, stillChanging: changing,
                hasLittleText: little, hasUnreadParts: unread
            )
        }
        #expect(condition() == nil)
        #expect(condition(nil) == nil)
        #expect(condition(399) == nil)
        #expect(condition(600) == nil)
        #expect(condition(400) == .httpError(400))
        #expect(condition(599, form: true, changing: true, little: true, unread: true) == .httpError(599))
        #expect(condition(form: true, changing: true, little: true, unread: true) == .asksForSignIn)
        #expect(condition(changing: true, little: true, unread: true) == .stillChanging)
        #expect(condition(little: true, unread: true) == .littleTextWithUnreadParts)
        #expect(condition(little: true) == .littleText)
        // A page with enough text has frames and components like any other.
        #expect(condition(unread: true) == nil)
    }

    @Test(
        "A short page with a large frame or text in a component says some is not read, and none of it is",
        .timeLimit(.minutes(1)),
        arguments: [
            "<iframe width=\"300\" height=\"200\" srcdoc=\"<p>SECRET</p>\"></iframe>",
            "<div><template shadowrootmode=\"open\"><p>SECRET</p></template></div>",
        ]
    )
    func unreadParts(part: String) async throws {
        let site = TestSite()
        site.route("/a", page: TestPages.page("A", "<p>short</p>" + part))
        let browser = browser(site, settling: Self.settling(quiet: .milliseconds(200), limit: .seconds(2)))
        defer { browser.close() }

        _ = try await browser.open(url("/a"))
        let page = try await browser.readFilledIn()

        #expect(page.condition == .littleTextWithUnreadParts)
        #expect(!ProVisorTools.pageReply(siteName: "Bank", page: page).contains("SECRET"))
    }

    // MARK: Site visits

    /// A site access over `site`, with a kept session and the little-text rule on.
    @MainActor
    private final class Fixture {
        let access: SiteAccess
        let directory: URL
        private(set) var personNeeded: [String] = []
        private(set) var opened: [String] = []

        /// With `steps`, the grant remembers a password and signs in through them. With
        /// `recordsControls`, it was saved from a page with a sign-out control and no sign-in
        /// control.
        init(
            _ site: TestSite,
            steps: [SignInStep] = [],
            recordsControls: Bool = false,
            codes: CodeStub = CodeStub(),
            limit: Duration = .seconds(6)
        ) throws {
            directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("fill-in-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            access = SiteAccess(
                vault: SiteVault(store: InMemorySecretStore()),
                registryURL: directory.appendingPathComponent("sites.json"),
                codes: codes.codes,
                dataStore: .nonPersistent(),
                simulatedPages: site.answer,
                settling: PageFillInTests.settling(limit: limit)
            )
            access.onPersonNeeded = { [weak self] in self?.personNeeded.append($0) }
            access.onOpened = { [weak self] in self?.opened.append($0) }
            let hasCode = steps.contains { $0.kind == .code }
            try access.add(
                grant: SiteGrant(
                    username: steps.isEmpty ? "" : "alice",
                    password: steps.isEmpty ? "" : "pw-\(UUID().uuidString)",
                    authenticatorKey: hasCode ? CodeStub.sampleKey : nil,
                    signInURL: URL(string: "https://example.com/login")!,
                    startURL: URL(string: "https://example.com/home")!,
                    fillHosts: ["example.com"], browseHosts: ["example.com"],
                    codeKind: hasCode ? .authenticator : .none, codeSender: nil,
                    signInSteps: steps,
                    signOutControlSeen: recordsControls, signInControlAbsent: recordsControls,
                    remembersPassword: !steps.isEmpty
                ),
                record: SiteRecord(id: "example.com", name: "Bank", added: Date())
            )
        }

        deinit {
            try? FileManager.default.removeItem(at: directory)
        }

        var needsPerson: Bool? { access.sites().first?.needsPerson }
        var attemptCount: Int? { access.sites().first?.attemptCount }
    }

    /// A site whose start page reads as signed in, and moves a signed-out browser to its
    /// sign-in page only seconds later. Its routes hold it `unowned`, so a test keeps it alive.
    @MainActor
    private final class LateLapseSite {
        let site = TestSite()
        private var signedIn = false

        /// `holds` is whether a sign-in lasts; with `asksForCode` the password leads to a code.
        init(holds: Bool = true, asksForCode: Bool = false) {
            site.route("/home") { [unowned self] _ in
                signedIn && holds
                    ? TestPages.page("Account", PageFillInTests.longHome)
                    : TestPages.page("Loading", "<p>loading</p>", script: """
                        setTimeout(() => location.replace('/login'), 2500);
                        """)
            }
            site.route("/login", page: TestPages.page("Sign in", """
                <form method="post" action="/session">
                <input type="text" id="user" name="username" autocomplete="username">
                <input type="password" id="pass" name="password" autocomplete="current-password">
                <button type="submit">Sign in</button></form>
                """))
            site.route("/session", method: "POST") { [unowned self] _ in
                if asksForCode { return TestPages.redirect(to: "/verify") }
                signedIn = true
                return TestPages.redirect(to: "/home")
            }
            site.route("/verify", page: TestPages.page("Verify", """
                <form method="post" action="/verify">
                <input type="text" id="otp" name="otp" autocomplete="one-time-code">
                <button type="submit">Verify</button></form>
                """))
        }

        static let steps = [
            SignInStep(
                kind: .username, origin: "https://example.com", path: "/login",
                field: FieldKey(name: "username", id: "user", autocomplete: "username", type: "text")
            ),
            SignInStep(
                kind: .password, origin: "https://example.com", path: "/login",
                field: FieldKey(name: "password", id: "pass", autocomplete: "current-password", type: "password")
            ),
        ]
        static let codeStep = SignInStep(
            kind: .code, origin: "https://example.com", path: "/verify",
            field: FieldKey(name: "otp", id: "otp", autocomplete: "one-time-code", type: "text")
        )
    }

    @Test(
        "A start page whose controls, path, or challenge change as it fills in stays signed in",
        .timeLimit(.minutes(1)),
        arguments: [
            "document.getElementById('out').remove();",
            "document.body.insertAdjacentHTML('beforeend', '<a href=\"/login\">Sign in</a>');",
            "history.pushState({}, '', '/dashboard');",
            """
            document.body.insertAdjacentHTML('beforeend',
              '<div class="captcha-box" style="width:300px;height:80px">Check</div>');
            """,
        ]
    )
    func healthyPageChangesLate(change: String) async throws {
        let site = TestSite()
        site.route("/home", page: TestPages.page("Home", "<a id=\"out\" href=\"/logout\">Sign out</a>", script: """
            setTimeout(() => {
              \(change)
              document.body.insertAdjacentHTML('beforeend', '<p>' + 'x'.repeat(600) + '</p>');
            }, 2500);
            """))
        let fixture = try Fixture(site, recordsControls: true)
        defer { fixture.access.end(visit: "run") }

        let page = try await fixture.access.open(siteID: "example.com", visit: "run").get()

        #expect(page.text.contains("xxx"))
        #expect(fixture.needsPerson == false)
        #expect(fixture.attemptCount == 0)
        #expect(fixture.opened == ["example.com"])
        #expect(fixture.personNeeded.isEmpty)
    }

    @Test("A start page that moves on to another page as it fills in is read there", .timeLimit(.minutes(1)))
    func healthyPageMovesLate() async throws {
        let site = TestSite()
        site.route("/home", page: TestPages.page("Home", "<a href=\"/logout\">Sign out</a>", script: """
            setTimeout(() => location.replace('/dashboard'), 2500);
            """))
        site.route("/dashboard", page: TestPages.page("Dashboard", Self.longHome))
        let fixture = try Fixture(site, recordsControls: true)
        defer { fixture.access.end(visit: "run") }

        let page = try await fixture.access.open(siteID: "example.com", visit: "run").get()

        #expect(page.title == "Dashboard")
        #expect(fixture.needsPerson == false)
        #expect(fixture.personNeeded.isEmpty)
    }

    @Test("Controls that do not match the recorded ones as the page loads still need the person", .timeLimit(.minutes(1)))
    func controlsJudgedAtLoad() async throws {
        let site = TestSite()
        site.route("/home", page: TestPages.page("Home", Self.longHome))
        let fixture = try Fixture(site, recordsControls: true)
        defer { fixture.access.end(visit: "run") }

        let result = await fixture.access.open(siteID: "example.com", visit: "run")

        #expect(throws: SiteAccess.Failure.needsPerson) { try result.get() }
        #expect(fixture.needsPerson == true)
    }

    @Test("A request to sign in is a password, code, or sign-in frame, or a recorded field on its own page")
    func signInRequests() {
        let username = FieldKey(name: "username", id: "user", autocomplete: "username", type: "text")
        let grant = SiteGrant(
            username: "alice", password: "pw", authenticatorKey: nil,
            signInURL: URL(string: "https://example.com/login")!,
            startURL: URL(string: "https://example.com/home")!,
            fillHosts: ["example.com"], browseHosts: ["example.com"],
            codeKind: .none, codeSender: nil,
            signInSteps: LateLapseSite.steps, signOutControlSeen: true, signInControlAbsent: true
        )
        func requests(
            path: String = "/home", challenge: Bool = false, fields: [FieldKey] = [],
            signIn: Bool = false, frame: Bool = false
        ) -> Bool {
            SignInRules.requestsSignIn(
                page: PageProbe(
                    origin: "https://example.com", path: path, isSecureTopFrame: true,
                    hasChallenge: challenge,
                    fields: fields.map { ProbedField(key: $0, inputMode: "", maxLength: nil) },
                    hasSignInControl: signIn, hasLoginFrame: frame
                ),
                grant: grant
            )
        }

        #expect(requests(fields: [FieldKey(name: "p", id: "", autocomplete: "", type: "password")]))
        #expect(requests(fields: [FieldKey(name: "otp", id: "", autocomplete: "one-time-code", type: "text")]))
        #expect(requests(frame: true))
        #expect(requests(path: "/login", fields: [username]))

        #expect(!requests())
        #expect(!requests(path: "/elsewhere", challenge: true, signIn: true))
        #expect(!requests(path: "/home", fields: [username]))
    }

    @Test("A session seen to have ended once the page filled in is signed in to again, as one attempt", .timeLimit(.minutes(1)))
    func lateLapseSignsIn() async throws {
        let late = LateLapseSite()
        let fixture = try Fixture(late.site, steps: LateLapseSite.steps, limit: .seconds(4))
        defer { fixture.access.end(visit: "run") }

        let page = try await fixture.access.open(siteID: "example.com", visit: "run").get()

        #expect(page.title == "Account")
        #expect(late.site.posts.count == 1)
        #expect(fixture.attemptCount == 1)
        #expect(fixture.needsPerson == false)
        #expect(fixture.opened == ["example.com"])
        #expect(fixture.personNeeded.isEmpty)
    }

    @Test("A sign-in whose start page shows the session ended once filled in needs the person", .timeLimit(.minutes(1)))
    func lateLapseAfterSignIn() async throws {
        let late = LateLapseSite(holds: false)
        let fixture = try Fixture(late.site, steps: LateLapseSite.steps, limit: .seconds(4))
        defer { fixture.access.end(visit: "run") }

        let result = await fixture.access.open(siteID: "example.com", visit: "run")

        #expect(throws: SiteAccess.Failure.needsPerson) { try result.get() }
        #expect(late.site.posts.count == 1)
        #expect(fixture.attemptCount == 1)
        #expect(fixture.needsPerson == true)
        #expect(fixture.personNeeded == ["example.com"])
        #expect(fixture.opened.isEmpty)
    }

    @Test("A visit that waited on another's failed sign-in makes its own attempt and flags nothing", .timeLimit(.minutes(2)))
    func lateLapseTwoVisits() async throws {
        let late = LateLapseSite(asksForCode: true)
        let fixture = try Fixture(
            late.site,
            steps: LateLapseSite.steps + [LateLapseSite.codeStep],
            codes: CodeStub(authenticator: nil),
            limit: .seconds(4)
        )
        defer {
            fixture.access.end(visit: "a")
            fixture.access.end(visit: "b")
        }

        async let first = fixture.access.open(siteID: "example.com", visit: "a")
        async let second = fixture.access.open(siteID: "example.com", visit: "b")
        for result in await [first, second] {
            #expect(throws: SiteAccess.Failure.unavailable) { try result.get() }
        }

        #expect(fixture.attemptCount == 2)
        #expect(late.site.posts.count == 2)
        #expect(fixture.needsPerson == false)
        #expect(fixture.personNeeded.isEmpty)
    }

    @Test("A site removed during the wait for a followed page gives no page and keeps none", .timeLimit(.minutes(1)))
    func removedDuringFollow() async throws {
        let site = TestSite()
        site.route("/home", page: TestPages.page("Home", Self.longHome))
        site.route("/points", page: TestPages.page("Points", "<p>short</p>"))
        let fixture = try Fixture(site, limit: .seconds(20))
        defer { fixture.access.end(visit: "run") }
        _ = try await fixture.access.open(siteID: "example.com", visit: "run").get()

        async let followed = fixture.access.follow(link: 1, visit: "run")
        while site.requests(to: "/points").isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        try await Task.sleep(for: .seconds(1))
        try await fixture.access.remove(siteID: "example.com")
        let result = await followed

        #expect(throws: SiteAccess.Failure.unavailable) { try result.get() }
        #expect(fixture.access.currentPage(visit: "run") == nil)
    }

    private static let longHome = "<a href=\"/points\">Points</a><p>\(String(repeating: "h", count: 600))</p>"

    @Test("Opening a site and following a link both wait for the page to fill in", .timeLimit(.minutes(1)))
    func visitWaits() async throws {
        let site = TestSite()
        site.route("/home", page: TestPages.page(
            "Home", "<a href=\"/points\">Points</a>", script: Self.adding(600, after: 2_500)
        ))
        site.route("/points", page: TestPages.page("Points", "<p>Feedback</p>", script: Self.adding(700, after: 2_500)))
        let fixture = try Fixture(site)
        defer { fixture.access.end(visit: "run") }

        let home = try await fixture.access.open(siteID: "example.com", visit: "run").get()
        #expect(home.text.count > 600)
        let points = try await fixture.access.follow(link: 1, visit: "run").get()
        #expect(points.text.count > 700)
        #expect(fixture.access.currentPage(visit: "run") == points)
    }

    @Test("A start page that asks for a sign-in only once it has filled in needs the person", .timeLimit(.minutes(1)))
    func startPageSignsOutLate() async throws {
        let site = TestSite()
        site.route("/home", page: TestPages.page("Home", "<p>loading</p>", script: """
            setTimeout(() => {
              document.body.innerHTML = '<input type="password"><p>' + 'x'.repeat(600) + '</p>';
            }, 2500);
            """))
        let fixture = try Fixture(site)
        defer { fixture.access.end(visit: "run") }

        let result = await fixture.access.open(siteID: "example.com", visit: "run")

        #expect(throws: SiteAccess.Failure.needsPerson) { try result.get() }
        #expect(fixture.needsPerson == true)
        #expect(fixture.personNeeded == ["example.com"])
        #expect(fixture.access.currentPage(visit: "run") == nil)
        #expect(site.posts.isEmpty)
    }

    @Test("A sign-in form on a followed page is noted, and neither marks the site nor asks for the person", .timeLimit(.minutes(1)))
    func followedSignInForm() async throws {
        let site = TestSite()
        site.route("/home", page: TestPages.page("Home", Self.longHome))
        site.route("/points", page: TestPages.page("Points", "<input type=\"password\">"))
        let fixture = try Fixture(site)
        defer { fixture.access.end(visit: "run") }

        _ = try await fixture.access.open(siteID: "example.com", visit: "run").get()
        let points = try await fixture.access.follow(link: 1, visit: "run").get()

        #expect(points.condition == .asksForSignIn)
        #expect(fixture.needsPerson == false)
        #expect(fixture.personNeeded.isEmpty)
        #expect(site.posts.isEmpty)
    }
}
