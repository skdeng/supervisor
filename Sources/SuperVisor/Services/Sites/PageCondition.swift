import Foundation

/// What the app can tell about a page a run read that may not say what it should.
///
/// Each case is told to a model in words the app wrote, and the one value carried is a
/// three-digit HTTP status, so no text of a page's reaches a model this way. **A page can still
/// choose which case holds** (its server picks the status and its scripts what it shows), so a
/// condition explains a read and proves nothing about the person's account or session. Nothing
/// but the reply is decided by it: it never marks a site as needing the person.
enum PageCondition: Equatable, Sendable {
    case httpError(Int)
    case asksForSignIn
    /// The wait ended with the page's text still changing, or not measured, or another load
    /// began as it was read.
    case stillChanging
    /// Little text, and a large frame or text in an open shadow root, neither of which is read.
    case littleTextWithUnreadParts
    case littleText

    /// The first condition that holds, in the order of the cases; nil when none does.
    init?(
        status: Int?,
        asksForSignIn: Bool,
        stillChanging: Bool,
        hasLittleText: Bool,
        hasUnreadParts: Bool
    ) {
        if let status, (400...599).contains(status) {
            self = .httpError(status)
        } else if asksForSignIn {
            self = .asksForSignIn
        } else if stillChanging {
            self = .stillChanging
        } else if hasLittleText {
            self = hasUnreadParts ? .littleTextWithUnreadParts : .littleText
        } else {
            return nil
        }
    }
}

extension SiteBrowser {
    /// Reads the open page as a run is given it: once it has filled in (`waitToFillIn`), with
    /// its condition. A page that another load began to replace while its condition was worked
    /// out is said to be changing, since what was found may be about the page after it.
    func readFilledIn() async throws -> PageSnapshot {
        let read = try await waitToFillIn()
        let status = mainFrameStatus
        let asksForSignIn: Bool
        do {
            asksForSignIn = SignInRules.asksForSignIn(try await SignInBroker(browser: self).probe())
        } catch Failure.closed {
            throw Failure.closed
        } catch {
            // A page that does not answer is still read, with no sign-in form known of.
            asksForSignIn = false
        }
        var hasUnreadParts = false
        if read.hasLittleText {
            let look = await SiteShape.look(at: self, since: .now)
            hasUnreadParts = look.largeFrames > 0 || look.shadowTextLength > 0
        }
        if isClosed { throw Failure.closed }
        try Task.checkCancellation()

        var page = read.page
        page.condition = hasNavigated(since: read) ? .stillChanging : PageCondition(
            status: status,
            asksForSignIn: asksForSignIn,
            stillChanging: !read.isStill,
            hasLittleText: read.hasLittleText,
            hasUnreadParts: hasUnreadParts
        )
        return page
    }
}
