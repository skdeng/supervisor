import CryptoKit
import Foundation

/// What the Mac shows as a QR code to pair one phone: where the relay is, which pairing this
/// is, the Mac's public keys, and a secret that proves the phone saw this screen.
///
/// The secret is good for one enrollment within a few minutes. Every textual rendering is a
/// fixed placeholder, so an offer interpolated into a log line shows nothing.
public struct PairingOffer: Codable, Equatable, Sendable {
    public static let lifetime: TimeInterval = 5 * 60
    static let prefix = "SVPAIR1:"
    static let secretBytes = 32
    static let maximumTextBytes = 2048

    public let relay: URL
    /// Names the pairing at the relay. Random; it carries no meaning.
    public let pairing: String
    public let mac: MacIdentity
    let secret: Data
    /// Seconds since 1970, by the Mac's clock.
    public let expires: Int64

    public init(relay: URL, pairing: String, mac: MacIdentity, secret: Data, expires: Int64) {
        self.relay = relay
        self.pairing = pairing
        self.mac = mac
        self.secret = secret
        self.expires = expires
    }

    /// A fresh offer with a pairing id and a secret drawn from the system's random source.
    public static func make(relay: URL, mac: MacIdentity, now: Date) -> PairingOffer {
        PairingOffer(
            relay: relay,
            pairing: Base64URL.encode(Self.random(16)),
            mac: mac,
            secret: Self.random(secretBytes),
            expires: Int64(now.timeIntervalSince1970 + lifetime)
        )
    }

    /// The text a QR code carries.
    public var text: String {
        get throws { Self.prefix + Base64URL.encode(try Canonical.encode(self)) }
    }

    /// Reads a scanned code. Nil for anything that is not a whole, well-formed offer naming an
    /// `https` relay.
    public init?(text: String) {
        guard text.utf8.count <= Self.maximumTextBytes,
              text.hasPrefix(Self.prefix),
              let data = Base64URL.decode(String(text.dropFirst(Self.prefix.count))),
              let offer = try? Canonical.decode(PairingOffer.self, from: data),
              offer.isWellFormed
        else { return nil }
        self = offer
    }

    public func isExpired(now: Date) -> Bool {
        Int64(now.timeIntervalSince1970) >= expires
    }

    var isWellFormed: Bool {
        relay.scheme == "https"
            && !(relay.host ?? "").isEmpty
            && relay.user == nil
            && relay.password == nil
            && Self.isValidPairingID(pairing)
            && secret.count == Self.secretBytes
            && (try? mac.validated()) != nil
    }

    /// Anchored with `\A` and `\z`: ICU's `$` also matches before a trailing line terminator.
    public static func isValidPairingID(_ id: String) -> Bool {
        id.range(of: #"\A[A-Za-z0-9_-]{16,64}\z"#, options: .regularExpression) != nil
    }

    /// What the phone presents to the relay to enroll. Derived from the secret one way, so
    /// the relay, which is given only this token's hash by the Mac, never holds the secret
    /// that seals the hello.
    public var enrollmentToken: Data {
        derive("SuperVisor companion enrollment v1")
    }

    /// What the Mac registers with the relay when it creates the pairing.
    public var enrollmentTokenHash: String {
        SHA256.hash(data: enrollmentToken).map { String(format: "%02x", $0) }.joined()
    }

    var helloKey: SymmetricKey {
        SymmetricKey(data: derive("SuperVisor companion hello v1"))
    }

    private func derive(_ label: String) -> Data {
        let key = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: secret),
            salt: Data(pairing.utf8),
            info: Data(label.utf8),
            outputByteCount: 32
        )
        return key.withUnsafeBytes { Data($0) }
    }

    private static func random(_ count: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }
}

extension PairingOffer: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String { "PairingOffer(redacted)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: []) }
}

/// The phone's first message to the Mac: its public keys, readable only by a Mac holding the
/// offer's secret and writable only by a phone that scanned it.
///
/// HPKE in pre-shared-key mode, sealed to the Mac's agreement key with a key derived from the
/// offer's secret. The Mac's keys and the pairing id are bound in, so a hello made for one
/// offer opens under no other.
public enum PairingHello {
    static let maximumBytes = 2048

