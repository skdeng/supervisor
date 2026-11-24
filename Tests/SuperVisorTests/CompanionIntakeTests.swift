import CompanionLink
import CryptoKit
import Foundation
import Testing

@testable import SuperVisor

private let pairing = "Zm9vYmFyYmF6cXV4MTIzNA"
private let now = Date(timeIntervalSince1970: 1_763_900_000)

private func proposal(
    id: String = "unused-gym",
    action: String = "Draft a cancellation email to the gym.",
    status: Proposal.Status = .proposed,
    offer: StandingOffer? = StandingOffer(condition: "when a gym bills", action: "draft it", basis: nil)
) -> Proposal {
    Proposal(
        id: id,
        title: "Cancel the gym membership",
        why: nil,
        options: [
            ProposalOption(label: "Draft the email", action: action),
            ProposalOption(label: "Remind me", action: "Raise this again in two weeks."),
        ],
        kind: nil,
        created: Date(timeIntervalSince1970: 1_763_800_000),
        expires: nil,
        status: status,
        result: status == .done ? "Drafted." : nil,
        isCleared: false,
        standingOffer: offer
    )
}

/// A paired Mac and phone with keys of their own.
private struct Devices {
    let macAgreement = Curve25519.KeyAgreement.PrivateKey()
    let phoneAgreement = Curve25519.KeyAgreement.PrivateKey()
    let phoneSigning = Curve25519.Signing.PrivateKey()
    let approval = P256.Signing.PrivateKey()
    let dismissal = P256.Signing.PrivateKey()

    var mac: MacIdentity {
        MacIdentity(
            agreement: macAgreement.publicKey.rawRepresentation,
            signing: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        )
    }

    var phone: PhoneIdentity {
        PhoneIdentity(
            agreement: phoneAgreement.publicKey.rawRepresentation,
            signing: phoneSigning.publicKey.rawRepresentation,
            approval: approval.publicKey.x963Representation,
            dismissal: dismissal.publicKey.x963Representation,
            name: "Test iPhone"
        )
    }

    /// The frame the phone would send for `choice` on `shown`, signed with the key that
    /// choice needs unless `signer` names another.
    func frame(
        _ choice: Decision.Choice,
        on shown: Proposal,
        id: UUID = UUID(),
        made: Date = now,
        signer: P256.Signing.PrivateKey? = nil
    ) throws -> (id: UUID, frame: Data) {
        let decision = Decision(
            id: id,
            proposal: shown.id,
            digest: SnapshotItem.digest(of: try shown.companionEncoding()),
            choice: choice,
            made: WireDate(made)
        )
        let key = signer ?? (choice.needsPresence ? approval : dismissal)
        let signed = try DecisionSigning.sign(decision, pairing: pairing) {
            try key.signature(for: $0).rawRepresentation
        }
        return (id, try DecisionFrame.seal(signed, id: id, pairing: pairing, from: phoneAgreement, to: mac))
    }
}

@MainActor
private final class FakeDecider: ProposalDeciding {
    enum Call: Equatable {
        case approve(Proposal, option: Int, always: Bool)
        case instruct(Proposal, reference: Int, text: String)
        case dismiss(Proposal)
        case clear(Proposal)
    }

    var proposals: [Proposal]
    /// What the folder holds, which `proposals` becomes on the next refresh.
    var onDisk: [Proposal]?
    var refusal: DecisionRefusal?
    private(set) var calls: [Call] = []
    private(set) var refreshes = 0

    init(_ proposals: [Proposal]) {
        self.proposals = proposals
    }

    func refreshProposals() async {
        refreshes += 1
        if let onDisk { proposals = onDisk }
    }

    func approve(_ displayed: Proposal, option: Int, always: Bool) -> DecisionRefusal? {
        calls.append(.approve(displayed, option: option, always: always))
        return refusal
    }

    func instruct(_ displayed: Proposal, reference: Int, text: String) -> DecisionRefusal? {
        calls.append(.instruct(displayed, reference: reference, text: text))
        return refusal
    }

