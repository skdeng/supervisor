import CompanionLink
import CryptoKit
import Foundation

/// One pairing with a phone, as the Mac keeps it: where the relay is, the Mac's own private
/// keys for this pairing, and the phone's public ones.
///
/// The keys are made for the pairing and discarded with it, so pairing again rotates them
/// all. Every textual rendering is a fixed placeholder.
struct CompanionPairing: Codable, Equatable, Sendable {
    let relay: URL
    let pairing: String
    /// X25519, raw. Opens what the phone seals to the Mac and authenticates what the Mac
    /// seals to the phone.
    let agreementKey: Data
    /// Ed25519, raw. Signs the Mac's requests to the relay.
    let signingKey: Data
    let phone: PhoneIdentity
    let paired: Date

    func agreement() throws -> Curve25519.KeyAgreement.PrivateKey {
        try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: agreementKey)
    }

    func signing() throws -> Curve25519.Signing.PrivateKey {
        try Curve25519.Signing.PrivateKey(rawRepresentation: signingKey)
    }

    var mac: MacIdentity {
        get throws {
            MacIdentity(
                agreement: try agreement().publicKey.rawRepresentation,
                signing: try signing().publicKey.rawRepresentation
            )
        }
    }

    /// Whether a stored record is one this app could have written: an `https` relay with no
    /// credentials, a pairing id of the accepted shape, and keys that all parse.
    var isValid: Bool {
        CompanionRelay.isUsable(relay)
            && PairingOffer.isValidPairingID(pairing)
            && (try? agreement()) != nil
            && (try? signing()) != nil
            && (try? phone.validated()) == phone
    }
}

extension CompanionPairing: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var description: String { "CompanionPairing(redacted)" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: []) }
}

/// The relay this Mac pairs through, and the token that lets it create a pairing there.
struct CompanionRelay: Codable, Equatable, Sendable {
    static let maximumTokenCharacters = 256

    let address: URL
    let adminToken: String

    /// Reads what the person typed. Nil unless the address is an `https` origin and the token
    /// is printable ASCII with no spaces, which is all a bearer token can be.
    init?(address: String, adminToken: String) {
        let token = adminToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
              Self.isUsable(url),
              token.range(of: #"\A[\x21-\x7E]{16,256}\z"#, options: .regularExpression) != nil
        else { return nil }
        var components = URLComponents()
        components.scheme = "https"
        components.host = url.host
        components.port = url.port
        guard let origin = components.url else { return nil }
        self.address = origin
        self.adminToken = token
    }

    static func isUsable(_ url: URL) -> Bool {
        url.scheme == "https" && !(url.host ?? "").isEmpty && url.user == nil && url.password == nil
    }

    var isValid: Bool {
        CompanionRelay(address: address.absoluteString, adminToken: adminToken) == self
    }
}

extension CompanionRelay: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var description: String { "CompanionRelay(redacted)" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: []) }
}

/// The companion's secrets in the Keychain: the relay's admin token and the current pairing.
///
/// A stored item that is oversized, unreadable, or not one this app could have written reads
/// as absent, as a site grant does (`SiteVault`).
struct CompanionVault: Sendable {
    static let service = "com.supervisor.SuperVisor.companion"
    static let maximumItemBytes = 16 << 10
    private static let relayAccount = "relay"
    private static let pairingAccount = "pairing"

    let store: any SecretStore

    init(store: any SecretStore = KeychainSecretStore(service: CompanionVault.service)) {
        self.store = store
    }

    func relay() -> CompanionRelay? {
        guard let relay = read(CompanionRelay.self, account: Self.relayAccount), relay.isValid else { return nil }
        return relay
    }

    func save(_ relay: CompanionRelay) throws {
        try store.write(try JSONEncoder().encode(relay), account: Self.relayAccount)
    }

    func pairing() -> CompanionPairing? {
        guard let pairing = read(CompanionPairing.self, account: Self.pairingAccount), pairing.isValid else {
            return nil
        }
        return pairing
    }

    func save(_ pairing: CompanionPairing) throws {
        try store.write(try JSONEncoder().encode(pairing), account: Self.pairingAccount)
    }

    func deletePairing() throws {
        try store.delete(account: Self.pairingAccount)
    }

    private func read<Value: Decodable>(_ type: Value.Type, account: String) -> Value? {
        guard let data = try? store.read(account: account), data.count <= Self.maximumItemBytes else {
            return nil
        }
        return try? JSONDecoder().decode(type, from: data)
    }
}
