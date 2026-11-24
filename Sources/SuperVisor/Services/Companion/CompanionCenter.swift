import Combine
import CompanionLink
import CryptoKit
import Foundation

/// Pairs this Mac with one iPhone and holds the pairing.
///
/// Pairing is the one moment the two devices learn each other's keys, so each step is
/// arranged for the Mac's owner to be the one who completes it:
/// 1. The Mac makes keys for this pairing, registers an offer with the relay, and shows it as
///    a code to scan. The offer holds a secret that is good once, for five minutes.
/// 2. A phone that scanned it enrolls and leaves a hello only this Mac can open, and only if
///    the phone knew the secret.
/// 3. The Mac answers with a welcome only that phone can open, and both show four digits
///    made from every key and the welcome's value.
/// 4. The owner compares the digits and confirms on the Mac. Until then the pairing is not
///    kept and the phone is shown nothing.
///
/// A singleton because Settings needs the live state and reaches no module instance.
@MainActor
final class CompanionCenter: ObservableObject {
    static let shared = CompanionCenter()

    enum Stage: Equatable {
        /// No relay is on file.
        case needsRelay
        case unpaired
        /// The code is on screen and no phone has answered. `code` is the text it carries.
        case offering(code: String, expires: Date)
        /// A phone answered; the owner has yet to confirm the digits.
        case confirming(digits: String, phoneName: String)
        case paired(phoneName: String, since: Date)
    }

    /// Why the last step did not go through, as a fixed sentence.
    enum Problem: Equatable {
        case relayAddress
        case relayUnreachable
        case relayRefused
        case keychain
        case helloUnreadable
        case timedOut
        case phoneNotTold

        var sentence: String {
            switch self {
            case .relayAddress:
                "That is not a relay address and token SuperVisor can use. The address starts with https://."
            case .relayUnreachable:
                "The relay could not be reached."
            case .relayRefused:
                "The relay refused. Check the token, and that this Mac's clock is right."
            case .keychain:
                "The pairing could not be saved to the Keychain."
            case .helloUnreadable:
                "A phone answered, but not one that scanned this code. Nothing was paired."
            case .timedOut:
                "The code ran out before a phone was confirmed. Nothing was paired."
            case .phoneNotTold:
                "The relay could not be reached, so the phone was not told. It will stop receiving anything from this Mac."
            }
        }
    }

    /// How often the Mac asks whether a phone has answered, while the code is on screen.
    static let helloPollInterval: Duration = .seconds(2)
    /// How long the owner has to confirm the digits, from when the code was made. The relay
    /// deletes an unconfirmed pairing after fifteen minutes.
    static let confirmationLifetime: TimeInterval = 10 * 60

    @Published private(set) var stage: Stage
    @Published private(set) var problem: Problem?
    /// The pairing in force, for whatever publishes to the phone.
    @Published private(set) var pairing: CompanionPairing?
    /// Whether the relay last refused a request signed for the pairing in force. It refuses
    /// the same way for a pairing it no longer holds (the phone unpaired, or the relay lost
    /// it) and for a Mac whose clock is wrong, so the keys are kept and the owner is told.
    @Published private(set) var relayRefusesPairing = false
    /// Whether the relay last answered that this Mac's clock is too far from its own.
    @Published private(set) var relayFindsClockOff = false

    /// Whether the relay is turning this Mac's requests away for a reason only the owner can
    /// mend, so asking again on a timer would change nothing.
    var relayTurnsMacAway: Bool { relayRefusesPairing || relayFindsClockOff }

    /// The keys and offer of a pairing that is not confirmed yet. Held in memory alone: a
    /// pairing reaches the Keychain only on the owner's confirmation.
    private struct Attempt {
        let offer: PairingOffer
        let agreement: Curve25519.KeyAgreement.PrivateKey
        let signing: Curve25519.Signing.PrivateKey
        var phone: PhoneIdentity?
    }

    private let vault: CompanionVault
    private let transport: any RelayTransport
    private let now: @Sendable () -> Date
    private let sleep: @Sendable (Duration) async throws -> Void
    private var attempt: Attempt?
    private var waiting: Task<Void, Never>?
    /// Counts the attempts begun and cancelled, so a step that was waiting on the relay can
    /// tell that the attempt it belonged to is over.
    private var generation = 0
    private var isBeginning = false
    /// True from the owner's confirmation until the relay has answered it. A confirmed
    /// pairing is not withdrawn by the window closing in that time.
    private var isCommitting = false

    init(
        vault: CompanionVault = CompanionVault(),
        transport: any RelayTransport = URLSessionRelayTransport(),
        now: @escaping @Sendable () -> Date = { Date() },
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.vault = vault
        self.transport = transport
        self.now = now
        self.sleep = sleep
        let stored = vault.pairing()
        pairing = stored
        if let stored {
            stage = .paired(phoneName: stored.phone.name, since: stored.paired)
        } else {
            stage = vault.relay() == nil ? .needsRelay : .unpaired
        }
    }

    /// The relay's address, for Settings to show. The token is never shown again.
    var relayAddress: URL? { vault.relay()?.address }

