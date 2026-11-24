import CompanionLink
import CryptoKit
import Foundation

/// A snapshot as the relay stores it: sealed, with the revision it is filed under.
///
/// This is the form the phone keeps on disk. Opened, a snapshot is proposal text drawn from
/// the person's mail; sealed, it opens only with a key in this phone's Keychain, so a copy of
/// the file in a backup shows nothing.
public struct SealedSnapshot: Codable, Equatable, Sendable {
    public let revision: Int64
    public let frame: Data

    public init(revision: Int64, frame: Data) {
        self.revision = revision
        self.frame = frame
    }
}

/// What the phone holds of the Mac's view: the newest snapshot it has opened.
public struct PhoneInbox: Equatable, Sendable {
    public private(set) var snapshot: Snapshot?
    /// The same snapshot as it arrived, for keeping on disk.
    public private(set) var sealed: SealedSnapshot?
    /// When the relay last heard from the Mac, by the relay's clock.
    public private(set) var macSeen: Date?

    public init() {}

    /// The inbox as it was when `sealed` was kept. A file that no longer opens under the
    /// pairing's keys gives an empty inbox, which the next refresh fills.
    public init(restoring sealed: SealedSnapshot?, pairing: PhonePairing) {
        guard let sealed else { return }
        _ = try? take(.init(revision: sealed.revision, frame: sealed.frame, macSeen: nil), pairing: pairing)
    }

    /// Opens a snapshot the relay returned and keeps it when it is newer than the one held.
    /// Returns whether the view changed. A relay that hands back an older snapshot, to hide
    /// that a proposal changed, changes nothing here.
    public mutating func take(_ stored: RelayClient.StoredSnapshot, pairing: PhonePairing) throws -> Bool {
        macSeen = stored.macSeen ?? macSeen
        if let snapshot, stored.revision <= snapshot.revision { return false }
        snapshot = try SnapshotFrame.open(
            stored.frame,
            revision: stored.revision,
            pairing: pairing.pairing,
            to: try pairing.agreement(),
            from: pairing.mac
        )
        sealed = SealedSnapshot(revision: stored.revision, frame: stored.frame)
        return true
    }

    /// Asks the relay for the newest snapshot. Returns whether the view changed.
    public mutating func refresh(using relay: RelayClient, pairing: PhonePairing) async throws -> Bool {
        guard let stored = try await relay.snapshot() else { return false }
        return try take(stored, pairing: pairing)
    }

    /// The proposals awaiting a decision and not yet expired at `now`, in the Mac's order.
    public func waiting(at now: Date) -> [SnapshotItem] {
        items(at: now).filter { $0.proposal.isOpen }.map(\.item)
    }

    /// Every row the phone lists at `now`: what waits, then what was carried out and still
    /// shows its result. A proposal past its expiry is left out, as the Mac leaves it out.
    public func items(at now: Date) -> [(item: SnapshotItem, proposal: WireProposal)] {
        guard let snapshot, snapshot.mode == .active else { return [] }
        return snapshot.items.compactMap { item in
            guard let proposal = try? item.proposal() else { return nil }
            if proposal.isOpen, let expires = proposal.expires?.date, expires <= now { return nil }
            return (item, proposal)
        }
    }

    /// How long since the Mac was last known to be running: since the relay last heard from
    /// it, or, before the relay has said, since it published what is shown. A Mac that is
    /// awake with nothing new to publish still checks in, so its view does not age.
    public func silence(at now: Date) -> TimeInterval? {
        guard let heard = macSeen ?? snapshot?.published.date else { return nil }
        return max(0, now.timeIntervalSince(heard))
    }
}

/// The proposal a review screen opened on, held still while the screen is up.
///
/// The Mac can publish a changed proposal while the person is reading. The screen keeps
/// showing the text it opened with, and a decision can be sent only while the newest snapshot
/// still holds those same bytes, so what is approved is what was read.
public struct ReviewPin: Equatable, Sendable {
    public enum Standing: Equatable, Sendable {
        /// The newest snapshot holds the pinned bytes.
        case current(SnapshotItem.State)
        /// The proposal is still listed, with other bytes.
        case changed
        /// The proposal is no longer listed.
        case gone
    }

    public let item: SnapshotItem
    public let proposal: WireProposal

    public init(_ item: SnapshotItem) throws {
        self.item = item
        proposal = try item.proposal()
    }

    public func standing(in inbox: PhoneInbox, at now: Date) -> Standing {
        for listed in inbox.items(at: now) where listed.proposal.id == proposal.id {
            return listed.item.encoded == item.encoded ? .current(listed.item.state) : .changed
        }
        return .gone
    }

    /// Whether `choice` can be sent from this screen now: the pinned bytes are still the
    /// newest, the Mac has nothing in hand for the proposal, and the choice is one the
    /// proposal offers.
    public func canSend(_ choice: Decision.Choice, in inbox: PhoneInbox, at now: Date) -> Bool {
        standing(in: inbox, at: now) == .current(.idle) && choice.isOffered(by: proposal)
    }
}

/// The decisions the phone has sent and what the Mac said of each.
public struct PhoneOutbox: Codable, Equatable, Sendable {
    public struct Sent: Codable, Equatable, Sendable {
        public let id: UUID
        public let proposal: String
        public let made: Date
    }

    public enum Status: Equatable, Sendable {
        /// Sent, and the Mac has not answered yet.
        case waiting(since: Date)
        case answered(Snapshot.Receipt.Outcome)
        /// The Mac never answered within the time a decision stays acceptable.
        case unanswered
    }

