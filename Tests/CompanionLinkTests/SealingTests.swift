import CompanionLink
import CryptoKit
import Foundation
import Testing

@Suite struct SnapshotFrameTests {
    let devices = TestDevices()

    private func sealed(_ snapshot: Snapshot) throws -> Data {
        try SnapshotFrame.seal(snapshot, pairing: testPairing, from: devices.macAgreement, to: devices.phone)
    }

    private func open(
        _ frame: Data,
        revision: Int64,
        pairing: String = testPairing,
        mac: MacIdentity? = nil
    ) throws -> Snapshot {
        try SnapshotFrame.open(
            frame,
            revision: revision,
            pairing: pairing,
            to: devices.phoneAgreement,
            from: mac ?? devices.mac
        )
    }

    @Test func thePhoneOpensWhatTheMacSealed() throws {
        let snapshot = try sampleSnapshot()
        #expect(try open(sealed(snapshot), revision: snapshot.revision) == snapshot)
    }

    @Test func sealingTheSameSnapshotTwiceGivesDifferentFrames() throws {
        let snapshot = try sampleSnapshot()
        #expect(try sealed(snapshot) != sealed(snapshot))
    }

    @Test func aFrameFiledUnderAnotherRevisionDoesNotOpen() throws {
        let snapshot = try sampleSnapshot()
        #expect(throws: CompanionError.badSignature) {
            try open(sealed(snapshot), revision: snapshot.revision + 1)
        }
    }

    @Test func aSnapshotWhoseOwnRevisionDiffersFromItsFilingIsRefused() throws {
        let snapshot = try sampleSnapshot(revision: 7)
        let frame = try CompanionSeal.seal(
            try Canonical.encode(snapshot),
            kind: .snapshot,
            pairing: testPairing,
            binding: withUnsafeBytes(of: Int64(8).bigEndian) { Data($0) },
            from: devices.macAgreement,
            to: devices.phoneAgreement.publicKey
        )
        #expect(throws: CompanionError.mismatch) {
            try open(frame, revision: 8)
        }
    }

    @Test func aChangedByteDoesNotOpen() throws {
        let snapshot = try sampleSnapshot()
        var frame = try sealed(snapshot)
        frame[frame.count - 1] ^= 1
        #expect(throws: CompanionError.badSignature) {
            try open(frame, revision: snapshot.revision)
        }
    }

    @Test func aFrameSealedByAnotherMacDoesNotOpen() throws {
        let snapshot = try sampleSnapshot()
        let stranger = TestDevices(seed: 40)
        let frame = try SnapshotFrame.seal(
            snapshot,
            pairing: testPairing,
            from: stranger.macAgreement,
            to: devices.phone
        )
        #expect(throws: CompanionError.badSignature) {
            try open(frame, revision: snapshot.revision)
        }
    }

    @Test func aFrameFromAnotherPairingDoesNotOpen() throws {
        let snapshot = try sampleSnapshot()
        #expect(throws: CompanionError.badSignature) {
            try open(sealed(snapshot), revision: snapshot.revision, pairing: "YW5vdGhlci1wYWlyaW5nLWlk")
        }
    }

    @Test func aDecisionFrameDoesNotOpenAsASnapshot() throws {
        let snapshot = try sampleSnapshot()
        let frame = try CompanionSeal.seal(
            try Canonical.encode(snapshot),
            kind: .decision,
            pairing: testPairing,
            binding: withUnsafeBytes(of: snapshot.revision.bigEndian) { Data($0) },
            from: devices.macAgreement,
            to: devices.phoneAgreement.publicKey
        )
        #expect(throws: CompanionError.badSignature) {
            try open(frame, revision: snapshot.revision)
        }
    }

    @Test func aSnapshotPastTheSizeLimitIsNotSealed() throws {
        let filler = String(repeating: "x", count: 600)
        let items = try (0..<1300).map { index in
            try SnapshotItem(sampleProposal(id: "p-\(index)", why: filler), state: .idle)
        }
        #expect(throws: CompanionError.tooLarge) {
            try sealed(sampleSnapshot(items: items))
        }
    }

    @Test func aFramePastTheSizeLimitIsRefusedUnopened() {
        #expect(throws: CompanionError.tooLarge) {
            try open(Data(repeating: 0, count: CompanionLimits.sealedSnapshotBytes + 1), revision: 1)
        }
    }

    @Test func aFrameTooShortToHoldAKeyIsMalformed() {
        #expect(throws: CompanionError.malformed) {
            try open(Data(repeating: 0, count: 32), revision: 1)
        }
    }
}