    func dismiss(displayed: Proposal) -> DecisionRefusal? {
        calls.append(.dismiss(displayed))
        return refusal
    }

    func clear(displayed: Proposal) -> DecisionRefusal? {
        calls.append(.clear(displayed))
        return refusal
    }
}

@MainActor
@Suite struct PhoneDecisionIntakeTests {
    private let devices = Devices()
    private let folder = ScratchFolder()

    private var ledgerURL: URL { folder.url.appendingPathComponent("ledger.json") }

    private func intake(_ decider: FakeDecider) -> PhoneDecisionIntake {
        PhoneDecisionIntake(decider: decider, ledgerURL: ledgerURL)
    }

    private func take(
        _ sent: (id: UUID, frame: Data),
        with intake: PhoneDecisionIntake,
        filedAs: UUID? = nil,
        at time: Date = now
    ) async {
        await intake.take(
            frame: sent.frame,
            filedAs: filedAs ?? sent.id,
            pairing: pairing,
            mac: devices.macAgreement,
            phone: devices.phone,
            now: time
        )
    }

    private func outcome(_ intake: PhoneDecisionIntake) -> Snapshot.Receipt.Outcome? {
        intake.ledger.entries.last.flatMap(\.outcome)
    }

    @Test func anApprovalReachesProVisorWithTheCopyOnFile() async throws {
        defer { folder.remove() }
        let shown = proposal()
        let decider = FakeDecider([shown])
        let intake = intake(decider)

        await take(try devices.frame(.approve(option: 1, always: false), on: shown), with: intake)

        #expect(decider.calls == [.approve(shown, option: 1, always: false)])
        #expect(outcome(intake) == .taken)
    }

    @Test func acceptingTheOfferedRuleReachesProVisorAsAlways() async throws {
        defer { folder.remove() }
        let shown = proposal()
        let decider = FakeDecider([shown])
        let intake = intake(decider)

        await take(try devices.frame(.approve(option: 0, always: true), on: shown), with: intake)

        #expect(decider.calls == [.approve(shown, option: 0, always: true)])
    }

    @Test func aRuleClaimedBesideAnotherOptionRunsNothing() async throws {
        defer { folder.remove() }
        let shown = proposal()
        let decider = FakeDecider([shown])
        let intake = intake(decider)

        await take(try devices.frame(.approve(option: 1, always: true), on: shown), with: intake)

        #expect(decider.calls.isEmpty)
        #expect(outcome(intake) == .unavailable)
    }

    @Test func aRuleClaimedOnAProposalThatOffersNoneRunsNothing() async throws {
        defer { folder.remove() }
        let shown = proposal(offer: nil)
        let decider = FakeDecider([shown])
        let intake = intake(decider)

        await take(try devices.frame(.approve(option: 0, always: true), on: shown), with: intake)

        #expect(decider.calls.isEmpty)
        #expect(outcome(intake) == .unavailable)
    }

    @Test(arguments: [
        Decision.Choice.approve(option: 2, always: false),
        .instruct(text: "Call them instead.", reference: 5),
        .instruct(text: String(repeating: "a", count: 601), reference: 0),
        .clear,
    ])
    func aChoiceTheScreenDoesNotOfferForAnOpenProposalRunsNothing(_ choice: Decision.Choice) async throws {
        defer { folder.remove() }
        let shown = proposal()
        let decider = FakeDecider([shown])
        let intake = intake(decider)

        await take(try devices.frame(choice, on: shown), with: intake)

        #expect(decider.calls.isEmpty)
        #expect(outcome(intake) == .unavailable)
    }

    @Test func aFinishedProposalIsNeitherDismissedNorApproved() async throws {
        defer { folder.remove() }
        let finished = proposal(status: .done)
        let decider = FakeDecider([finished])
        let intake = intake(decider)

        await take(try devices.frame(.dismiss, on: finished), with: intake)
        await take(try devices.frame(.approve(option: 0, always: false), on: finished), with: intake)

        #expect(decider.calls.isEmpty)
        #expect(intake.ledger.entries.map(\.outcome) == [.unavailable, .unavailable])
    }

