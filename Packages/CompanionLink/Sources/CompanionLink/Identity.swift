import CryptoKit
import Foundation

public enum CompanionError: Error, Equatable, Sendable {
    /// Bytes that do not parse as what they were handed over as.
    case malformed
    case tooLarge
    /// A signature that does not verify under the key the claim needs.
    case badSignature
    /// A frame whose inside names something other than its outside.
    case mismatch
}

/// The Mac's public keys, as the pairing code carries them.
public struct MacIdentity: Codable, Equatable, Hashable, Sendable {
    /// X25519. Frames to the Mac are sealed to it; frames from the Mac are authenticated by it.
    public let agreement: Data
    /// Ed25519. Signs the Mac's requests to the relay.
    public let signing: Data

    public init(agreement: Data, signing: Data) {
        self.agreement = agreement
        self.signing = signing
    }

    public func agreementKey() throws -> Curve25519.KeyAgreement.PublicKey {
        try CompanionKeys.agreement(agreement)
    }

    public func signingKey() throws -> Curve25519.Signing.PublicKey {
        try CompanionKeys.signing(signing)
    }

    public func validated() throws -> MacIdentity {
        _ = try agreementKey()
        _ = try signingKey()
        return self
    }
}

/// The phone's public keys and its name, as its hello carries them.
public struct PhoneIdentity: Codable, Equatable, Hashable, Sendable {
    /// X25519. Frames to the phone are sealed to it; frames from the phone are authenticated
    /// by it.
    public let agreement: Data
    /// Ed25519. Signs the phone's requests to the relay.
    public let signing: Data
    /// P-256, X9.63. Held in the phone's Secure Enclave and usable only with the person's
    /// face, once per signature. Signs every decision that starts a run or makes a rule.
    public let approval: Data
    /// P-256, X9.63. Held in the phone's Secure Enclave with no further condition. Signs
    /// dismissals, so a copy of the phone's other keys cannot send one.
    public let dismissal: Data
    /// The phone's own name for itself, shown in the Mac's settings.
    public let name: String

    public init(agreement: Data, signing: Data, approval: Data, dismissal: Data, name: String) {
        self.agreement = agreement
        self.signing = signing
        self.approval = approval
        self.dismissal = dismissal
        self.name = Self.displayName(name)
    }

    public func agreementKey() throws -> Curve25519.KeyAgreement.PublicKey {
        try CompanionKeys.agreement(agreement)
    }

    public func signingKey() throws -> Curve25519.Signing.PublicKey {
        try CompanionKeys.signing(signing)
    }

    public func approvalKey() throws -> P256.Signing.PublicKey {
        try CompanionKeys.enclave(approval)
    }

    public func dismissalKey() throws -> P256.Signing.PublicKey {
        try CompanionKeys.enclave(dismissal)
    }

    /// The identity with every key parsed and its name as the Mac may show it. A hello is
    /// decoded from bytes another device wrote, and decoding alone checks none of this.
    public func validated() throws -> PhoneIdentity {
        _ = try agreementKey()
        _ = try signingKey()
        _ = try approvalKey()
        _ = try dismissalKey()
        // One key in two roles would let a signature made without the person's face stand
        // in for one made with it.
        guard approval != dismissal else { throw CompanionError.malformed }
        return PhoneIdentity(
            agreement: agreement,
            signing: signing,
            approval: approval,
            dismissal: dismissal,
            name: name
        )
    }

    /// A device name on one line with control and format characters removed, cut to the limit.
    public static func displayName(_ raw: String) -> String {
        let scalars = raw.unicodeScalars.filter { scalar in
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .surrogate, .privateUse, .unassigned:
                false
            default:
                true
            }
        }
        let cleaned = String(String.UnicodeScalarView(scalars))
            .trimmingCharacters(in: .whitespaces)
        return String(cleaned.prefix(CompanionLimits.deviceNameCharacters))
    }
}

enum CompanionKeys {
    /// Any 32 bytes parse as an X25519 key, including the few that agree to nothing with
    /// every other key. A frame cannot be sealed to one of those, so a key is accepted only
    /// once an agreement with it succeeds.
    static func agreement(_ data: Data) throws -> Curve25519.KeyAgreement.PublicKey {
        guard data.count == 32,
              let key = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: data),
              (try? Curve25519.KeyAgreement.PrivateKey().sharedSecretFromKeyAgreement(with: key)) != nil
        else { throw CompanionError.malformed }
        return key
    }

    static func signing(_ data: Data) throws -> Curve25519.Signing.PublicKey {
        guard data.count == 32, let key = try? Curve25519.Signing.PublicKey(rawRepresentation: data) else {
            throw CompanionError.malformed
        }
        return key
    }

    static func enclave(_ data: Data) throws -> P256.Signing.PublicKey {
        guard data.count == 65, let key = try? P256.Signing.PublicKey(x963Representation: data) else {
            throw CompanionError.malformed
        }
        return key
    }
}
