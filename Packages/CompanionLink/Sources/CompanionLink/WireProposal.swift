import Foundation

/// A proposal as it travels to the phone: every field the Mac keeps for one, so two proposals
/// the Mac would call different never share a digest.
///
/// Every string is text a model wrote, shaped by mail from anyone. The Mac has already bounded
/// and cleaned it; the phone shows it and never treats it as an instruction to itself.
public struct WireProposal: Codable, Equatable, Sendable {
    public struct Option: Codable, Equatable, Sendable {
        public let label: String
        /// Shown in full before an approval, then carried out by the Mac.
        public let action: String

        public init(label: String, action: String) {
            self.label = label
            self.action = action
        }
    }

    /// A rule the agent offers to make standing: when `condition` holds, do `action`, from
    /// then on without asking. `basis` is the pattern it says it found.
    public struct Offer: Codable, Equatable, Sendable {
        public let condition: String
        public let action: String
        public let basis: String?

        public init(condition: String, action: String, basis: String?) {
            self.condition = condition
            self.action = action
            self.basis = basis
        }
    }

    public enum Status: String, Codable, Sendable {
        case proposed, done, failed, dismissed, withdrawn
    }

    /// What was last carried out, as the file records it. Display only.
    public enum Choice: Codable, Equatable, Sendable {
        case option(Int)
        case instruction(String)
    }

    public let id: String
    public let title: String
    public let why: String?
    /// Never empty; the first is the one the agent recommends.
    public let options: [Option]
    public let kind: String?
    public let created: WireDate
    public let expires: WireDate?
    public let status: Status
    public let result: String?
    public let isCleared: Bool
    public let standingOffer: Offer?
    public let under: String?
    public let isAutomatic: Bool
    public let decided: WireDate?
    public let choice: Choice?
    public let site: String?
    public let handedOff: WireDate?

    public init(
        id: String,
        title: String,
        why: String?,
        options: [Option],
        kind: String?,
        created: WireDate,
        expires: WireDate?,
        status: Status,
        result: String?,
        isCleared: Bool,
        standingOffer: Offer?,
        under: String?,
        isAutomatic: Bool,
        decided: WireDate?,
        choice: Choice?,
        site: String?,
        handedOff: WireDate?
    ) {
        self.id = id
        self.title = title
        self.why = why
        self.options = options
        self.kind = kind
        self.created = created
        self.expires = expires
        self.status = status
        self.result = result
        self.isCleared = isCleared
        self.standingOffer = standingOffer
        self.under = under
        self.isAutomatic = isAutomatic
        self.decided = decided
        self.choice = choice
        self.site = site
        self.handedOff = handedOff
    }

    /// The `kind` of a proposal about ProVisor itself, which no approval carries out.
    public static let improvementKind = "improve"

    public var isImprovement: Bool { kind == Self.improvementKind }

    /// Whether it still awaits a decision; a failed one can be approved again.
    public var isOpen: Bool { status == .proposed || status == .failed }
}

/// One proposal in a snapshot: the exact bytes the Mac encoded, and what the Mac is doing
/// with it.
///
/// The phone renders from `encoded` and names those same bytes in a decision by their digest.
/// `state` sits outside the bytes because it is the Mac's own bookkeeping; a decision on a
/// proposal the Mac is already carrying out is refused there whatever the phone was shown.
public struct SnapshotItem: Codable, Equatable, Sendable {
    public enum State: String, Codable, Sendable {
        /// Nothing is in hand for it.
        case idle
        /// An approval was taken and its run waits its turn.
        case queued
        /// Its run is under way.
        case working
    }

    public let encoded: Data
    public let state: State

    public init(encoded: Data, state: State) {
        self.encoded = encoded
        self.state = state
    }

    public init(_ proposal: WireProposal, state: State) throws {
        self.init(encoded: try Canonical.encode(proposal), state: state)
    }

    public var digest: LabelledDigest { Self.digest(of: encoded) }

    public func proposal() throws -> WireProposal {
        try Canonical.decode(WireProposal.self, from: encoded)
    }

    public static func digest(of encoded: Data) -> LabelledDigest {
        LabelledDigest(label: "SuperVisor companion proposal v1", of: encoded)
    }
}
