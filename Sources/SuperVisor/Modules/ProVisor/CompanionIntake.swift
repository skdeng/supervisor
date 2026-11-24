import CompanionLink
import CryptoKit
import Foundation

/// What intake needs of ProVisor: the proposals on file, read fresh, and the guarded ways to
/// decide one. `ProVisorCenter` is the one that exists in the app; tests supply their own.
@MainActor
protocol ProposalDeciding: AnyObject {
    var proposals: [Proposal] { get }
    /// Reads the proposals folder, so `proposals` is what the folder held when this returns
    /// unless the folder kept changing meanwhile.
    func refreshProposals() async
    func approve(_ displayed: Proposal, option: Int, always: Bool) -> DecisionRefusal?
    func instruct(_ displayed: Proposal, reference: Int, text: String) -> DecisionRefusal?
    func dismiss(displayed: Proposal) -> DecisionRefusal?
    func clear(displayed: Proposal) -> DecisionRefusal?
}

extension ProVisorCenter: ProposalDeciding {}

/// What became of each decision the phone sent, kept on disk.
///
/// It is what makes a decision count once: one whose id is here is never acted on again,
/// whether the relay handed it over twice or someone replayed it. Decisions are told apart by
/// their signed id alone. An id is entered before its decision is acted on and given its
/// outcome after, so a decision interrupted in between is not taken up a second time.
///
/// An entry is kept for a day, twice as long as a decision stays acceptable, and no entry
/// younger than that is ever dropped to make room: a full ledger takes no new decision.
struct PhoneDecisionLedger: Equatable {
    struct Entry: Equatable {
        let decision: UUID
        /// The proposal the decision named, or empty when it named none this app could hold.
        let proposal: String
        /// Nil while the decision is being acted on, and for one that was interrupted there.
        var outcome: Snapshot.Receipt.Outcome?
        let recorded: Date
    }

    static let retention: TimeInterval = 2 * CompanionLimits.decisionLifetime
    static let maximumEntries = 500
    static let maximumFileBytes = 256 << 10

    private(set) var entries: [Entry]

    init(entries: [Entry] = []) {
        self.entries = Array(entries.suffix(Self.maximumEntries))
    }

    func contains(_ decision: UUID) -> Bool {
        entries.contains { $0.decision == decision }
    }

    /// Enters a decision as being acted on. False when the ledger is full of entries still
    /// inside their retention, in which case the decision must not be acted on.
    mutating func begin(_ decision: UUID, proposal: String, now: Date) -> Bool {
        entries.removeAll { now.timeIntervalSince($0.recorded) > Self.retention }
        guard entries.count < Self.maximumEntries else { return false }
        entries.append(Entry(
            decision: decision,
            proposal: Proposal.isValidID(proposal) ? proposal : "",
            outcome: nil,
            recorded: now
        ))
        return true
    }

    mutating func settle(_ decision: UUID, outcome: Snapshot.Receipt.Outcome) {
        guard let index = entries.firstIndex(where: { $0.decision == decision }) else { return }
        entries[index].outcome = outcome
    }

    /// The newest outcomes, for the phone to show beside what it sent.
    var receipts: [Snapshot.Receipt] {
        entries
            .compactMap { entry in
                entry.outcome.map {
                    Snapshot.Receipt(decision: entry.decision, proposal: entry.proposal, outcome: $0)
                }
            }
            .suffix(CompanionLimits.receipts)
    }

    /// Reads the ledger at `url`. A missing, oversized, or unreadable file is an empty ledger,
    /// and an entry that does not parse is dropped.
    static func load(from url: URL) -> PhoneDecisionLedger {
        guard let data = try? Data(contentsOf: url),
              data.count <= maximumFileBytes,
              let stored = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        else { return PhoneDecisionLedger() }
        return PhoneDecisionLedger(entries: stored.compactMap { fields in
            guard let decision = (fields["decision"] as? String).flatMap(UUID.init(uuidString:)),
                  let proposal = fields["proposal"] as? String,
                  proposal.isEmpty || Proposal.isValidID(proposal),
                  let recorded = fields["recorded"] as? Double, recorded.isFinite
            else { return nil }
            let outcome: Snapshot.Receipt.Outcome?
            switch fields["outcome"] {
            case nil:
                outcome = nil
            case let name as String:
                guard let named = Snapshot.Receipt.Outcome(rawValue: name) else { return nil }
                outcome = named
            default:
                return nil
            }
            return Entry(
                decision: decision,
                proposal: proposal,
                outcome: outcome,
                recorded: Date(timeIntervalSince1970: recorded)
            )
        })
    }