    @Test func aTypedInstructionReachesProVisorAsTyped() async throws {
        defer { folder.remove() }
        let shown = proposal()
        let decider = FakeDecider([shown])
        let intake = intake(decider)

        await take(try devices.frame(.instruct(text: "Call them instead.", reference: 1), on: shown), with: intake)

        #expect(decider.calls == [.instruct(shown, reference: 1, text: "Call them instead.")])
    }

    @Test func aDismissalAndAClearEachTakeTheirOwnGuardedPath() async throws {
        defer { folder.remove() }
        let open = proposal()
        let finished = proposal(id: "finished", status: .done)
        let decider = FakeDecider([open, finished])
        let intake = intake(decider)

        await take(try devices.frame(.dismiss, on: open), with: intake)
        await take(try devices.frame(.clear, on: finished), with: intake)

        #expect(decider.calls == [.dismiss(open), .clear(finished)])
    }

    @Test func aDecisionOnTextTheFileNoLongerHoldsRunsNothing() async throws {
        defer { folder.remove() }
        let shown = proposal()
        let rewritten = proposal(action: "Send a cancellation email to the gym.")
        let decider = FakeDecider([rewritten])
        let intake = intake(decider)

        await take(try devices.frame(.approve(option: 0, always: false), on: shown), with: intake)

        #expect(decider.calls.isEmpty)
        #expect(outcome(intake) == .changed)
    }

    @Test func theFolderIsReadAgainBeforeADecisionIsJudged() async throws {
        defer { folder.remove() }
        let shown = proposal()
        let decider = FakeDecider([shown])
        decider.onDisk = [proposal(action: "Send a cancellation email to the gym.")]
        let intake = intake(decider)

        await take(try devices.frame(.approve(option: 0, always: false), on: shown), with: intake)

        #expect(decider.refreshes == 1)
        #expect(decider.calls.isEmpty)
        #expect(outcome(intake) == .changed)
    }

    @Test func aDecisionOnAProposalNoLongerOnFileRunsNothing() async throws {
        defer { folder.remove() }
        let decider = FakeDecider([])
        let intake = intake(decider)

        await take(try devices.frame(.dismiss, on: proposal()), with: intake)

        #expect(decider.calls.isEmpty)
        #expect(outcome(intake) == .unavailable)
    }

    @Test func aDecisionIsActedOnOnce() async throws {
        defer { folder.remove() }
        let shown = proposal()
        let decider = FakeDecider([shown])
        let intake = intake(decider)
        let sent = try devices.frame(.approve(option: 0, always: false), on: shown)

        await take(sent, with: intake)
        await take(sent, with: intake)

        #expect(decider.calls.count == 1)
        #expect(intake.ledger.entries.count == 1)
    }

    @Test func theSameFrameDeliveredTwiceAtOnceIsActedOnOnce() async throws {
        defer { folder.remove() }
        let shown = proposal()
        let decider = FakeDecider([shown])
        let intake = intake(decider)
        let sent = try devices.frame(.approve(option: 0, always: false), on: shown)

        async let first: Void = take(sent, with: intake)
        async let second: Void = take(sent, with: intake)
        _ = await (first, second)

        #expect(decider.calls.count == 1)
        #expect(intake.ledger.entries.count == 1)
        #expect(intake.ledger.receipts.count == 1)
    }

    @Test func aDecisionWhoseIDCannotBeKeptRunsNothing() async throws {
        defer { folder.remove() }
        let shown = proposal()
        let decider = FakeDecider([shown])
        let unwritable = folder.url.appendingPathComponent("absent/ledger.json")
        let intake = PhoneDecisionIntake(decider: decider, ledgerURL: unwritable)

        await take(try devices.frame(.approve(option: 0, always: false), on: shown), with: intake)

        #expect(decider.calls.isEmpty)
        #expect(decider.refreshes == 0)
        #expect(outcome(intake) == .notSaved)
    }