    public private(set) var sent: [Sent] = []

    public init() {}

    /// Whether a decision sent for `proposal` is still waiting on the Mac's answer.
    public func isWaiting(on proposal: String, receipts: [Snapshot.Receipt], at now: Date) -> Bool {
        if case .waiting = status(of: proposal, receipts: receipts, at: now) { return true }
        return false
    }

    public mutating func record(_ decision: Decision) {
        sent.append(Sent(id: decision.id, proposal: decision.proposal, made: decision.made.date))
        sent = Array(sent.suffix(CompanionLimits.receipts))
    }

    /// What became of the last decision sent for `proposal`, or nil when none was sent.
    public func status(of proposal: String, receipts: [Snapshot.Receipt], at now: Date) -> Status? {
        guard let last = sent.last(where: { $0.proposal == proposal }) else { return nil }
        if let receipt = receipts.last(where: { $0.decision == last.id }) {
            return .answered(receipt.outcome)
        }
        return now.timeIntervalSince(last.made) > CompanionLimits.decisionLifetime
            ? .unanswered
            : .waiting(since: last.made)
    }

    /// Forgets decisions older than a day, which no receipt can still answer.
    public mutating func prune(at now: Date) {
        sent.removeAll { now.timeIntervalSince($0.made) > 2 * CompanionLimits.decisionLifetime }
    }
}

extension Snapshot.Receipt.Outcome {
    /// What the phone says when the Mac did not take a decision, in the words the Mac's own
    /// review window uses. Nil for one that was taken, which the proposal's row shows.
    public var notice: String? {
        switch self {
        case .taken: nil
        case .changed: "This proposal changed as you decided. Nothing was run."
        case .unavailable: "This proposal can no longer be acted on. Nothing was run."
        case .notSaved: "The decision could not be saved, so nothing was run."
        case .late: "This reached your Mac too late. Nothing was run."
        }
    }
}

/// Sends one decision: checked against the pinned proposal, signed by the key the choice
/// needs, sealed to the Mac, and left at the relay.
public enum PhoneDecisions {
    public static func send(
        _ choice: Decision.Choice,
        from pin: ReviewPin,
        pairing: PhonePairing,
        keys: any PresenceKeys,
        relay: RelayClient,
        now: Date
    ) async throws -> Decision {
        guard choice.isOffered(by: pin.proposal) else { throw PhoneLinkError.notOffered }
        let decision = Decision(
            id: UUID(),
            proposal: pin.proposal.id,
            digest: pin.item.digest,
            choice: choice,
            made: WireDate(now)
        )
        let encoded = try Canonical.encode(decision)
        let message = try DecisionSigning.message(pairing: pairing.pairing, encoded: encoded)
        let signature: Data
        do {
            signature = choice.needsPresence
                ? try await keys.signApproval(message)
                : try await keys.signDismissal(message)
        } catch {
            throw (error as? PhoneLinkError) ?? .keys
        }
        let frame = try DecisionFrame.seal(
            SignedDecision(encoded: encoded, signature: signature),
            id: decision.id,
            pairing: pairing.pairing,
            from: try pairing.agreement(),
            to: pairing.mac
        )
        do {
            try await relay.postDecision(id: decision.id, frame: frame)
        } catch {
            throw PhoneLinkError.from(error)
        }
        return decision
    }
}

/// What is selected on a review screen, and what that selection shows and sends.
///
/// The screen draws from this and sends from this, so the action on screen and the choice in
/// the decision cannot come apart.
public struct ReviewSelection: Equatable, Sendable {
    /// The option whose action is on screen: as what will be done, or beside the text box as
    /// the suggestion a typed instruction is carried out against.
    public var optionIndex = 0
    /// Whether the person is writing their own instruction in place of the options.
    public var isCustom = false
    public var typed = ""

    public init() {}

    /// The option on screen, or nil when the index names none.
    public func option(in proposal: WireProposal) -> WireProposal.Option? {
        proposal.options.indices.contains(optionIndex) ? proposal.options[optionIndex] : nil
    }

    /// What was typed as it will be sent and carried out, or nil when it is empty or too long.
    public var instruction: String? {
        let cleaned = TypedText.cleaned(typed)
        return CompanionLimits.instructionFits(cleaned) ? cleaned : nil
    }

    /// How many characters past the limit the typed text runs, or zero.
    public var overflow: Int {
        max(0, TypedText.cleaned(typed).count - CompanionLimits.instructionCharacters)
    }

    /// Whether the proposal's offered rule can be accepted from this selection: it goes with
    /// the first option, and is shown only while that option is the one selected.
    public func showsOffer(for proposal: WireProposal) -> Bool {
        proposal.standingOffer != nil && optionIndex == 0 && !isCustom && proposal.isOpen
    }

    /// The choice an approval of this selection sends, or nil when there is nothing it could
    /// send. `always` accepts the offered rule and counts only where the offer is shown.
    public func approval(always: Bool, for proposal: WireProposal) -> Decision.Choice? {
        let choice: Decision.Choice
        if isCustom {
            guard !always, let instruction else { return nil }
            choice = .instruct(text: instruction, reference: optionIndex)
        } else {
            guard !always || showsOffer(for: proposal) else { return nil }
            choice = .approve(option: optionIndex, always: always)
        }
        return choice.isOffered(by: proposal) ? choice : nil
    }
}
