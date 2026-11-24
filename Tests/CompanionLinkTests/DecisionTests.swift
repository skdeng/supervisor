import CompanionLink
import CryptoKit
import Foundation
import Testing

@Suite struct DecisionTests {
    let devices = TestDevices()

    private func decision(_ choice: Decision.Choice, id: UUID = UUID()) throws -> Decision {
        Decision(
            id: id,
            proposal: "unused-gym",
            digest: try SnapshotItem(sampleProposal(), state: .idle).digest,
            choice: choice,
            made: WireDate(Date(timeIntervalSince1970: 1_763_900_100))
        )
    }

    private func sealed(_ signed: SignedDecision, id: UUID) throws -> Data {
        try DecisionFrame.seal(signed, id: id, pairing: testPairing, from: devices.phoneAgreement, to: devices.mac)
    }

    private func open(_ frame: Data, id: UUID, phone: PhoneIdentity? = nil) throws -> Decision {
        try DecisionFrame.open(
            frame,
            id: id,
            pairing: testPairing,
            to: devices.macAgreement,
            from: phone ?? devices.phone
        )
    }

    @Test(arguments: [
        Decision.Choice.approve(option: 1, always: false),
        .approve(option: 0, always: true),
        .instruct(text: "Call them instead.", reference: 0)
    ])
    func aChoiceThatStartsARunVerifiesUnderTheApprovalKey(_ choice: Decision.Choice) throws {
        let made = try decision(choice)
        let signed = try DecisionSigning.sign(made, pairing: testPairing, with: devices.approvalSigner)
        #expect(choice.needsPresence)
        #expect(try open(sealed(signed, id: made.id), id: made.id) == made)
    }

    @Test(arguments: [Decision.Choice.dismiss, .clear])
    func aChoiceThatStartsNothingVerifiesUnderTheDismissalKey(_ choice: Decision.Choice) throws {
        let made = try decision(choice)
        let signed = try DecisionSigning.sign(made, pairing: testPairing, with: devices.dismissalSigner)
        #expect(!choice.needsPresence)
        #expect(try open(sealed(signed, id: made.id), id: made.id) == made)
    }

    @Test func anApprovalSignedWithTheDismissalKeyIsRefused() throws {
        let made = try decision(.approve(option: 0, always: false))
        let signed = try DecisionSigning.sign(made, pairing: testPairing, with: devices.dismissalSigner)
        #expect(throws: CompanionError.badSignature) {
            try open(sealed(signed, id: made.id), id: made.id)
        }
    }

    @Test func aDismissalSignedWithTheApprovalKeyIsRefused() throws {
        let made = try decision(.dismiss)
        let signed = try DecisionSigning.sign(made, pairing: testPairing, with: devices.approvalSigner)
        #expect(throws: CompanionError.badSignature) {
            try open(sealed(signed, id: made.id), id: made.id)
        }
    }

    @Test func aSignatureMadeInAnotherPairingIsRefused() throws {
        let made = try decision(.approve(option: 0, always: false))
        let signed = try DecisionSigning.sign(made, pairing: "YW5vdGhlci1wYWlyaW5nLWlk", with: devices.approvalSigner)
        #expect(throws: CompanionError.badSignature) {
            try DecisionSigning.verify(signed, pairing: testPairing, phone: devices.phone)
        }
    }

    @Test func aDismissalRewrittenAsAnApprovalIsRefused() throws {
        let dismissal = try decision(.dismiss)
        let signed = try DecisionSigning.sign(dismissal, pairing: testPairing, with: devices.dismissalSigner)
        let approval = Decision(
            id: dismissal.id,
            proposal: dismissal.proposal,
            digest: dismissal.digest,
            choice: .approve(option: 0, always: true),
            made: dismissal.made
        )
        let forged = SignedDecision(encoded: try Canonical.encode(approval), signature: signed.signature)
        #expect(throws: CompanionError.badSignature) {
            try DecisionSigning.verify(forged, pairing: testPairing, phone: devices.phone)
        }
    }

    @Test func aFrameFiledUnderAnotherIDDoesNotOpen() throws {
        let made = try decision(.dismiss)
        let signed = try DecisionSigning.sign(made, pairing: testPairing, with: devices.dismissalSigner)
        #expect(throws: CompanionError.badSignature) {
            try open(sealed(signed, id: made.id), id: UUID())
        }
    }

    @Test func aDecisionWhoseOwnIDDiffersFromItsFilingIsRefused() throws {
        let made = try decision(.dismiss)
        let signed = try DecisionSigning.sign(made, pairing: testPairing, with: devices.dismissalSigner)
        let filedAs = UUID()
        #expect(throws: CompanionError.mismatch) {
            try open(sealed(signed, id: filedAs), id: filedAs)
        }
    }

    @Test func aFrameSealedByAnotherPhoneDoesNotOpen() throws {
        let made = try decision(.dismiss)
        let signed = try DecisionSigning.sign(made, pairing: testPairing, with: devices.dismissalSigner)
        let stranger = TestDevices(seed: 60)
        let frame = try DecisionFrame.seal(
            signed,
            id: made.id,
            pairing: testPairing,
            from: stranger.phoneAgreement,
            to: devices.mac
        )
        #expect(throws: CompanionError.badSignature) {
            try open(frame, id: made.id)
        }
    }

    @Test func anInstructionPastTheFrameLimitIsNotSealed() throws {
        let made = try decision(.instruct(text: String(repeating: "é", count: 6000), reference: 0))
        let signed = try DecisionSigning.sign(made, pairing: testPairing, with: devices.approvalSigner)
        #expect(throws: CompanionError.tooLarge) {
            try sealed(signed, id: made.id)
        }
    }

    /// Instructions at one limit or the other. The third is the largest a fitting instruction
    /// encodes to: 600 characters that JSON writes as six-byte escapes.
    @Test(arguments: [
        String(repeating: "😀", count: 600),
        String(repeating: "é", count: 600),
        String(repeating: "\u{1}", count: 600),
    ])
    func anInstructionThatFitsTheLimitsFitsAFrame(_ text: String) throws {
        #expect(CompanionLimits.instructionFits(text))
        let made = try decision(.instruct(text: text, reference: 2))
        let signed = try DecisionSigning.sign(made, pairing: testPairing, with: devices.approvalSigner)
        #expect(try open(sealed(signed, id: made.id), id: made.id) == made)
    }

    @Test func sixHundredCharactersOfManyBytesEachDoNotFit() {
        let families = String(repeating: "👨‍👩‍👧‍👦", count: 600)
        #expect(families.count == 600)
        #expect(!CompanionLimits.instructionFits(families))
    }

    @Test(arguments: ["", String(repeating: "a", count: 601)])
    func anEmptyOrOverlongInstructionDoesNotFit(_ text: String) {
        #expect(!CompanionLimits.instructionFits(text))
    }

    @Test func aSignatureIsNotMadeUnderAPairingIDOfTheWrongShape() throws {
        let made = try decision(.dismiss)
        #expect(throws: CompanionError.malformed) {
            try DecisionSigning.sign(made, pairing: "has\u{0}zero", with: devices.dismissalSigner)
        }
    }
}