    @Test func aDecisionInterruptedMidwayIsNotTakenUpAgain() async throws {
        defer { folder.remove() }
        let shown = proposal()
        let sent = try devices.frame(.approve(option: 0, always: false), on: shown)
        // What the ledger holds when the app stops between entering the id and settling it.
        var interrupted = PhoneDecisionLedger()
        let answer1 = interrupted.begin(sent.id, proposal: shown.id, now: now)
        #expect(answer1)
        try interrupted.save(to: ledgerURL)

        let afterRelaunch = FakeDecider([shown])
        let intake = intake(afterRelaunch)
        await take(sent, with: intake)

        #expect(afterRelaunch.calls.isEmpty)
        #expect(intake.ledger.receipts.isEmpty)
    }

    @Test func aProposalAboutProVisorItselfIsNotApprovedFromThePhone() async throws {
        defer { folder.remove() }
        let improvement = Proposal(
            id: "improve-reading",
            title: "Let me read attachments",
            why: nil,
            options: [ProposalOption(label: "Suggested", action: "Add a tool that reads attachments.")],
            kind: Proposal.improvementKind,
            created: Date(timeIntervalSince1970: 1_763_800_000),
            expires: nil,
            status: .proposed,
            result: nil,
            isCleared: false
        )
        let decider = FakeDecider([improvement])
        let intake = intake(decider)

        await take(try devices.frame(.approve(option: 0, always: false), on: improvement), with: intake)
        await take(try devices.frame(.instruct(text: "Do it.", reference: 0), on: improvement), with: intake)

        #expect(decider.calls.isEmpty)
        #expect(intake.ledger.entries.map(\.outcome) == [.unavailable, .unavailable])
    }

    @Test func aDecisionActedOnBeforeARelaunchIsNotActedOnAfterIt() async throws {
        defer { folder.remove() }
        let shown = proposal()
        let sent = try devices.frame(.approve(option: 0, always: false), on: shown)
        await take(sent, with: intake(FakeDecider([shown])))

        let afterRelaunch = FakeDecider([shown])
        await take(sent, with: intake(afterRelaunch))

        #expect(afterRelaunch.calls.isEmpty)
    }

    @Test func aDecisionOlderThanTwelveHoursRunsNothing() async throws {
        defer { folder.remove() }
        let shown = proposal()
        let decider = FakeDecider([shown])
        let intake = intake(decider)
        let made = now.addingTimeInterval(-12 * 3600 - 1)

        await take(try devices.frame(.approve(option: 0, always: false), on: shown, made: made), with: intake)

        #expect(decider.calls.isEmpty)
        #expect(outcome(intake) == .late)
    }

    @Test func aDecisionJustInsideTwelveHoursIsTaken() async throws {
        defer { folder.remove() }
        let shown = proposal()
        let decider = FakeDecider([shown])
        let intake = intake(decider)
        let made = now.addingTimeInterval(-12 * 3600 + 1)

        await take(try devices.frame(.approve(option: 0, always: false), on: shown, made: made), with: intake)

        #expect(outcome(intake) == .taken)
    }

    @Test func aDecisionDatedWellAheadOfTheMacsClockRunsNothing() async throws {
        defer { folder.remove() }
        let shown = proposal()
        let decider = FakeDecider([shown])
        let intake = intake(decider)

        await take(
            try devices.frame(.dismiss, on: shown, made: now.addingTimeInterval(11 * 60)),
            with: intake
        )

        #expect(decider.calls.isEmpty)
        #expect(outcome(intake) == .late)
    }

    @Test func anApprovalSignedWithoutTheApprovalKeyLeavesNoTrace() async throws {
        defer { folder.remove() }
        let shown = proposal()
        let decider = FakeDecider([shown])
        let intake = intake(decider)

        await take(
            try devices.frame(.approve(option: 0, always: false), on: shown, signer: devices.dismissal),
            with: intake
        )

        #expect(decider.calls.isEmpty)
        #expect(decider.refreshes == 0)
        #expect(intake.ledger.entries.isEmpty)
    }

