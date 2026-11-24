import CryptoKit
import Foundation

/// Seals one message from one paired device to the other, so the relay that stores it can
/// neither read it nor write one of its own.
///
/// Each frame is HPKE in authenticated mode (RFC 9180): sealed to the recipient's agreement
/// key and authenticated by the sender's, with a fresh encapsulated key per frame. A frame is
/// the 32-byte encapsulated key followed by the ciphertext.
///
/// Both agreement keys live as long as the pairing, so a key copied off either device opens
/// every frame that device was sent until the pairing is made again. Authenticated mode also
/// lets the holder of a device's own agreement key seal frames to that device in the other's
/// name. A copy of the phone's key could therefore show the phone a snapshot the Mac never
/// wrote; it could not make the Mac act on one, since a decision is judged against the Mac's
/// own files and signed by keys that never leave the phone's Secure Enclave.
public enum CompanionSeal {
    public enum Kind: UInt8, Sendable {
        /// Mac to phone.
        case snapshot = 1
        /// Phone to Mac.
        case decision = 2
        /// Mac to phone, once, while pairing.
        case welcome = 3
    }

    static let suite = HPKE.Ciphersuite.Curve25519_SHA256_ChachaPoly
    static let encapsulatedKeyBytes = 32

    /// `binding` is what the relay files the frame under (a revision, a decision's id). It is
    /// authenticated with the frame, so a relay that files a frame under another label hands
    /// over one that does not open.
    public static func seal(
        _ plaintext: Data,
        kind: Kind,
        pairing: String,
        binding: Data,
        from sender: Curve25519.KeyAgreement.PrivateKey,
        to recipient: Curve25519.KeyAgreement.PublicKey
    ) throws -> Data {
        var hpke = try HPKE.Sender(
            recipientKey: recipient,
            ciphersuite: suite,
            info: info(kind: kind, pairing: pairing),
            authenticatedBy: sender
        )
        let ciphertext = try hpke.seal(plaintext, authenticating: binding)
        return hpke.encapsulatedKey + ciphertext
    }

    public static func open(
        _ frame: Data,
        kind: Kind,
        pairing: String,
        binding: Data,
        to recipient: Curve25519.KeyAgreement.PrivateKey,
        from sender: Curve25519.KeyAgreement.PublicKey
    ) throws -> Data {
        guard frame.count > encapsulatedKeyBytes else { throw CompanionError.malformed }
        let encapsulated = frame.prefix(encapsulatedKeyBytes)
        let ciphertext = frame.dropFirst(encapsulatedKeyBytes)
        do {
            var hpke = try HPKE.Recipient(
                privateKey: recipient,
                ciphersuite: suite,
                info: info(kind: kind, pairing: pairing),
                encapsulatedKey: Data(encapsulated),
                authenticatedBy: sender
            )
            return try hpke.open(Data(ciphertext), authenticating: binding)
        } catch {
            throw CompanionError.badSignature
        }
    }

    private static func info(kind: Kind, pairing: String) -> Data {
        Data("SuperVisor companion frame v1".utf8) + Data([0, kind.rawValue, 0]) + Data(pairing.utf8)
    }
}

/// The Mac's snapshot as a sealed frame.
public enum SnapshotFrame {
    public static func seal(
        _ snapshot: Snapshot,
        pairing: String,
        from mac: Curve25519.KeyAgreement.PrivateKey,
        to phone: PhoneIdentity
    ) throws -> Data {
        let frame = try CompanionSeal.seal(
            try Canonical.encode(snapshot),
            kind: .snapshot,
            pairing: pairing,
            binding: binding(revision: snapshot.revision),
            from: mac,
            to: try phone.agreementKey()
        )
        guard frame.count <= CompanionLimits.sealedSnapshotBytes else { throw CompanionError.tooLarge }
        return frame
    }

    /// Opens the frame the relay filed under `revision`. A frame that opens to a snapshot of
    /// another revision is refused, so the number the phone orders by is the one the Mac wrote.
    public static func open(
        _ frame: Data,
        revision: Int64,
        pairing: String,
        to phone: Curve25519.KeyAgreement.PrivateKey,
        from mac: MacIdentity
    ) throws -> Snapshot {
        guard frame.count <= CompanionLimits.sealedSnapshotBytes else { throw CompanionError.tooLarge }
        let plaintext = try CompanionSeal.open(
            frame,
            kind: .snapshot,
            pairing: pairing,
            binding: binding(revision: revision),
            to: phone,
            from: try mac.agreementKey()
        )
        guard let snapshot = try? Canonical.decode(Snapshot.self, from: plaintext) else {
            throw CompanionError.malformed
        }
        guard snapshot.revision == revision else { throw CompanionError.mismatch }
        return snapshot
    }

    static func binding(revision: Int64) -> Data {
        withUnsafeBytes(of: revision.bigEndian) { Data($0) }
    }
}
