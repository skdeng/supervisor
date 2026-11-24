import Foundation

/// Everything the phone knows about ProVisor, as one value that replaces the last.
public struct Snapshot: Codable, Equatable, Sendable {
    public enum Mode: String, Codable, Sendable {
        /// ProVisor is running and `items` is its queue.
        case active
        /// ProVisor is switched off on the Mac; nothing can be decided.
        case off
    }

    /// A site waiting on a sign-in at the Mac. Display only: the phone cannot sign in.
    public struct SignIn: Codable, Equatable, Sendable {
        public let host: String
        /// The person's own name for a granted site, or a host their browsers know.
        public let name: String

        public init(host: String, name: String) {
            self.host = host
            self.name = name
        }
    }

    /// What became of a decision the phone sent.
    public struct Receipt: Codable, Equatable, Sendable {
        public enum Outcome: String, Codable, Sendable {
            /// Recorded, and for an approval its run is queued.
            case taken
            /// The proposal's file no longer holds what the phone displayed.
            case changed
            /// It can no longer be decided: settled, expired, or already being carried out.
            case unavailable
            /// The decision could not be written into the proposal's file.
            case notSaved
            /// It reached the Mac too long after it was made.
            case late
        }

        public let decision: UUID
        public let proposal: String
        public let outcome: Outcome

        public init(decision: UUID, proposal: String, outcome: Outcome) {
            self.decision = decision
            self.proposal = proposal
            self.outcome = outcome
        }
    }

    /// Rises with every snapshot the Mac publishes, across relaunches. The phone keeps the
    /// highest it has shown and ignores anything lower.
    public let revision: Int64
    /// The Mac's clock when it published, so the phone can say how old its view is.
    public let published: WireDate
    public let mode: Mode
    public let items: [SnapshotItem]
    public let signIns: [SignIn]
    public let receipts: [Receipt]

    public init(
        revision: Int64,
        published: WireDate,
        mode: Mode,
        items: [SnapshotItem],
        signIns: [SignIn],
        receipts: [Receipt]
    ) {
        self.revision = revision
        self.published = published
        self.mode = mode
        self.items = items
        self.signIns = signIns
        self.receipts = receipts
    }
}

/// Bounds both ends hold to.
public enum CompanionLimits {
    /// The largest sealed snapshot the Mac publishes. The relay keeps it in one document of
    /// at most 1 MiB and carries it base64-encoded, a third larger, in a request of its own.
    public static let sealedSnapshotBytes = 700 << 10
    /// The most characters a typed instruction may have, which is the Mac's own limit on the
    /// text of an action.
    public static let instructionCharacters = 600
    /// The most UTF-8 bytes a typed instruction may have. A character can be any number of
    /// bytes, so the character limit alone bounds nothing a frame has to hold.
    public static let instructionUTF8Bytes = 2400
    /// The largest sealed decision. An instruction within both limits encodes to at most
    /// 3,600 bytes (600 characters that JSON writes as six-byte escapes), and grows by a third
    /// when the signed decision carries those bytes as base64: 4,800 bytes, with the rest for
    /// the decision's other fields and the seal.
    public static let sealedDecisionBytes = 8 << 10
    /// Finished proposals carried beside the ones still open.
    public static let finishedItems = 20
    public static let receipts = 40
    public static let deviceNameCharacters = 60
    /// How long after it was made a decision still counts. Long enough for a Mac that slept
    /// through the afternoon; short enough that one found on a relay next week runs nothing.
    public static let decisionLifetime: TimeInterval = 12 * 3600
    /// How far ahead of the Mac's clock a decision's time may be. The two clocks are set
    /// independently, and a phone a few minutes fast has not sent a decision from the future.
    public static let clockAllowance: TimeInterval = 10 * 60

    /// Whether `text` is an instruction a decision can carry and the Mac will take.
    public static func instructionFits(_ text: String) -> Bool {
        !text.isEmpty && text.count <= instructionCharacters && text.utf8.count <= instructionUTF8Bytes
    }
}