    @Test func aFrameFiledUnderAnotherIDLeavesNoTrace() async throws {
        defer { folder.remove() }
        let shown = proposal()
        let decider = FakeDecider([shown])
        let intake = intake(decider)

        await take(try devices.frame(.dismiss, on: shown), with: intake, filedAs: UUID())

        #expect(decider.calls.isEmpty)
        #expect(intake.ledger.entries.isEmpty)
    }

    @Test(arguments: [
        (DecisionRefusal.changed, Snapshot.Receipt.Outcome.changed),
        (.unavailable, .unavailable),
        (.notSaved, .notSaved),
        (.appMissing, .unavailable),
        (.handoffFolder, .unavailable),
    ])
    func whatProVisorRefusesIsWhatThePhoneIsTold(_ refusal: DecisionRefusal, _ expected: Snapshot.Receipt.Outcome) async throws {
        defer { folder.remove() }
        let shown = proposal()
        let decider = FakeDecider([shown])
        decider.refusal = refusal
        let intake = intake(decider)

        await take(try devices.frame(.approve(option: 0, always: false), on: shown), with: intake)

        #expect(outcome(intake) == expected)
    }
}

@Suite struct SharedLimitTests {
    @Test func thePhonesInstructionLimitIsTheMacsLimitOnAnAction() {
        #expect(CompanionLimits.instructionCharacters == Proposal.actionLimit)
    }
}

@Suite struct PhoneDecisionLedgerTests {
    private let first = UUID(uuidString: "6F1B2C3D-0000-4000-8000-000000000001")!
    private let second = UUID(uuidString: "6F1B2C3D-0000-4000-8000-000000000002")!

    @Test func anEntryIsKeptForADayAndThenDropped() {
        var ledger = PhoneDecisionLedger()
        let answer2 = ledger.begin(first, proposal: "a", now: now)
        #expect(answer2)

        let answer3 = ledger.begin(second, proposal: "b", now: now.addingTimeInterval(24 * 3600))
        #expect(answer3)
        #expect(ledger.contains(first))

        let answer4 = ledger.begin(UUID(), proposal: "c", now: now.addingTimeInterval(24 * 3600 + 1))
        #expect(answer4)
        #expect(!ledger.contains(first))
        #expect(ledger.contains(second))
    }

    @Test func anEntryOutlivesTheTimeItsDecisionStaysAcceptable() {
        #expect(PhoneDecisionLedger.retention > CompanionLimits.decisionLifetime + CompanionLimits.clockAllowance)
    }

    @Test func aFullLedgerTakesNoNewDecisionUntilAnEntryAgesOut() {
        var ledger = PhoneDecisionLedger()
        for _ in 0..<PhoneDecisionLedger.maximumEntries {
            let answer5 = ledger.begin(UUID(), proposal: "p", now: now)
            #expect(answer5)
        }

        let answer6 = ledger.begin(first, proposal: "p", now: now.addingTimeInterval(3600))
        #expect(!answer6)
        #expect(!ledger.contains(first))
        #expect(ledger.entries.count == PhoneDecisionLedger.maximumEntries)

        let answer7 = ledger.begin(first, proposal: "p", now: now.addingTimeInterval(24 * 3600 + 1))
        #expect(answer7)
        #expect(ledger.entries.map(\.decision) == [first])
    }

    @Test func receiptsAreTheNewestFortySettledOldestFirst() {
        var ledger = PhoneDecisionLedger()
        let ids = (0..<45).map { _ in UUID() }
        for id in ids {
            let answer8 = ledger.begin(id, proposal: "p", now: now)
            #expect(answer8)
            ledger.settle(id, outcome: .taken)
        }
        let answer9 = ledger.begin(first, proposal: "p", now: now)
        #expect(answer9)

        #expect(ledger.receipts.map(\.decision) == Array(ids.suffix(40)))
    }