    func save(to url: URL) throws {
        let stored: [[String: Any]] = entries.map { entry in
            var fields: [String: Any] = [
                "decision": entry.decision.uuidString,
                "proposal": entry.proposal,
                "recorded": entry.recorded.timeIntervalSince1970,
            ]
            fields["outcome"] = entry.outcome?.rawValue
            return fields
        }
        let data = try JSONSerialization.data(withJSONObject: stored, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

/// Takes decisions made on the paired phone and puts each to ProVisor exactly as a tap in the
/// review window would be put.
///
/// A decision arrives over a relay that is not trusted, minutes or hours after the phone
/// showed the proposal. So before it reaches ProVisor it must: open and verify as the paired
/// phone's (`DecisionFrame`), be one this Mac has not taken up before, be recent, name by
/// digest the bytes of the proposal as it stands on file now, and be a choice a screen showing
/// that proposal offers. Only then is the on-file copy handed to ProVisor as the copy that was
/// displayed, where the review window's own refusals apply and the write is a compare-and-set
/// against the file.
@MainActor
final class PhoneDecisionIntake {
    private enum Unanswered: Hashable {
        case rejected(String)
        case repeated
        case full
    }

    private let decider: ProposalDeciding
    private let ledgerURL: URL
    /// The copy intake works from, so a save that fails cannot let a decision be acted on
    /// twice while the app runs.
    private(set) var ledger: PhoneDecisionLedger
    /// The relay decides how many frames arrive, so the lines for frames that get no answer
    /// are spaced out.
    private var unansweredLines = LogSpacing<Unanswered>()

    init(decider: ProposalDeciding, ledgerURL: URL) {
        self.decider = decider
        self.ledgerURL = ledgerURL
        ledger = PhoneDecisionLedger.load(from: ledgerURL)
    }

    /// Deals with the frame the relay filed under `id`. When it returns the frame is finished
    /// with, whatever became of it, and can be deleted from the relay.
    func take(
        frame: Data,
        filedAs id: UUID,
        pairing: String,
        mac: Curve25519.KeyAgreement.PrivateKey,
        phone: PhoneIdentity,
        now: Date = Date()
    ) async {
        let decision: Decision
        do {
            decision = try DecisionFrame.open(frame, id: id, pairing: pairing, to: mac, from: phone)
        } catch {
            // Nothing the paired phone sealed and signed, so there is nobody to answer.
            let reason = Self.logName(error)
            log(.rejected(reason), "phone decision rejected: \(reason)", at: now)
            return
        }
        guard !ledger.contains(decision.id) else {
            log(.repeated, "phone decision repeated", at: now)
            return
        }
        // The id goes into the ledger, and the ledger onto disk, before anything is done
        // about the decision: a decision whose id could not be kept runs nothing, as an
        // approval whose choice could not be written runs nothing.
        guard ledger.begin(decision.id, proposal: decision.proposal, now: now) else {
            log(.full, "phone decision not taken: ledger full", at: now)
            return
        }
        do {
            try ledger.save(to: ledgerURL)
        } catch {
            ledger.settle(decision.id, outcome: .notSaved)
            AppLog.error(.provisor, "phone decision ledger not saved")
            return
        }

        let outcome = await outcome(of: decision, now: now)
        ledger.settle(decision.id, outcome: outcome)
        do {
            try ledger.save(to: ledgerURL)
        } catch {
            AppLog.error(.provisor, "phone decision ledger not saved")
        }
        AppLog.notice(.provisor, "phone decision \(Self.logName(decision.choice)): \(outcome.rawValue)")
    }

    private func log(_ kind: Unanswered, _ message: String, at now: Date) {
        if unansweredLines.admits(kind, at: now) {
            AppLog.error(.provisor, message)
        } else {
            AppLog.debug(.provisor, message)
        }
    }

    private func outcome(of decision: Decision, now: Date) async -> Snapshot.Receipt.Outcome {
        guard decision.isTimely(at: now) else { return .late }
        guard Proposal.isValidID(decision.proposal) else { return .unavailable }

        // The published list can trail the folder by a file-system event, so the folder is
        // read again before the decision is judged against it.
        await decider.refreshProposals()
        guard let onFile = decider.proposals.first(where: { $0.id == decision.proposal }) else {
            return .unavailable
        }
        guard let encoded = try? onFile.companionEncoding(),
              SnapshotItem.digest(of: encoded) == decision.digest
        else { return .changed }
        // A choice the phone's screen does not offer for this proposal is not one a person
        // made on it, whatever signed it.
        guard decision.choice.isOffered(by: onFile.wire) else { return .unavailable }

        return Self.outcome(for: put(decision.choice, on: onFile))
    }

    private func put(_ choice: Decision.Choice, on onFile: Proposal) -> DecisionRefusal? {
        switch choice {
        case let .approve(option, always):
            return decider.approve(onFile, option: option, always: always)
        case let .instruct(text, reference):
            return decider.instruct(onFile, reference: reference, text: text)
        case .dismiss:
            return decider.dismiss(displayed: onFile)
        case .clear:
            return decider.clear(displayed: onFile)
        }
    }

    static func outcome(for refusal: DecisionRefusal?) -> Snapshot.Receipt.Outcome {
        switch refusal {
        case nil: .taken
        case .changed: .changed
        case .notSaved: .notSaved
        case .unavailable, .appMissing, .handoffFolder: .unavailable
        }
    }

    private static func logName(_ choice: Decision.Choice) -> String {
        switch choice {
        case .approve(_, always: true): "approve always"
        case .approve: "approve"
        case .instruct: "instruct"
        case .dismiss: "dismiss"
        case .clear: "clear"
        }
    }

    private static func logName(_ error: Error) -> String {
        switch error as? CompanionError {
        case .malformed: "malformed"
        case .tooLarge: "too large"
        case .badSignature: "bad signature"
        case .mismatch: "mismatch"
        case nil: "unreadable"
        }
    }
}
