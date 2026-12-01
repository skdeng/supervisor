import AppKit
import Foundation
import Testing
import WebKit

@testable import SuperVisor

@Suite("Site shape sign-in", .serialized)
@MainActor
struct SiteShapeSignInTests {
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

    /// A site whose sign-in page sets a cookie with no expiry, and whose start page asks for a
    /// password unless it finds that cookie.
    private func site(login: String = "document.cookie = 'sid=1; path=/; secure';") -> TestSite {
        let site = TestSite()
        site.route("/login", page: TestPages.page("Sign in", "<p>sign in</p>", script: login))
        site.route("/home", page: TestPages.page(
            "Home",
            "<a href=\"/points\">Points</a><input id=\"p\" type=\"password\">",
            script: "if (document.cookie.includes('sid=1')) document.getElementById('p').remove();"
        ))
        site.route("/points", page: TestPages.page("Points", "<p>points</p>"))
        return site
    }

    private func model(_ site: TestSite) -> SiteShapeSignInModel {
        SiteShapeSignInModel(siteID: "example.com", grant: grant, pages: site.answer, settling: .fast)
    }

    private func measure(
        _ model: SiteShapeSignInModel,
        duration: Duration = .milliseconds(300)
    ) async -> SiteShapeSignInModel.Measurement? {
        await model.measure(links: ["Points"], duration: duration, interval: .milliseconds(100))
    }

    @Test("The hidden browser measures with the session cookie the sign-in page left", .timeLimit(.minutes(1)))
    func sharesSession() async throws {
        let site = site()
        let model = model(site)
        defer { model.close() }

        await model.openSignInPage()
        #expect(model.host == "example.com")
        let measurement = try #require(await measure(model))

        #expect(measurement.report.outcome == .measured)
        #expect(site.requests(to: "/points").count == 1)
        #expect(model.phase == .finished)
        #expect(await measure(model) == nil)
    }

    @Test("A sign-in's session is not there for another sign-in", .timeLimit(.minutes(1)))
    func sessionIsItsOwn() async throws {
        let site = site()
        let first = model(site)
        defer { first.close() }
        await first.openSignInPage()
        #expect(try #require(await measure(first)).report.outcome == .measured)

        let second = model(site)
        defer { second.close() }
        let measurement = try #require(await measure(second))

        #expect(measurement.report.outcome == .signedOut)
    }

    @Test("The sign-in page cannot leave the grant's browse hosts", .timeLimit(.minutes(1)))
    func staysOnHosts() async {
        let site = site(login: "location.href = 'https://evil.test/login';")
        let model = model(site)
        defer { model.close() }

        await model.openSignInPage()

        #expect(model.browser.refusedNavigations >= 1)
        #expect(site.requests.allSatisfy { $0.host == "example.com" })
    }

    @Test("Closing before measuring ends the sign-in with nothing measured", .timeLimit(.minutes(1)))
    func closedBeforeMeasuring() async {
        let site = site()
        let model = model(site)
        await model.openSignInPage()

        model.close()

        #expect(model.browser.isClosed)
        #expect(await measure(model) == nil)
        #expect(site.requests(to: "/home").isEmpty)
    }

    @Test("Closing during a measurement ends it with no result", .timeLimit(.minutes(1)))
    func closedWhileMeasuring() async {
        let model = model(site())
        await model.openSignInPage()
        let started = ContinuousClock.now

        async let measurement = measure(model, duration: .seconds(50))
        while model.phase != .measuring { await Task.yield() }
        try? await Task.sleep(for: .seconds(1))
        model.close()

        #expect(await measurement == nil)
        #expect(ContinuousClock.now - started < .seconds(30))
    }

    @Test("A measurement is reported once, and closing the window after it reports nothing more", .timeLimit(.minutes(1)))
    func measuredWindow() async {
        let model = model(site())
        var results: [Bool] = []
        let window = SiteShapeSignInWindow(model: model, links: ["Points"]) { results.append($0 != nil) }
        await model.openSignInPage()

        await window.measure(duration: .milliseconds(300))
        window.close()

        #expect(results == [true])
        #expect(model.isClosed)
    }

    @Test("Closing the window during a measurement reports once that nothing was measured", .timeLimit(.minutes(1)))
    func windowClosedWhileMeasuring() async {
        let model = model(site())
        var results: [Bool] = []
        let window = SiteShapeSignInWindow(model: model, links: ["Points"]) { results.append($0 != nil) }
        await model.openSignInPage()

        let measured = Task { @MainActor in await window.measure(duration: .seconds(50)) }
        while model.phase != .measuring { await Task.yield() }
        window.close()
        await measured.value

        #expect(results == [false])
    }

    @Test("Closing the window reports once that nothing was measured", .timeLimit(.minutes(1)))
    func closedWindow() {
        let model = model(site())
        var results: [Bool] = []
        let window = SiteShapeSignInWindow(model: model, links: []) { results.append($0 != nil) }

        window.close()
        window.close()

        #expect(results == [false])
        #expect(model.isClosed)
    }
}