    /// A client for the pairing in force, signing as the Mac.
    func client() -> RelayClient? {
        guard let pairing, let key = try? pairing.signing() else { return nil }
        return client(base: pairing.relay, pairing: pairing.pairing, key: key)
    }

    private func client(base: URL, pairing: String, key: Curve25519.Signing.PrivateKey) -> RelayClient {
        RelayClient(base: base, pairing: pairing, role: .mac, key: key, transport: transport, clock: now)
    }

    // MARK: - Relay

    /// Keeps the relay's address and admin token. Returns whether they were usable and saved.
    @discardableResult
    func setRelay(address: String, adminToken: String) -> Bool {
        guard let relay = CompanionRelay(address: address, adminToken: adminToken) else {
            problem = .relayAddress
            return false
        }
        do {
            try vault.save(relay)
        } catch {
            problem = .keychain
            return false
        }
        problem = nil
        if stage == .needsRelay { stage = .unpaired }
        AppLog.notice(.provisor, "companion relay saved")
        return true
    }

    // MARK: - Pairing

    /// Makes an offer, registers it with the relay, and shows it. The Mac then asks the relay
    /// every two seconds whether a phone has answered, until the offer runs out.
    func beginPairing() async {
        guard stage == .unpaired, !isBeginning, let relay = vault.relay() else { return }
        isBeginning = true
        defer { isBeginning = false }
        generation += 1
        let begun = generation
        problem = nil
        let agreement = Curve25519.KeyAgreement.PrivateKey()
        let signing = Curve25519.Signing.PrivateKey()
        let offer = PairingOffer.make(
            relay: relay.address,
            mac: MacIdentity(
                agreement: agreement.publicKey.rawRepresentation,
                signing: signing.publicKey.rawRepresentation
            ),
            now: now()
        )
        do {
            try await RelayClient.createPairing(for: offer, adminToken: relay.adminToken, transport: transport)
        } catch {
            if generation == begun { fail(error) }
            return
        }
        // Cancelled while the relay was being asked: the pairing it made is withdrawn and no
        // code is shown.
        guard generation == begun, stage == .unpaired, let code = try? offer.text else {
            try? await client(base: offer.relay, pairing: offer.pairing, key: signing).deletePairing()
            return
        }
        attempt = Attempt(offer: offer, agreement: agreement, signing: signing)
        stage = .offering(code: code, expires: Date(timeIntervalSince1970: TimeInterval(offer.expires)))
        AppLog.notice(.provisor, "companion pairing offered")
        waiting = Task { [weak self] in await self?.awaitHello(for: offer.pairing) }
    }

    /// Whether `pairingID` is still the attempt under way and the task asking was not
    /// cancelled.
    private func isCurrent(_ pairingID: String) -> Bool {
        !Task.isCancelled && attempt?.offer.pairing == pairingID
    }

    private func awaitHello(for pairingID: String) async {
        while isCurrent(pairingID) {
            guard let attempt, case .offering = stage else { return }
            guard !attempt.offer.isExpired(now: now()) else {
                await abandon(.timedOut)
                return
            }
            let relay = client(base: attempt.offer.relay, pairing: pairingID, key: attempt.signing)
            // A relay that cannot be reached for one ask is asked again; only the offer
            // running out ends the wait.
            if let hello = try? await relay.hello() {
                await receive(hello, for: pairingID, relay: relay)
                return
            }
            try? await sleep(Self.helloPollInterval)
        }
    }

    /// Opens a phone's hello and answers it. A hello that does not open under this offer's
    /// secret came from something that never saw the code, and ends the attempt: the relay
    /// takes one enrollment per pairing, so the phone that did scan it can no longer enroll.
    private func receive(_ hello: Data, for pairingID: String, relay: RelayClient) async {
        guard isCurrent(pairingID), var attempt, case .offering = stage else { return }
        let phone: PhoneIdentity
        do {
            phone = try PairingHello.open(hello, offer: attempt.offer, mac: attempt.agreement)
        } catch {
            await abandon(.helloUnreadable)
            return
        }
        let value = PairingWelcome.makeValue()
        do {
            try await relay.putWelcome(
                try PairingWelcome.seal(value, pairing: pairingID, from: attempt.agreement, to: phone)
            )
        } catch {
            // An attempt the owner cancelled meanwhile has already been put away.
            if isCurrent(pairingID) { await abandon(Self.problem(for: error)) }
            return
        }
        guard isCurrent(pairingID), case .offering = stage else { return }
        attempt.phone = phone
        self.attempt = attempt
        stage = .confirming(
            digits: PairingCode.digits(pairing: pairingID, mac: attempt.offer.mac, phone: phone, welcome: value),
            phoneName: phone.name
        )
        AppLog.notice(.provisor, "companion pairing answered")
        let deadline = TimeInterval(attempt.offer.expires) - PairingOffer.lifetime + Self.confirmationLifetime
        waiting = Task { [weak self] in
            // The clock decides, and the sleep only passes the time: a sleep that returns
            // early leaves the digits up.
            while let self, isCurrent(pairingID), case .confirming = stage, !isCommitting {
                let remaining = deadline - now().timeIntervalSince1970
                guard remaining > 0 else {
                    await abandon(.timedOut)
                    return
                }
                try? await sleep(.seconds(remaining))
            }
        }
    }