    public static func seal(_ phone: PhoneIdentity, offer: PairingOffer) throws -> Data {
        var hpke = try HPKE.Sender(
            recipientKey: try offer.mac.agreementKey(),
            ciphersuite: CompanionSeal.suite,
            info: info(offer),
            presharedKey: offer.helloKey,
            presharedKeyIdentifier: Data(offer.pairing.utf8)
        )
        let ciphertext = try hpke.seal(try Canonical.encode(phone))
        return hpke.encapsulatedKey + ciphertext
    }

    public static func open(
        _ frame: Data,
        offer: PairingOffer,
        mac: Curve25519.KeyAgreement.PrivateKey
    ) throws -> PhoneIdentity {
        guard frame.count <= maximumBytes else { throw CompanionError.tooLarge }
        guard frame.count > CompanionSeal.encapsulatedKeyBytes else { throw CompanionError.malformed }
        let plaintext: Data
        do {
            var hpke = try HPKE.Recipient(
                privateKey: mac,
                ciphersuite: CompanionSeal.suite,
                info: info(offer),
                encapsulatedKey: Data(frame.prefix(CompanionSeal.encapsulatedKeyBytes)),
                presharedKey: offer.helloKey,
                presharedKeyIdentifier: Data(offer.pairing.utf8)
            )
            plaintext = try hpke.open(Data(frame.dropFirst(CompanionSeal.encapsulatedKeyBytes)))
        } catch {
            throw CompanionError.badSignature
        }
        guard let phone = try? Canonical.decode(PhoneIdentity.self, from: plaintext) else {
            throw CompanionError.malformed
        }
        return try phone.validated()
    }

    private static func info(_ offer: PairingOffer) -> Data {
        Data("SuperVisor companion hello v1".utf8) + Data([0]) + Data(offer.pairing.utf8) + Data([0])
            + offer.mac.agreement + offer.mac.signing
    }
}

/// The Mac's answer to a hello: a random value it draws only once it holds that hello, sealed
/// to the phone the hello named.
///
/// The value goes into the pairing code. Someone who photographed the pairing screen can send
/// a hello of their own, but they must send it before the value exists, so they cannot pick
/// keys that make their code match another phone's. And only the phone whose hello the Mac
/// took can open the welcome, so a phone the Mac did not hear from shows no code at all.
public enum PairingWelcome {
    public static let valueBytes = 16
    static let maximumBytes = 256

    public static func makeValue() -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<valueBytes).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }

    public static func seal(
        _ value: Data,
        pairing: String,
        from mac: Curve25519.KeyAgreement.PrivateKey,
        to phone: PhoneIdentity
    ) throws -> Data {
        guard value.count == valueBytes else { throw CompanionError.malformed }
        return try CompanionSeal.seal(
            value,
            kind: .welcome,
            pairing: pairing,
            binding: Data(),
            from: mac,
            to: try phone.agreementKey()
        )
    }

    public static func open(
        _ frame: Data,
        pairing: String,
        to phone: Curve25519.KeyAgreement.PrivateKey,
        from mac: MacIdentity
    ) throws -> Data {
        guard frame.count <= maximumBytes else { throw CompanionError.tooLarge }
        let value = try CompanionSeal.open(
            frame,
            kind: .welcome,
            pairing: pairing,
            binding: Data(),
            to: phone,
            from: try mac.agreementKey()
        )
        guard value.count == valueBytes else { throw CompanionError.malformed }
        return value
    }
}

/// The four digits both screens show before the Mac's owner confirms a pairing.
///
/// They are a digest of the pairing id, every public key, and the welcome's value, so the Mac
/// and the phone show the same digits only when the phone the Mac heard from is the one in
/// the person's hand.
public enum PairingCode {
    public static func digits(
        pairing: String,
        mac: MacIdentity,
        phone: PhoneIdentity,
        welcome: Data
    ) -> String {
        let digest = LabelledDigest(
            label: "SuperVisor companion pairing code v1",
            of: Data(pairing.utf8) + Data([0])
                + mac.agreement + mac.signing
                + phone.agreement + phone.signing + phone.approval + phone.dismissal
                + welcome
        )
        let number = digest.bytes.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        return String(format: "%04d", number % 10_000)
    }
}

/// Base64 in the URL-safe alphabet with no padding.
public enum Base64URL {
    public static func encode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func decode(_ text: String) -> Data? {
        guard text.range(of: #"\A[A-Za-z0-9_-]*\z"#, options: .regularExpression) != nil else {
            return nil
        }
        var padded = text
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        padded += String(repeating: "=", count: (4 - padded.count % 4) % 4)
        return Data(base64Encoded: padded)
    }
}