@Suite struct DecisionTimelinessTests {
    private let now = Date(timeIntervalSince1970: 1_763_900_000)

    private func decision(made: Date) -> Decision {
        Decision(
            id: UUID(),
            proposal: "unused-gym",
            digest: LabelledDigest(label: "test", of: Data()),
            choice: .dismiss,
            made: WireDate(made)
        )
    }

    @Test(arguments: [0, -1, -12 * 3600, 10 * 60] as [TimeInterval])
    func aDecisionInsideTheWindowIsTimely(_ offset: TimeInterval) {
        #expect(decision(made: now.addingTimeInterval(offset)).isTimely(at: now))
    }

    @Test(arguments: [-12 * 3600 - 1, 10 * 60 + 1, 86_400 * 365] as [TimeInterval])
    func aDecisionOutsideTheWindowIsNot(_ offset: TimeInterval) {
        #expect(!decision(made: now.addingTimeInterval(offset)).isTimely(at: now))
    }

    @Test(arguments: [.nan, .infinity, -.infinity] as [Double])
    func aTimeThatIsNotAMomentIsNeverTimely(_ interval: Double) {
        #expect(!decision(made: Date(timeIntervalSinceReferenceDate: interval)).isTimely(at: now))
    }
}

@Suite struct OfferedChoiceTests {
    private let open = sampleProposal()
    private let finished = sampleProposal(status: .done, result: "Drafted.")

    @Test func aScreenOffersWhatAnOpenProposalAllows() {
        #expect(Decision.Choice.approve(option: 0, always: false).isOffered(by: open))
        #expect(Decision.Choice.approve(option: 1, always: false).isOffered(by: open))
        #expect(Decision.Choice.approve(option: 0, always: true).isOffered(by: open))
        #expect(Decision.Choice.instruct(text: "Call them instead.", reference: 1).isOffered(by: open))
        #expect(Decision.Choice.dismiss.isOffered(by: open))
        #expect(Decision.Choice.dismiss.isOffered(by: sampleProposal(status: .failed)))
        #expect(Decision.Choice.approve(option: 0, always: false).isOffered(by: sampleProposal(status: .failed)))
        #expect(Decision.Choice.clear.isOffered(by: finished))
    }

    @Test(arguments: [
        Decision.Choice.approve(option: 2, always: false),
        .approve(option: -1, always: false),
        .approve(option: 1, always: true),
        .instruct(text: "Call them instead.", reference: 2),
        .instruct(text: "", reference: 0),
        .instruct(text: String(repeating: "a", count: 601), reference: 0),
        .clear,
    ])
    func aChoiceAnOpenProposalDoesNotOfferIsRefused(_ choice: Decision.Choice) {
        #expect(!choice.isOffered(by: open))
    }

    @Test func aRuleIsNotAcceptedWhereNoneIsOffered() {
        #expect(!Decision.Choice.approve(option: 0, always: true).isOffered(by: sampleProposal(standingOffer: nil)))
    }

    @Test func aProposalAboutProVisorItselfIsNeverApproved() {
        let improvement = sampleProposal(kind: WireProposal.improvementKind)
        #expect(!Decision.Choice.approve(option: 0, always: false).isOffered(by: improvement))
        #expect(!Decision.Choice.instruct(text: "Do it.", reference: 0).isOffered(by: improvement))
        #expect(Decision.Choice.dismiss.isOffered(by: improvement))
    }

    @Test(arguments: [
        Decision.Choice.approve(option: 0, always: false),
        .instruct(text: "Again.", reference: 0),
        .dismiss,
    ])
    func aFinishedProposalOffersOnlyClearing(_ choice: Decision.Choice) {
        #expect(!choice.isOffered(by: finished))
    }

    @Test func aResultAlreadyClearedIsNotClearedAgain() {
        #expect(!Decision.Choice.clear.isOffered(by: sampleProposal(status: .done, isCleared: true)))
    }
}
