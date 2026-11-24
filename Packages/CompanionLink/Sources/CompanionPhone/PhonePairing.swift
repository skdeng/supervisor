import CompanionLink
import CryptoKit
import Foundation

/// One pairing with a Mac, as the phone keeps it: where the relay is, the Mac's public keys,
/// and the phone's own private keys for this pairing. The two keys that sign decisions are
/// apart from these, in the Secure Enclave (`PresenceKeys`).
///
/// Every textual rendering is a fixed placeholder.
public struct PhonePairing: Codable, Equatable, Sendable {
    public let relay: URL
    public let pairing: String
    public let mac: MacIdentity
    /// X25519, raw. Opens what the Mac seals to the phone and authenticates what the phone
    /// seals to the Mac.
    let agreementKey: Data
    /// Ed25519, raw. Signs the phone's requests to the relay.
    let signingKey: Data
    public let paired: Date

    public init(relay: URL, pairing: String, mac: MacIdentity, agreementKey: Data, signingKey: Data, paired: Date) {
        self.relay = relay
        self.pairing = pairing
        self.mac = mac
        self.agreementKey = agreementKey
        self.signingKey = signingKey
        self.paired = paired
    }

    public func agreement() throws -> Curve25519.KeyAgreement.PrivateKey {
        try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: agreementKey)
    }

    public func signing() throws -> Curve25519.Signing.PrivateKey {
        try Curve25519.Signing.PrivateKey(rawRepresentation: signingKey)
    }

    /// Whether a stored record is one this app could have written.
    public var isValid: Bool {
        relay.scheme == "https" && !(relay.host ?? "").isEmpty && relay.user == nil && relay.password == nil
            && PairingOffer.isValidPairingID(pairing)
            && (try? mac.validated()) != nil
            && (try? agreement()) != nil
            && (try? signing()) != nil
    }

    public func client(transport: any RelayTransport, clock: @escaping @Sendable () -> Date) throws -> RelayClient {
        RelayClient(base: relay, pairing: pairing, role: .phone, key: try signing(), transport: transport, clock: clock)
    }
}

extension PhonePairing: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String { "PhonePairing(redacted)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: []) }
}

/// The two keys that sign decisions, held where they cannot be copied.
///
/// On the phone both live in the Secure Enclave. The approval key is usable only with the
/// person's face, once per signature, so a decision that starts a run cannot be signed by
/// anything but a person holding the phone. The dismissal key carries no such condition.
public protocol PresenceKeys: Sendable {
    /// Makes both keys for a new pairing, replacing any made before, and returns their public
    /// halves in X9.63 form.
    func make() throws -> (approval: Data, dismissal: Data)
    /// Signs with the approval key, asking for the person's face. Throws
    /// `PhoneLinkError.presenceDeclined` when they decline or are not recognised.
    func signApproval(_ message: Data) async throws -> Data
    func signDismissal(_ message: Data) async throws -> Data
    func discard()
}

public enum PhoneLinkError: Error, Equatable, Sendable {
    /// What was scanned is not a pairing code.
    case notACode
    /// The code ran out before it was used.
    case codeExpired
    /// Another phone used the code first, or this one already did.
    case codeUsed
    /// The Mac's owner cancelled, or did not confirm in time.
    case turnedAway
    /// The Mac's welcome could not be opened: it was not written for this phone.
    case notForThisPhone
    case timedOut
    case relayUnreachable
    case relayRefused
    /// The relay says this phone's clock is too far from its own.
    case clockSkew
    /// The person declined Face ID, or it did not recognise them.
    case presenceDeclined
    /// Face ID cannot be used now: it is switched off, or locked after failed tries.
    case presenceUnavailable
    /// The screen that sent it does not offer this choice for the proposal as it stands.
    case notOffered
    /// Something the Mac sent did not open under this pairing's keys.
    case unreadable
    /// This phone's keys for the pairing cannot be used, and it has to be paired again.
    case keys

    static func from(_ error: Error) -> PhoneLinkError {
        if let own = error as? PhoneLinkError { return own }
        if error is CompanionError { return .unreadable }
        guard let relay = error as? RelayError else { return .relayUnreachable }
        if relay.isClockSkew { return .clockSkew }
        switch relay {
        case .refused: return .relayRefused
        case .unreachable, .malformed: return .relayUnreachable
        }
    }
}

/// A pairing under way: the phone has enrolled and waits on the Mac.
public struct PhonePairingAttempt: Sendable {
    public let offer: PairingOffer
    public let identity: PhoneIdentity
    let agreement: Curve25519.KeyAgreement.PrivateKey
    let signing: Curve25519.Signing.PrivateKey

    func client(transport: any RelayTransport, clock: @escaping @Sendable () -> Date) -> RelayClient {
        RelayClient(base: offer.relay, pairing: offer.pairing, role: .phone, key: signing, transport: transport, clock: clock)
    }
}

extension PhonePairingAttempt: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String { "PhonePairingAttempt(redacted)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: []) }
}

