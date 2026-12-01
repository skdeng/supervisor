import AppKit
import SwiftUI
import WebKit

/// The person's sign-in for one `SiteShape` measurement, for a site whose session does not
/// carry from one process to another.
///
/// The person signs in on the site's own page in a browser they watch, then a second, hidden
/// browser measures. The two share `dataStore`, which holds nothing at first, is kept in memory
/// alone, and goes when the process ends: the app's saved sessions, the grant, and the site
/// registry are neither read through it nor written. The watched browser is held to the
/// grant's browse hosts, reports nothing of what is typed (`SiteBrowser.Observation.none`), and
/// is filled in by the person alone.
@MainActor
final class SiteShapeSignInModel: ObservableObject {
    enum Phase: Equatable {
        case signingIn
        case measuring
        case finished
    }

    /// A finished measurement, with what the hidden browser refused while it ran.
    struct Measurement {
        let report: SiteShape.Report
        let rendersWhileHidden: Bool
        let refusedNavigations: Int
        let blockedFrames: Int
        let blockedWindows: Int
    }

    static let instruction = "Sign in on the page. When it shows you signed in, press Measure. "
        + "SuperVisor never sees your password, and this sign-in is discarded when the check ends."

    let siteID: String
    let browser: SiteBrowser

    @Published private(set) var host: String?
    @Published private(set) var isSecure = false
    @Published private(set) var phase: Phase = .signingIn
    /// The sign-in page did not load, which Try Again answers.
    @Published private(set) var loadFailed = false

    private(set) var isClosed = false

    private let grant: SiteGrant
    private let dataStore = WKWebsiteDataStore.nonPersistent()
    private let simulatedPages: SiteBrowser.SimulatedPages?
    private let settling: SiteBrowser.Settling
    private var hidden: SiteBrowser?

    init(
        siteID: String,
        grant: SiteGrant,
        pages: SiteBrowser.SimulatedPages? = nil,
        settling: SiteBrowser.Settling = .standard
    ) {
        self.siteID = siteID
        self.grant = grant
        simulatedPages = pages
        self.settling = settling
        browser = SiteBrowser(
            policy: SiteNavigationPolicy(browseHosts: Set(grant.browseHosts)),
            dataStore: dataStore,
            simulatedPages: pages,
            settling: settling
        )
        browser.locationObserver = { [weak self] in
            self?.refreshLocation()
        }
    }

    var title: String { "Sign In to \(siteID) for a Check" }

    /// Loads the grant's sign-in page.
    func openSignInPage() async {
        loadFailed = false
        do {
            _ = try await browser.open(grant.signInURL)
        } catch SiteBrowser.Failure.closed {
            return
        } catch {
            // The person may have moved the page on by the time a slow load is given up on.
            loadFailed = browser.committedURL == nil
        }
    }

    /// Measures once, in a hidden browser on this sign-in's store. Nil when a measurement has
    /// already begun, or the sign-in was closed before it finished.
    func measure(
        links: [String],
        duration: Duration = .seconds(30),
        interval: Duration = .seconds(1)
    ) async -> Measurement? {
        guard !isClosed, phase == .signingIn else { return nil }
        phase = .measuring
        let hidden = SiteBrowser(
            policy: SiteNavigationPolicy(browseHosts: Set(grant.browseHosts)),
            dataStore: dataStore,
            simulatedPages: simulatedPages,
            settling: settling
        )
        self.hidden = hidden
        let report = await SiteShape.measure(
            grant: grant,
            links: links,
            browser: hidden,
            duration: duration,
            interval: interval
        )
        guard !isClosed else { return nil }
        phase = .finished
        return Measurement(
            report: report,
            rendersWhileHidden: hidden.rendersWhileHidden,
            refusedNavigations: hidden.refusedNavigations,
            blockedFrames: hidden.blockedFrames,
            blockedWindows: hidden.blockedWindows
        )
    }

    /// Closes both browsers, which ends a measurement under way.
    func close() {
        guard !isClosed else { return }
        isClosed = true
        hidden?.close()
        browser.close()
    }

