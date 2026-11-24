import CompanionLink
import CryptoKit
import Foundation

/// Keys built from fixed bytes, so a test that compares two digests or codes gives the same
/// answer on every run.
struct TestDevices {
    let macAgreement: Curve25519.KeyAgreement.PrivateKey
    let macSigning: Curve25519.Signing.PrivateKey
    let phoneAgreement: Curve25519.KeyAgreement.PrivateKey
    let phoneSigning: Curve25519.Signing.PrivateKey
    let approval: P256.Signing.PrivateKey
    let dismissal: P256.Signing.PrivateKey

    init(seed: UInt8 = 1) {
        func bytes(_ offset: UInt8) -> Data { Data(repeating: seed &+ offset, count: 32) }
        macAgreement = try! Curve25519.KeyAgreement.PrivateKey(rawRepresentation: bytes(0))
        macSigning = try! Curve25519.Signing.PrivateKey(rawRepresentation: bytes(1))
        phoneAgreement = try! Curve25519.KeyAgreement.PrivateKey(rawRepresentation: bytes(2))
        phoneSigning = try! Curve25519.Signing.PrivateKey(rawRepresentation: bytes(3))
        approval = try! P256.Signing.PrivateKey(rawRepresentation: bytes(4))
        dismissal = try! P256.Signing.PrivateKey(rawRepresentation: bytes(5))
    }

    var mac: MacIdentity {
        MacIdentity(
            agreement: macAgreement.publicKey.rawRepresentation,
            signing: macSigning.publicKey.rawRepresentation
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

    func approvalSigner(_ message: Data) throws -> Data {
        try approval.signature(for: message).rawRepresentation
    }

    func dismissalSigner(_ message: Data) throws -> Data {
        try dismissal.signature(for: message).rawRepresentation
    }
}

let testPairing = "Zm9vYmFyYmF6cXV4MTIzNA"

func sampleProposal(
    id: String = "unused-gym",
    title: String = "Cancel the gym membership",
    why: String? = "No visit since March.",
    options: [WireProposal.Option] = [
        .init(label: "Draft the email", action: "Draft a cancellation email to the gym."),
        .init(label: "Remind me", action: "Raise this again in two weeks.")
    ],
    kind: String? = "subscription",
    created: Date = Date(timeIntervalSince1970: 1_763_900_000.125),
    expires: Date? = Date(timeIntervalSince1970: 1_764_500_000),
    status: WireProposal.Status = .proposed,
    result: String? = nil,
    isCleared: Bool = false,
    standingOffer: WireProposal.Offer? = .init(
        condition: "when a gym bills an unused membership",
        action: "draft the cancellation",
        basis: "approved 3 of 3"
    ),
    under: String? = nil,
    isAutomatic: Bool = false,
    decided: Date? = nil,
    choice: WireProposal.Choice? = nil,
    site: String? = nil,
    handedOff: Date? = nil
) -> WireProposal {
    WireProposal(
        id: id,
        title: title,
        why: why,
        options: options,
        kind: kind,
        created: WireDate(created),
        expires: expires.map(WireDate.init),
        status: status,
        result: result,
        isCleared: isCleared,
        standingOffer: standingOffer,
        under: under,
        isAutomatic: isAutomatic,
        decided: decided.map(WireDate.init),
        choice: choice,
        site: site,
        handedOff: handedOff.map(WireDate.init)
    )
}

func sampleSnapshot(revision: Int64 = 1_763_900_000_000, items: [SnapshotItem]? = nil) throws -> Snapshot {
    Snapshot(
        revision: revision,
        published: WireDate(Date(timeIntervalSince1970: 1_763_900_000)),
        mode: .active,
        items: try items ?? [SnapshotItem(sampleProposal(), state: .idle)],
        signIns: [.init(host: "bank.example.com", name: "Bank")],
        receipts: [.init(decision: UUID(uuidString: "6F1B2C3D-0000-4000-8000-000000000001")!, proposal: "old-one", outcome: .taken)]
    )
}

/// The repository's root, found from this file's own path.
func repositoryRoot(file: String = #filePath) -> URL {
    URL(fileURLWithPath: file)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
}