/// The phone's half of pairing, one step at a time (`CompanionCenter` on the Mac is the
/// other half).
///
/// The phone shows digits only once it has opened the Mac's welcome, which the Mac seals to
/// the phone whose hello it took. A phone that was beaten to the code therefore never shows
/// digits, and its owner has nothing to compare and confirm by mistake.
public struct PhonePairingFlow: Sendable {
    /// How often the phone asks the relay for the Mac's next step.
    public static let pollInterval: Duration = .milliseconds(1500)
    /// How long the phone waits for the Mac's owner to confirm, from when its digits go up.
    /// The Mac gives up ten minutes after making the code, and the relay deletes an
    /// unconfirmed pairing after fifteen.
    public static let confirmationWait: TimeInterval = 12 * 60

    let transport: any RelayTransport
    let now: @Sendable () -> Date
    let sleep: @Sendable (Duration) async throws -> Void

    public init(
        transport: any RelayTransport,
        now: @escaping @Sendable () -> Date = { Date() },
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.transport = transport
        self.now = now
        self.sleep = sleep
    }

    /// Reads a scanned code, makes this pairing's keys, and enrolls with the relay.
    public func enroll(scanned: String, deviceName: String, keys: any PresenceKeys) async throws -> PhonePairingAttempt {
        guard let offer = PairingOffer(text: scanned) else { throw PhoneLinkError.notACode }
        guard !offer.isExpired(now: now()) else { throw PhoneLinkError.codeExpired }
        let presence: (approval: Data, dismissal: Data)
        do {
            presence = try keys.make()
        } catch {
            throw PhoneLinkError.keys
        }
        let agreement = Curve25519.KeyAgreement.PrivateKey()
        let signing = Curve25519.Signing.PrivateKey()
        let identity = PhoneIdentity(
            agreement: agreement.publicKey.rawRepresentation,
            signing: signing.publicKey.rawRepresentation,
            approval: presence.approval,
            dismissal: presence.dismissal,
            name: deviceName
        )
        do {
            try await RelayClient.enroll(
                offer: offer,
                phoneSigning: identity.signing,
                hello: try PairingHello.seal(identity, offer: offer),
                transport: transport
            )
        } catch RelayError.refused(status: 409, _) {
            throw PhoneLinkError.codeUsed
        } catch RelayError.refused(status: 410, _) {
            throw PhoneLinkError.codeExpired
        } catch {
            throw PhoneLinkError.from(error)
        }
        return PhonePairingAttempt(offer: offer, identity: identity, agreement: agreement, signing: signing)
    }

    /// Waits for the Mac's welcome and returns the digits to show.
    public func digits(for attempt: PhonePairingAttempt) async throws -> String {
        let relay = attempt.client(transport: transport, clock: now)
        let frame = try await poll(until: Date(timeIntervalSince1970: TimeInterval(attempt.offer.expires))) {
            try await relay.welcome()
        }
        let value: Data
        do {
            value = try PairingWelcome.open(frame, pairing: attempt.offer.pairing, to: attempt.agreement, from: attempt.offer.mac)
        } catch {
            throw PhoneLinkError.notForThisPhone
        }
        return PairingCode.digits(
            pairing: attempt.offer.pairing,
            mac: attempt.offer.mac,
            phone: attempt.identity,
            welcome: value
        )
    }

    /// Waits for the Mac's owner to confirm, which shows as the first snapshot the Mac
    /// publishes, and returns the pairing to keep with that snapshot.
    public func confirmed(_ attempt: PhonePairingAttempt) async throws -> (pairing: PhonePairing, first: PhoneInbox) {
        let relay = attempt.client(transport: transport, clock: now)
        let pairing = PhonePairing(
            relay: attempt.offer.relay,
            pairing: attempt.offer.pairing,
            mac: attempt.offer.mac,
            agreementKey: attempt.agreement.rawRepresentation,
            signingKey: attempt.signing.rawRepresentation,
            paired: now()
        )
        let stored = try await poll(until: now().addingTimeInterval(Self.confirmationWait)) {
            do {
                return try await relay.snapshot()
            } catch RelayError.refused(status: 403, _) {
                // The owner has not confirmed yet.
                return nil
            }
        }
        var inbox = PhoneInbox()
        do {
            _ = try inbox.take(stored, pairing: pairing)
        } catch {
            throw PhoneLinkError.notForThisPhone
        }
        return (pairing, inbox)
    }

    /// Deletes an attempt at the relay, which ends it for the Mac too.
    public func withdraw(_ attempt: PhonePairingAttempt) async {
        try? await attempt.client(transport: transport, clock: now).deletePairing()
    }

    /// Asks every `pollInterval` until `ask` returns something or `deadline` passes. A relay
    /// that no longer recognises the pairing means the Mac withdrew it.
    private func poll<Value: Sendable>(
        until deadline: Date,
        _ ask: @Sendable () async throws -> Value?
    ) async throws -> Value {
        while true {
            try Task.checkCancellation()
            do {
                if let value = try await ask() { return value }
            } catch let error as RelayError where error.isClockSkew {
                throw PhoneLinkError.clockSkew
            } catch let error as RelayError where error.isUnrecognised {
                throw PhoneLinkError.turnedAway
            } catch RelayError.unreachable {
                // Asked again; only the deadline ends the wait.
            } catch {
                throw PhoneLinkError.from(error)
            }
            guard now() < deadline else { throw PhoneLinkError.timedOut }
            try await sleep(Self.pollInterval)
        }
    }
}
