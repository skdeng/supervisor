import CryptoKit
import Foundation

/// The proof a request to the relay came from one of a pairing's two devices.
///
/// Each request is signed with the device's Ed25519 key over its method, path, body, the time,
/// and a nonce the relay accepts once. The relay holds only the public keys, so it can check a
/// request and can make none of its own. `Vectors/relay-request.json` pins the signed bytes
/// for the relay's own implementation.
public struct RelayRequestSignature: Equatable, Sendable {
    public enum Role: String, Codable, Sendable {
        case mac, phone
    }

    public static let roleHeader = "X-SV-Role"
    public static let timeHeader = "X-SV-Time"
    public static let nonceHeader = "X-SV-Nonce"
    public static let signatureHeader = "X-SV-Signature"
    /// How far a request's time may sit from the relay's clock, in seconds.
    public static let clockAllowance: Int64 = 300

    public let role: Role
    /// Seconds since 1970.
    public let time: Int64
    public let nonce: String
    public let signature: Data

    public init(role: Role, time: Int64, nonce: String, signature: Data) {
        self.role = role
        self.time = time
        self.nonce = nonce
        self.signature = signature
    }

    public var headers: [String: String] {
        [
            Self.roleHeader: role.rawValue,
            Self.timeHeader: String(time),
            Self.nonceHeader: nonce,
            Self.signatureHeader: signature.base64EncodedString()
        ]
    }

    /// The signed bytes: seven lines joined by a line feed. `path` is the request target as
    /// sent, query included, and it names the pairing, so a signature made for one pairing or
    /// one endpoint verifies for no other. Nil when a part holds a line feed of its own, which
    /// would let two different requests share one set of signed bytes.
    public static func canonical(
        method: String,
        path: String,
        body: Data,
        time: Int64,
        nonce: String,
        role: Role
    ) -> Data? {
        let bodyHash = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
        let lines = ["SVR1", method.uppercased(), path, bodyHash, String(time), nonce, role.rawValue]
        guard lines.allSatisfy({ !$0.contains(where: \.isNewline) }) else { return nil }
        return Data(lines.joined(separator: "\n").utf8)
    }

    public static func sign(
        method: String,
        path: String,
        body: Data,
        role: Role,
        key: Curve25519.Signing.PrivateKey,
        now: Date
    ) throws -> RelayRequestSignature {
        let time = Int64(now.timeIntervalSince1970)
        var generator = SystemRandomNumberGenerator()
        let nonce = Base64URL.encode(
            Data((0..<16).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
        )
        guard let signed = canonical(method: method, path: path, body: body, time: time, nonce: nonce, role: role)
        else { throw CompanionError.malformed }
        return RelayRequestSignature(role: role, time: time, nonce: nonce, signature: try key.signature(for: signed))
    }

    public func verifies(
        method: String,
        path: String,
        body: Data,
        key: Curve25519.Signing.PublicKey
    ) -> Bool {
        guard let signed = Self.canonical(method: method, path: path, body: body, time: time, nonce: nonce, role: role)
        else { return false }
        return key.isValidSignature(signature, for: signed)
    }
}