    @Test func aProposalNameThisAppCouldNotHoldIsNotKept() {
        var ledger = PhoneDecisionLedger()
        let answer10 = ledger.begin(first, proposal: String(repeating: "x", count: 8000), now: now)
        #expect(answer10)
        #expect(ledger.entries.first?.proposal == "")
    }

    @Test func aSavedLedgerReadsBackAndIsPrivateToTheUser() throws {
        let folder = ScratchFolder()
        defer { folder.remove() }
        let url = folder.url.appendingPathComponent("ledger.json")
        var ledger = PhoneDecisionLedger()
        let answer11 = ledger.begin(first, proposal: "unused-gym", now: now)
        #expect(answer11)
        ledger.settle(first, outcome: .late)
        let answer12 = ledger.begin(second, proposal: "../escape", now: now)
        #expect(answer12)

        try ledger.save(to: url)

        #expect(PhoneDecisionLedger.load(from: url) == ledger)
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }

    @Test func aFileThatIsNotALedgerReadsAsEmpty() throws {
        let folder = ScratchFolder()
        defer { folder.remove() }
        let url = folder.url.appendingPathComponent("ledger.json")

        try Data("not json".utf8).write(to: url)
        #expect(PhoneDecisionLedger.load(from: url).entries.isEmpty)

        try Data(repeating: UInt8(ascii: " "), count: PhoneDecisionLedger.maximumFileBytes + 1).write(to: url)
        #expect(PhoneDecisionLedger.load(from: url).entries.isEmpty)

        #expect(PhoneDecisionLedger.load(from: folder.url.appendingPathComponent("absent.json")).entries.isEmpty)
    }

    @Test func aFullLedgerOfTheLongestEntriesStaysUnderTheSizeItIsReadAt() throws {
        let folder = ScratchFolder()
        defer { folder.remove() }
        let url = folder.url.appendingPathComponent("ledger.json")
        var ledger = PhoneDecisionLedger()
        for _ in 0..<PhoneDecisionLedger.maximumEntries {
            let id = UUID()
            let answer13 = ledger.begin(id, proposal: String(repeating: "p", count: 64), now: now)
            #expect(answer13)
            ledger.settle(id, outcome: .unavailable)
        }

        try ledger.save(to: url)

        #expect(PhoneDecisionLedger.load(from: url).entries.count == PhoneDecisionLedger.maximumEntries)
    }

    @Test func anEntryThatDoesNotParseIsDroppedAndTheRestKept() throws {
        let folder = ScratchFolder()
        defer { folder.remove() }
        let url = folder.url.appendingPathComponent("ledger.json")
        let stored: [[String: Any]] = [
            ["decision": first.uuidString, "proposal": "unused-gym", "outcome": "taken", "recorded": 1_763_900_000.0],
            ["decision": "not-a-uuid", "proposal": "unused-gym", "outcome": "taken", "recorded": 1_763_900_000.0],
            ["decision": second.uuidString, "proposal": "../escape", "outcome": "taken", "recorded": 1_763_900_000.0],
            ["decision": second.uuidString, "proposal": "unused-gym", "outcome": "approved", "recorded": 1_763_900_000.0],
        ]
        try JSONSerialization.data(withJSONObject: stored).write(to: url)

        #expect(PhoneDecisionLedger.load(from: url).entries.map(\.decision) == [first])
    }
}

@Suite struct ProposalCompareAndSetTests {
    private func folder(holding fields: [String: Any]) throws -> ScratchFolder {
        let folder = ScratchFolder()
        try JSONSerialization.data(withJSONObject: fields)
            .write(to: folder.url.appendingPathComponent("unused-gym.json"))
        return folder
    }

    private let fields: [String: Any] = [
        "title": "Cancel the gym membership",
        "action": "Draft a cancellation email to the gym.",
        "created": "2026-11-20T10:00:00Z",
    ]