    private func refreshLocation() {
        let url = browser.committedURL
        let currentHost = url?.host(percentEncoded: false)?.lowercased()
        let secure = url?.scheme?.lowercased() == "https" && browser.webView.hasOnlySecureContent
        if currentHost != host { host = currentHost }
        if secure != isSecure { isSecure = secure }
    }
}

/// The window of a `SiteShapeSignInModel`. `onEnd` is called once: with the measurement, or with
/// nil when the window is closed before there is one.
@MainActor
final class SiteShapeSignInWindow: NSWindow {
    private let model: SiteShapeSignInModel
    private let links: [String]
    private var onEnd: (@MainActor (SiteShapeSignInModel.Measurement?) -> Void)?

    init(
        model: SiteShapeSignInModel,
        links: [String],
        onEnd: @escaping @MainActor (SiteShapeSignInModel.Measurement?) -> Void
    ) {
        self.model = model
        self.links = links
        self.onEnd = onEnd
        let hosting = NSHostingController(rootView: AnyView(EmptyView()))
        hosting.sizingOptions = []
        super.init(
            contentRect: NSRect(origin: .zero, size: SiteEnrollmentWindow.initialContentSize),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: true
        )
        isReleasedWhenClosed = false
        title = model.title
        hosting.rootView = AnyView(SiteShapeSignInView(
            model: model,
            onMeasure: { [weak self] in
                Task { @MainActor in await self?.measure() }
            },
            onCancel: { [weak self] in self?.close() }
        ))
        contentViewController = hosting
        // Taking the controller sizes the window to the controller's view; the window's own
        // size is set after.
        setContentSize(SiteEnrollmentWindow.initialContentSize)
        contentMinSize = SiteEnrollmentWindow.minimumContentSize
    }

    func show() {
        center()
        makeKeyAndOrderFront(nil)
        // An accessory app is never frontmost by itself.
        NSApp.activate(ignoringOtherApps: true)
        Task { await model.openSignInPage() }
    }

    func measure(duration: Duration = .seconds(30)) async {
        guard let measurement = await model.measure(links: links, duration: duration) else { return }
        end(with: measurement)
    }

    override func close() {
        super.close()
        end(with: nil)
    }

    private func end(with measurement: SiteShapeSignInModel.Measurement?) {
        guard let onEnd else { return }
        self.onEnd = nil
        model.close()
        onEnd(measurement)
    }
}

/// What the person is asked to do, beside the live page.
private struct SiteShapeSignInView: View {
    @ObservedObject var model: SiteShapeSignInModel
    let onMeasure: () -> Void
    let onCancel: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            pane
                .frame(width: ProVisorSiteView.formWidth)
                .frame(maxHeight: .infinity)

            Divider()

            VStack(spacing: 0) {
                SiteLocationBar(host: model.host, isSecure: model.isSecure, isWorking: model.phase == .measuring)
                Divider()
                SiteWebViewHost(browser: model.browser)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .tint(NotchTheme.brandColor)
    }

    private var pane: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 14) {
                Text(model.title)
                    .font(.title3.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)

                Text(SiteShapeSignInModel.instruction)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if model.phase == .measuring {
                    Label("Measuring. This takes up to a minute.", systemImage: "hourglass")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else if model.loadFailed {
                    Label("The page didn't load.", systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.orange)
                    Button("Try Again") {
                        Task { await model.openSignInPage() }
                    }
                    .controlSize(.small)
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)

            Spacer(minLength: 0)

            Divider()

            HStack(spacing: 10) {
                Spacer(minLength: 0)
                // No Return or Escape shortcuts and no default button: those keys belong to the
                // page beside the pane.
                Button("Cancel", action: onCancel)
                    .controlSize(.large)
                Button("Measure", action: onMeasure)
                    .buttonStyle(SiteProminentButtonStyle())
                    .disabled(model.phase != .signingIn)
            }
            .padding(16)
        }
    }
}
