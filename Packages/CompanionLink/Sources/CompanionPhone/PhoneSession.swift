import CompanionLink
import Foundation
import Observation

/// What a read of the phone's storage found.
public enum Stored<Value: Sendable>: Sendable {
    case found(Value)
    case absent
    /// The storage cannot be read now. The phone is locked: iOS can start the app in the
    /// background then, and what is kept for use only while unlocked reads as if missing.
    case unavailable
}

/// Where the phone keeps what must outlive the app: the pairing, the last snapshot it took
/// (still sealed), and the decisions it has sent. All of it is readable only while the phone
/// is unlocked.
public protocol PhoneStorage: Sendable {
    func pairing() -> Stored<PhonePairing>
    func save(_ pairing: PhonePairing) throws
    func snapshot() -> Stored<SealedSnapshot>
    func save(_ snapshot: SealedSnapshot?)
    func outbox() -> Stored<PhoneOutbox>
    func save(_ outbox: PhoneOutbox)
    /// Removes everything, as unpairing does.
    func erase()
}

/// The phone app's state and everything it does over the link: pairing, keeping its view
/// current, and sending decisions. The screens read it and call it; they hold no state of
/// the link themselves.
@MainActor
@Observable
public final class PhoneSession {
    public enum Stage: Equatable, Sendable {
        /// Storage could not be read yet, so whether the phone is paired is not known. Nothing
        /// is offered and nothing is written until `load` succeeds.
        case locked
        case unpaired
        /// A code was scanned and the phone is enrolling with the relay.
        case enrolling
        /// Enrolled; waiting for the Mac's welcome before any digits can be shown.
        case awaitingMac
        /// The digits are on screen and the Mac's owner has yet to confirm them there.
        case confirming(digits: String)
        case paired
    }

    public private(set) var stage: Stage = .locked
    /// Why pairing, or the last refresh, did not go through. What became of a decision is
    /// returned to the screen that sent it and is never put here.
    public private(set) var problem: PhoneLinkError?
    public private(set) var inbox = PhoneInbox()
    public private(set) var outbox = PhoneOutbox()
    public private(set) var pairing: PhonePairing?

    private let storage: any PhoneStorage
    private let keys: any PresenceKeys
    private let transport: any RelayTransport
    private let now: @Sendable () -> Date
    private let sleep: @Sendable (Duration) async throws -> Void
    private var attempt: PhonePairingAttempt?
    private var pairingTask: Task<Void, Never>?
    /// Counts pairing attempts begun and cancelled, so a step that was waiting on the relay
    /// can tell that its attempt is over.
    private var generation = 0

    public init(
        storage: any PhoneStorage,
        keys: any PresenceKeys,
        transport: any RelayTransport = URLSessionRelayTransport(),
        now: @escaping @Sendable () -> Date = { Date() },
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.storage = storage
        self.keys = keys
        self.transport = transport
        self.now = now
        self.sleep = sleep
        load()
    }

    /// Reads what the phone kept. While any of it cannot be read the stage stays `locked`:
    /// taking a locked phone for an unpaired one would offer pairing over a pairing that is
    /// there, and saving then would overwrite what was kept. The app calls this again when
    /// the phone is unlocked.
    public func load() {
        guard stage == .locked else { return }
        switch (storage.pairing(), storage.snapshot(), storage.outbox()) {
        case (.unavailable, _, _), (_, .unavailable, _), (_, _, .unavailable):
            return
        case let (.found(kept), snapshot, sent) where kept.isValid:
            pairing = kept
            if case let .found(sealed) = snapshot {
                inbox = PhoneInbox(restoring: sealed, pairing: kept)
            }
            if case let .found(sent) = sent {
                outbox = sent
            }
            stage = .paired
        default:
            stage = .unpaired
        }
    }

    // MARK: - Pairing

    /// Takes a scanned code through to a kept pairing: enroll, show the digits once the Mac's
    /// welcome opens, and keep the pairing when the Mac's owner confirms. Nothing is kept
    /// before that.
    public func pair(scanned: String, deviceName: String) {
        guard stage == .unpaired else { return }
        problem = nil
        stage = .enrolling
        generation += 1
        let begun = generation
        let flow = PhonePairingFlow(transport: transport, now: now, sleep: sleep)
        pairingTask = Task { [weak self] in
            guard let self else { return }
            do {
                let attempt = try await flow.enroll(scanned: scanned, deviceName: deviceName, keys: keys)
                // Cancelled while enrolling: the enrollment the relay took is withdrawn here,
                // since the cancel could not know of it.
                guard generation == begun else {
                    await flow.withdraw(attempt)
                    return
                }
                self.attempt = attempt
                stage = .awaitingMac
                let digits = try await flow.digits(for: attempt)
                guard generation == begun else { return }
                stage = .confirming(digits: digits)
                let (kept, first) = try await flow.confirmed(attempt)
                guard generation == begun else { return }
                do {
                    try storage.save(kept)
                } catch {
                    throw PhoneLinkError.keys
                }
                self.attempt = nil
                pairingTask = nil
                pairing = kept
                inbox = first
                storage.save(first.sealed)
                outbox = PhoneOutbox()
                storage.save(outbox)
                stage = .paired
            } catch {
                // An attempt that was cancelled has been put away by whoever cancelled it,
                // whatever its last request failed with.
                guard generation == begun else { return }
                await giveUp(PhoneLinkError.from(error))
            }
        }
    }