    private func onDisk(_ folder: ScratchFolder) throws -> Proposal {
        try #require(ProposalStore.load(from: folder.url).first)
    }

    @Test func aDecisionIsWrittenWhileTheFileHoldsTheCopyItWasMadeOn() throws {
        let folder = try folder(holding: fields)
        defer { folder.remove() }
        let shown = try onDisk(folder)

        try ProposalStore.record(id: shown.id, in: folder.url, status: .dismissed, expecting: shown)

        #expect(try onDisk(folder).status == .dismissed)
    }

    @Test func aDecisionOnACopyTheAgentHasRewrittenWritesNothing() throws {
        let folder = try folder(holding: fields)
        defer { folder.remove() }
        let shown = try onDisk(folder)
        var rewritten = fields
        rewritten["action"] = "Send a cancellation email to the gym."
        try JSONSerialization.data(withJSONObject: rewritten)
            .write(to: folder.url.appendingPathComponent("unused-gym.json"))

        #expect(throws: ProposalStore.Changed()) {
            try ProposalStore.record(id: shown.id, in: folder.url, choice: .option(0), expecting: shown)
        }

        let after = try onDisk(folder)
        #expect(after.recommended.action == "Send a cancellation email to the gym.")
        #expect(after.choice == nil)
    }

    @Test func anApprovalDoesNotLandOnAProposalDismissedSinceItWasShown() throws {
        let folder = try folder(holding: fields)
        defer { folder.remove() }
        let shown = try onDisk(folder)
        try ProposalStore.record(id: shown.id, in: folder.url, status: .dismissed)

        #expect(throws: ProposalStore.Changed()) {
            try ProposalStore.record(id: shown.id, in: folder.url, choice: .option(0), expecting: shown)
        }

        let after = try onDisk(folder)
        #expect(after.status == .dismissed)
        #expect(after.choice == nil)
    }

    @Test func aDecisionOnAFileThatIsGoneWritesNothing() throws {
        let folder = try folder(holding: fields)
        defer { folder.remove() }
        let shown = try onDisk(folder)
        try FileManager.default.removeItem(at: folder.url.appendingPathComponent("unused-gym.json"))

        #expect(throws: ProposalStore.Changed()) {
            try ProposalStore.record(id: shown.id, in: folder.url, status: .dismissed, expecting: shown)
        }
        #expect(ProposalStore.load(from: folder.url).isEmpty)
    }

    @Test func aFileReplacedByALinkIsNeverWrittenThrough() throws {
        let folder = try folder(holding: fields)
        defer { folder.remove() }
        let shown = try onDisk(folder)
        let file = folder.url.appendingPathComponent("unused-gym.json")
        let elsewhere = folder.url.appendingPathComponent("elsewhere.txt")
        try FileManager.default.moveItem(at: file, to: elsewhere)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: elsewhere)
        let before = try Data(contentsOf: elsewhere)

        #expect(throws: ProposalStore.Changed()) {
            try ProposalStore.record(id: shown.id, in: folder.url, status: .dismissed, expecting: shown)
        }
        #expect(try Data(contentsOf: elsewhere) == before)
    }
}

@Suite struct LogSpacingTests {
    @Test func theFirstLineOfAKindIsWrittenAndThenOnePerInterval() {
        var spacing = LogSpacing<String>()
        let answer14 = spacing.admits("refused", at: now)
        #expect(answer14)
        let answer15 = spacing.admits("refused", at: now.addingTimeInterval(29))
        #expect(!answer15)
        let answer16 = spacing.admits("refused", at: now.addingTimeInterval(30))
        #expect(answer16)
        let answer17 = spacing.admits("refused", at: now.addingTimeInterval(31))
        #expect(!answer17)
    }

    @Test func eachKindIsSpacedOnItsOwn() {
        var spacing = LogSpacing<String>()
        let answer18 = spacing.admits("refused", at: now)
        #expect(answer18)
        let answer19 = spacing.admits("repeated", at: now.addingTimeInterval(1))
        #expect(answer19)
    }
}
