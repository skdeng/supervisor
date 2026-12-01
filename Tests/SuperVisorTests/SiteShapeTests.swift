import Foundation
import Testing
import WebKit

@testable import SuperVisor

@Suite("Site shape", .serialized)
@MainActor
struct SiteShapeTests {
    private let grant = SiteGrant(
        username: "",
        password: "",
        authenticatorKey: nil,
        signInURL: URL(string: "https://example.com/login")!,
        startURL: URL(string: "https://example.com/home")!,
        fillHosts: ["example.com"],
        browseHosts: ["example.com"],
        codeKind: .none,
        codeSender: nil,
        remembersPassword: false
    )

    private func measure(
        _ site: TestSite,
        links: [String],
        settling: SiteBrowser.Settling = .fast,
        duration: Duration = .milliseconds(300)
    ) async -> SiteShape.Report {
        let browser = SiteBrowser(
            policy: SiteNavigationPolicy(browseHosts: Set(grant.browseHosts)),
            dataStore: .nonPersistent(),
            simulatedPages: site.answer,
            settling: settling
        )
        defer { browser.close() }
        return await SiteShape.measure(
            grant: grant,
            links: links,
            browser: browser,
            duration: duration,
            interval: .milliseconds(100)
        )
    }

    private func site(home: String = "<a href=\"/points\">Points</a>") -> TestSite {
        let site = TestSite()
        site.route("/home", page: TestPages.page("Home", home))
        return site
    }

    @Test("Text that arrives after a short page has held still is in the looks and not in the read", .timeLimit(.minutes(1)))
    func lateText() async throws {
        let site = site()
        site.route("/points", page: TestPages.page("Points", "<p>Feedback</p>", script: """
            setTimeout(() => {
              const p = document.createElement('p');
              p.textContent = 'x'.repeat(500);
              document.body.appendChild(p);
            }, 4000);
            """))

        let report = await measure(site, links: ["points"], duration: .seconds(15))

        #expect(report.outcome == .measured)
        #expect(report.reads.count == 2)
        #expect(report.reads.last?.textLength == "Feedback".count)
        let last = try #require(report.looks.last)
        #expect(last.answered)
        #expect(last.textLength > 500)
    }

    @Test("Text in an open shadow root, a frame, and a hidden element is counted apart from what a read takes", .timeLimit(.minutes(1)))
    func unreadText() async throws {
        let site = site()
        site.route("/points", page: TestPages.page(
            "Points",
            """
            <p style="display:none">hidden words</p><div id="host"></div>\
            <iframe width="300" height="200" srcdoc="<p>framed</p>"></iframe>
            """,
            script: """
                const outer = document.getElementById('host').attachShadow({ mode: 'open' });
                outer.innerHTML = '<style>p { color: red }</style><p>outer</p><div></div>';
                outer.querySelector('div').attachShadow({ mode: 'open' }).innerHTML = '<p>inner</p>';
                """
        ))

        let report = await measure(site, links: ["/points"])

        let last = try #require(report.looks.last)
        #expect(last.openShadowRoots == 2)
        #expect(last.shadowTextLength == "outerinner".count)
        #expect(last.frames == 1)
        #expect(last.largeFrames == 1)
        #expect(last.readableFrameTextLength == "framed".count)
        #expect(last.allTextLength == "hidden words".count)
        #expect(report.reads.last?.textLength == 0)
    }

    @Test("A start page that asks for a sign-in ends the measurement with no link followed", .timeLimit(.minutes(1)))
    func signedOut() async {
        let site = site(home: "<a href=\"/points\">Points</a><input type=\"password\">")
        site.route("/points", page: TestPages.page("Points", "<p>points</p>"))

        let report = await measure(site, links: ["Points"])

        #expect(report.outcome == .signedOut)
        #expect(report.signedInAfter == nil)
        #expect(!report.looks.isEmpty)
        #expect(site.requests(to: "/points").isEmpty)
        #expect(site.posts.isEmpty)
    }