    /// The owner confirmed the digits. The pairing is saved first and the relay told second,
    /// so the relay never treats as active a pairing this Mac does not hold. From here until
    /// the relay answers, the attempt can no longer be cancelled: what the owner confirmed is
    /// kept or, if the relay does not take it, discarded whole.
    func confirmPairing() async {
        guard case .confirming = stage, !isCommitting, let attempt, let phone = attempt.phone else { return }
        isCommitting = true
        defer { isCommitting = false }
        waiting?.cancel()
        waiting = nil
        let record = CompanionPairing(
            relay: attempt.offer.relay,
            pairing: attempt.offer.pairing,
            agreementKey: attempt.agreement.rawRepresentation,
            signingKey: attempt.signing.rawRepresentation,
            phone: phone,
            paired: now()
        )
        do {
            try vault.save(record)
        } catch {
            await abandon(.keychain)
            return
        }
        do {
            try await client(base: record.relay, pairing: record.pairing, key: attempt.signing).confirm()
        } catch {
            try? vault.deletePairing()
            await abandon(Self.problem(for: error))
            return
        }
        self.attempt = nil
        problem = nil
        relayRefusesPairing = false
        relayFindsClockOff = false
        pairing = record
        stage = .paired(phoneName: phone.name, since: record.paired)
        AppLog.notice(.provisor, "companion paired")
    }

    /// Withdraws the offer, or turns away the phone that answered. It does nothing once the
    /// owner has confirmed.
    func cancelPairing() async {
        guard !isCommitting else { return }
        // An offer still being registered is withdrawn when the relay answers.
        generation += 1
        switch stage {
        case .offering, .confirming:
            await abandon(nil)
        case .needsRelay, .unpaired, .paired:
            break
        }
    }

    /// Ends an unconfirmed attempt and deletes it at the relay, which also ends it for the
    /// phone.
    private func abandon(_ problem: Problem?) async {
        waiting?.cancel()
        waiting = nil
        let abandoned = attempt
        attempt = nil
        stage = .unpaired
        self.problem = problem
        if let problem {
            AppLog.notice(.provisor, "companion pairing ended: \(String(describing: problem))")
        }
        if let abandoned {
            let relay = client(base: abandoned.offer.relay, pairing: abandoned.offer.pairing, key: abandoned.signing)
            try? await relay.deletePairing()
        }
    }

    /// Ends the pairing in force: the relay deletes what it holds, and this Mac discards the
    /// keys. The keys go whether or not the relay could be told.
    func unpair() async {
        guard case .paired = stage, let relay = client() else { return }
        var told = true
        do {
            try await relay.deletePairing()
        } catch RelayError.refused {
            // A relay that no longer holds the pairing has nothing left to delete.
        } catch {
            told = false
        }
        do {
            try vault.deletePairing()
        } catch {
            problem = .keychain
            return
        }
        pairing = nil
        relayRefusesPairing = false
        relayFindsClockOff = false
        stage = .unpaired
        problem = told ? nil : .phoneNotTold
        AppLog.notice(.provisor, told ? "companion unpaired" : "companion unpaired, relay not told")
    }

    /// Records how the relay answered a request signed for `pairing`, so Settings can say
    /// when it refuses this Mac. Ignored for a pairing that is no longer the one in force.
    func noteRelayAnswer(_ error: Error?, for pairing: CompanionPairing) {
        guard self.pairing == pairing else { return }
        let relayError = error as? RelayError
        // An answer of any other kind (no answer, a malformed one) says nothing either way.
        guard error == nil || relayError?.isUnrecognised == true || relayError?.isClockSkew == true else { return }
        let refuses = relayError?.isUnrecognised == true
        let clockOff = relayError?.isClockSkew == true
        if refuses, !relayRefusesPairing {
            AppLog.error(.provisor, "companion relay refuses the pairing")
        }
        if clockOff, !relayFindsClockOff {
            AppLog.error(.provisor, "companion relay finds this Mac's clock off")
        }
        if refuses != relayRefusesPairing { relayRefusesPairing = refuses }
        if clockOff != relayFindsClockOff { relayFindsClockOff = clockOff }
    }

    private func fail(_ error: Error) {
        problem = Self.problem(for: error)
        AppLog.error(.provisor, "companion relay request failed: \(Self.logName(error))")
    }

    static func problem(for error: Error) -> Problem {
        switch error as? RelayError {
        case .refused: .relayRefused
        case .unreachable, .malformed, nil: .relayUnreachable
        }
    }

    /// Names a relay failure without anything the relay said beyond its fixed word.
    static func logName(_ error: Error) -> String {
        switch error as? RelayError {
        case let .refused(status, code): "refused \(status) \(code ?? "-")"
        case .unreachable: "unreachable"
        case .malformed: "malformed"
        case nil: "failed"
        }
    }
}