    /// Abandons a pairing that is not kept yet, and tells the relay so the Mac sees it end.
    public func cancelPairing() async {
        switch stage {
        case .enrolling, .awaitingMac, .confirming:
            pairingTask?.cancel()
            await giveUp(nil)
        case .locked, .unpaired, .paired:
            break
        }
    }

    private func giveUp(_ problem: PhoneLinkError?) async {
        generation += 1
        let abandoned = attempt
        attempt = nil
        pairingTask = nil
        keys.discard()
        stage = .unpaired
        self.problem = problem
        if let abandoned {
            await PhonePairingFlow(transport: transport, now: now, sleep: sleep).withdraw(abandoned)
        }
    }

    /// Ends the pairing. The phone erases its keys and everything it kept first, so it is
    /// unpaired at once and whether or not the relay can be reached; then the relay is asked
    /// to delete what it holds.
    public func unpair() async {
        guard stage == .paired, let pairing else { return }
        let relay = try? pairing.client(transport: transport, clock: now)
        keys.discard()
        storage.erase()
        self.pairing = nil
        inbox = PhoneInbox()
        outbox = PhoneOutbox()
        problem = nil
        stage = .unpaired
        try? await relay?.deletePairing()
    }

    // MARK: - Keeping current

    /// Fetches the newest snapshot. A view that could not be refreshed stays as it was, with
    /// its age showing how old it is.
    public func refresh() async {
        guard stage == .paired, let pairing else { return }
        var updated = inbox
        do {
            let relay = try pairing.client(transport: transport, clock: now)
            let changed = try await updated.refresh(using: relay, pairing: pairing)
            guard self.pairing == pairing else { return }
            inbox = updated
            if changed { storage.save(updated.sealed) }
            outbox.prune(at: now())
            problem = nil
        } catch {
            // A refresh cut short, as when the app leaves the screen, says nothing of the
            // relay.
            guard !Task.isCancelled, self.pairing == pairing else { return }
            problem = PhoneLinkError.from(error)
        }
    }

    /// Tells the relay where pushes for this phone go.
    public func registerPush(startToken: String?, deviceToken: String?, activitiesEnabled: Bool) async {
        guard stage == .paired, let pairing else { return }
        try? await pairing.client(transport: transport, clock: now).putPush(
            startToken: startToken,
            deviceToken: deviceToken,
            activitiesEnabled: activitiesEnabled
        )
    }

    // MARK: - Deciding

    /// Sends `choice` for the proposal a review screen is pinned to. Returns nil when it was
    /// sent, or why it was not. What the Mac makes of it arrives later, as a receipt in a
    /// snapshot.
    public func send(_ choice: Decision.Choice, from pin: ReviewPin) async -> PhoneLinkError? {
        guard stage == .paired, let pairing else { return .keys }
        guard pin.canSend(choice, in: inbox, at: now()), !isWaiting(on: pin.proposal.id) else {
            return .notOffered
        }
        do {
            let decision = try await PhoneDecisions.send(
                choice,
                from: pin,
                pairing: pairing,
                keys: keys,
                relay: try pairing.client(transport: transport, clock: now),
                now: now()
            )
            guard self.pairing == pairing else { return nil }
            outbox.record(decision)
            storage.save(outbox)
            return nil
        } catch {
            return PhoneLinkError.from(error)
        }
    }

    /// What became of the last decision sent for a proposal.
    public func status(of proposal: String) -> PhoneOutbox.Status? {
        outbox.status(of: proposal, receipts: inbox.snapshot?.receipts ?? [], at: now())
    }

    /// Whether a decision sent for `proposal` still waits on the Mac. Another is not offered
    /// meanwhile: the Mac would refuse it, and the person would have decided twice.
    public func isWaiting(on proposal: String) -> Bool {
        outbox.isWaiting(on: proposal, receipts: inbox.snapshot?.receipts ?? [], at: now())
    }
}
