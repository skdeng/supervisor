import CompanionLink
import CompanionLinkTesting
import CompanionPhone
import CryptoKit
import Foundation

/// The Mac's half of the link, done with the package's own functions.
struct TestMac {
    let agreement = Curve25519.KeyAgreement.PrivateKey()
    let signing = Curve25519.Signing.PrivateKey()
    let relay: InMemoryRelay
    let base = URL(string: "https://relay.example.com")!
    let now: @Sendable () -> Date

    var identity: MacIdentity {
        MacIdentity(agreement: agreement.publicKey.rawRepresentation, signing: signing.publicKey.rawRepresentation)
    }

    private func client(_ pairing: String) -> RelayClient {
        RelayClient(base: base, pairing: pairing, role: .mac, key: signing, transport: relay, clock: now)
    }

    /// Registers an offer and returns it; its `text` is what the phone scans.
    func offer() async throws -> PairingOffer {
        let offer = PairingOffer.make(relay: base, mac: identity, now: now())
        try await RelayClient.createPairing(for: offer, adminToken: relay.adminToken, transport: relay)
        return offer
    }

    /// Opens the enrolled phone's hello, leaves the welcome, and returns the phone and the
    /// digits the Mac shows.
    func welcome(_ offer: PairingOffer) async throws -> (phone: PhoneIdentity, digits: String) {
        let relay = client(offer.pairing)
        guard let hello = try await relay.hello() else { throw CompanionError.malformed }
        let phone = try PairingHello.open(hello, offer: offer, mac: agreement)
        let value = PairingWelcome.makeValue()
        try await relay.putWelcome(try PairingWelcome.seal(value, pairing: offer.pairing, from: agreement, to: phone))
        return (phone, PairingCode.digits(pairing: offer.pairing, mac: identity, phone: phone, welcome: value))
    }

    func confirm(_ offer: PairingOffer) async throws {
        try await client(offer.pairing).confirm()
    }

    func cancel(_ offer: PairingOffer) async throws {
        try await client(offer.pairing).deletePairing()
    }

    func publish(_ snapshot: Snapshot, pairing: String, to phone: PhoneIdentity) async throws {
        let frame = try SnapshotFrame.seal(snapshot, pairing: pairing, from: agreement, to: phone)
        _ = try await client(pairing).putSnapshot(revision: snapshot.revision, frame: frame)
    }

    /// The decisions waiting at the relay, opened and verified as the Mac opens them.
    func decisions(pairing: String, from phone: PhoneIdentity) async throws -> [Decision] {
        try await client(pairing).decisions().decisions.map {
            try DecisionFrame.open($0.frame, id: $0.id, pairing: pairing, to: agreement, from: phone)
        }
    }
}

/// Decision keys in software, with a switch for the person declining Face ID.
final class TestPresenceKeys: PresenceKeys, @unchecked Sendable {
    private let lock = NSLock()
    private var approval: P256.Signing.PrivateKey?
    private var dismissal: P256.Signing.PrivateKey?
    private var declines = false
    private var prompts = 0

    var hasKeys: Bool { lock.withLock { approval != nil } }
    /// How many times the person was asked for their face.
    var presencePrompts: Int { lock.withLock { prompts } }

    func decline(_ value: Bool = true) { lock.withLock { declines = value } }

    func make() throws -> (approval: Data, dismissal: Data) {
        lock.withLock {
            let approval = P256.Signing.PrivateKey()
            let dismissal = P256.Signing.PrivateKey()
            self.approval = approval
            self.dismissal = dismissal
            return (approval.publicKey.x963Representation, dismissal.publicKey.x963Representation)
        }
    }

    func signApproval(_ message: Data) async throws -> Data {
        let key: P256.Signing.PrivateKey? = lock.withLock {
            prompts += 1
            return declines ? nil : approval
        }
        guard let key else { throw PhoneLinkError.presenceDeclined }
        return try key.signature(for: message).rawRepresentation
    }

    func signDismissal(_ message: Data) async throws -> Data {
        guard let key = lock.withLock({ dismissal }) else { throw PhoneLinkError.keys }
        return try key.signature(for: message).rawRepresentation
    }

    func discard() {
        lock.withLock {
            approval = nil
            dismissal = nil
        }
    }
}

/// The phone's storage in memory, with a switch for the phone being locked.
final class MemoryPhoneStorage: PhoneStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var keptPairing: PhonePairing?
    private var keptSnapshot: SealedSnapshot?
    private var keptOutbox: PhoneOutbox?
    private var locked = false

    /// While locked every read answers `unavailable`, as protected storage does on a locked
    /// phone.
    var isLocked: Bool {
        get { lock.withLock { locked } }
        set { lock.withLock { locked = newValue } }
    }

    var kept: PhonePairing? { lock.withLock { keptPairing } }
    var keptSealed: SealedSnapshot? { lock.withLock { keptSnapshot } }
    var keptSent: PhoneOutbox? { lock.withLock { keptOutbox } }

    private func read<Value>(_ value: Value?) -> Stored<Value> {
        if locked { return .unavailable }
        return value.map(Stored.found) ?? .absent
    }

    func pairing() -> Stored<PhonePairing> { lock.withLock { read(keptPairing) } }
    func save(_ pairing: PhonePairing) throws { lock.withLock { keptPairing = pairing } }
    func snapshot() -> Stored<SealedSnapshot> { lock.withLock { read(keptSnapshot) } }
    func save(_ snapshot: SealedSnapshot?) { lock.withLock { keptSnapshot = snapshot } }
    func outbox() -> Stored<PhoneOutbox> { lock.withLock { read(keptOutbox) } }
    func save(_ outbox: PhoneOutbox) { lock.withLock { keptOutbox = outbox } }

    func erase() {
        lock.withLock {
            keptPairing = nil
            keptSnapshot = nil
            keptOutbox = nil
        }
    }
}

/// A clock a test can move.
final class MovableClock: @unchecked Sendable {
    private let lock = NSLock()
    private var time = Date(timeIntervalSince1970: 1_763_900_000)

    var now: Date { lock.withLock { time } }
    func advance(_ seconds: TimeInterval) { lock.withLock { time += seconds } }
}
