import CompanionLink
import Foundation

/// Decides when the paired phone's Live Activity starts, changes, and ends.
///
/// The activity exists to reach the person where the notch cannot: it starts only while they
/// are away from the Mac, and only for a proposal the phone has not been told of yet. Each
/// proposal is told once, as each is announced once on the Mac (`ProposalAnnouncer`), so
/// stepping away again with the same ideas waiting starts nothing. That also keeps starts
/// rare, which matters because a phone accepts only a few remote starts in a short time.
///
/// It is a pure step from what was and what is to what to send. The caller sends the command
/// and keeps the new state only once the relay has taken it, so a command that did not get
/// through is worked out again from the same state.
struct CompanionIsland: Equatable, Sendable {
    /// How long iOS keeps a Live Activity in the Dynamic Island before ending it itself.
    static let activityLifetime: TimeInterval = 8 * 3600
    /// The least time between two starts, whatever arrives. A start with no push token on
    /// file reaches nothing, and is not tried again sooner than this.
    static let startSpacing: TimeInterval = 15 * 60
    /// The most proposal ids remembered as told. Past it the oldest are forgotten.
    static let maximumTold = 400

    struct Counts: Equatable, Sendable {
        let ideas: Int
        let signIns: Int

        var isEmpty: Bool { ideas == 0 && signIns == 0 }
    }

    struct Command: Equatable, Sendable {
        let kind: RelayClient.IslandCommand
        let counts: Counts
    }

    /// What is true now.
    struct Input: Equatable, Sendable {
        /// Whether the person is away from the Mac (`DeskPresence`).
        let isAway: Bool
        /// The proposals awaiting a decision, as the phone lists them.
        let waiting: [String]
        let signIns: Int
        let now: Date

        var counts: Counts { Counts(ideas: waiting.count, signIns: signIns) }
    }

    /// The proposals the phone has been told of, by id, oldest first. An id stays here after
    /// its proposal is decided: the list is never cut down to what is waiting now, because
    /// what is waiting reads as nothing while ProVisor is off or before its folder is read,
    /// and forgetting then would tell the phone of everything again.
    private(set) var told: [String] = []
    /// When the activity now showing was started, while one is.
    private(set) var liveSince: Date?
    /// The counts the activity shows.
    private(set) var shown: Counts?
    private(set) var lastStart: Date?

    init(told: [String] = []) {
        self.told = Array(told.suffix(Self.maximumTold))
    }

    var isLive: Bool { liveSince != nil }

    /// What to send for `input`, and the state to keep once it is sent. A nil command with a
    /// changed state is kept at once: nothing has to reach the relay for it to be true.
    func step(_ input: Input) -> (next: CompanionIsland, command: Command?) {
        var next = self
        if let liveSince, input.now.timeIntervalSince(liveSince) >= Self.activityLifetime {
            // iOS has ended it by now. There is nothing to send, and what it showed counts
            // as told.
            next.liveSince = nil
            next.shown = nil
        }

        guard next.isLive else {
            guard input.isAway,
                  next.hasUntold(input.waiting),
                  lastStart.map({ input.now.timeIntervalSince($0) >= Self.startSpacing }) ?? true
            else { return (next, nil) }
            next.liveSince = input.now
            next.lastStart = input.now
            next.shown = input.counts
            next.tell(input.waiting)
            return (next, Command(kind: .start, counts: input.counts))
        }

        if !input.isAway || input.counts.isEmpty {
            next.liveSince = nil
            next.shown = nil
            return (next, Command(kind: .end, counts: input.counts))
        }
        if input.counts != shown {
            next.shown = input.counts
            next.tell(input.waiting)
            return (next, Command(kind: .update, counts: input.counts))
        }
        next.tell(input.waiting)
        return (next, nil)
    }

    /// The state after a start the relay could deliver to nothing: no activity is showing and
    /// nobody was told, and the spacing holds off the next try.
    func afterUndeliveredStart(at now: Date) -> CompanionIsland {
        var next = self
        next.lastStart = now
        return next
    }

    /// Whether any of `waiting` is a proposal the phone has not been told of.
    func hasUntold(_ waiting: [String]) -> Bool {
        !Set(waiting).isSubset(of: told)
    }

    /// When this state should be looked at again with nothing else having changed: the moment
    /// iOS ends an activity that is showing, or the moment a start held back by the spacing
    /// becomes possible. Nil when only a change in the input can change what to send.
    func nextLook(for input: Input) -> Date? {
        if let liveSince { return liveSince.addingTimeInterval(Self.activityLifetime) }
        guard input.isAway, hasUntold(input.waiting), let lastStart else { return nil }
        let allowed = lastStart.addingTimeInterval(Self.startSpacing)
        return allowed > input.now ? allowed : nil
    }

    private mutating func tell(_ ids: [String]) {
        let known = Set(told)
        told.append(contentsOf: ids.filter { !known.contains($0) })
        told = Array(told.suffix(Self.maximumTold))
    }
}