    @Test("A start page that shows the session signed in only after its read says when, and no link is followed", .timeLimit(.minutes(1)))
    func lateSignedIn() async throws {
        let site = site()
        site.route("/home", page: TestPages.page(
            "Home",
            "<a href=\"/points\">Points</a><input id=\"p\" type=\"password\">",
            script: "setTimeout(() => document.getElementById('p').remove(), 4000);"
        ))
        site.route("/points", page: TestPages.page("Points", "<p>points</p>"))

        let report = await measure(site, links: ["Points"], duration: .seconds(15))

        #expect(report.outcome == .signedOut)
        #expect(try #require(report.signedInAfter) > 1)
        #expect(site.requests(to: "/points").isEmpty)
    }

    @Test("A start page that asks for a sign-in once it has filled in reads as signed out, and no link is followed", .timeLimit(.minutes(1)))
    func lateSignedOut() async {
        let site = TestSite()
        site.route("/home", page: TestPages.page("Home", "<a href=\"/points\">Points</a>", script: """
            setTimeout(() => {
              const field = document.createElement('input');
              field.type = 'password';
              document.body.appendChild(field);
            }, 2500);
            """))
        var settling = SiteBrowser.Settling.fast
        settling.littleText = 500

        let report = await measure(site, links: ["Points"], settling: settling)

        #expect(report.outcome == .signedOut)
        #expect(site.requests(to: "/points").isEmpty)
    }

    @Test("A start page that moves to another path as it fills in is still signed in, and its link is followed", .timeLimit(.minutes(1)))
    func lateMove() async {
        let site = TestSite()
        site.route("/home", page: TestPages.page("Home", "<a href=\"/points\">Points</a>", script: """
            setTimeout(() => {
              history.pushState({}, '', '/dashboard');
              document.body.insertAdjacentHTML('beforeend', '<p>' + 'x'.repeat(600) + '</p>');
            }, 2500);
            """))
        site.route("/points", page: TestPages.page("Points", "<p>\(String(repeating: "p", count: 600))</p>"))
        var settling = SiteBrowser.Settling.fast
        settling.littleText = 500

        let report = await measure(site, links: ["Points"], settling: settling)

        #expect(report.outcome == .measured)
        #expect(site.requests(to: "/points").count == 1)
    }

    @Test("A link the policy does not offer is not followed, by its text or its path", .timeLimit(.minutes(1)))
    func refusedLink() async {
        let site = site(home: """
            <a href="/logout">Leave</a><a href="/out">Sign out</a><a href="https://evil.test/points">Points</a>
            """)

        for wanted in ["Leave", "/logout", "Sign out", "/out", "Points", "/points"] {
            let report = await measure(site, links: [wanted])
            #expect(report.outcome == .linkNotFound)
        }
        #expect(site.requests.allSatisfy { $0.path == "/home" })
    }

    @Test("More links than a visit may follow loads nothing", .timeLimit(.minutes(1)))
    func tooManyLinks() async {
        let site = site()

        let report = await measure(
            site,
            links: Array(repeating: "Points", count: SiteAccess.linksPerVisit + 1)
        )

        #expect(report.outcome == .tooManyLinks)
        #expect(site.requests.isEmpty)
    }

    @Test("A page that fails to load is reported by the failure's name", .timeLimit(.minutes(1)))
    func failedLoad() async {
        let report = await measure(site(), links: ["Points"])

        #expect(report.outcome == .failed)
        #expect(report.failure == "loadFailed")
        #expect(report.reads.count == 1)
    }

    @Test("A link that asks for a sign-in is measured and said to ask for one", .timeLimit(.minutes(1)))
    func followedSignIn() async {
        let site = site()
        site.route("/points", page: TestPages.page("Points", "<input type=\"password\">"))

        let report = await measure(site, links: ["Points"])

        #expect(report.outcome == .measured)
        #expect(report.reads.map(\.asksForSignIn) == [false, true])
        #expect(report.asksForSignIn == true)
    }
}
