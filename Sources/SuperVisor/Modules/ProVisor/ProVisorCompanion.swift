import AppKit
import Combine
import CompanionLink
import CryptoKit
import Foundation

/// What the companion reads of ProVisor, besides deciding proposals.
@MainActor
protocol CompanionSource: ProposalDeciding {
    var isActive: Bool { get }
    var actingID: String? { get }
    var queuedIDs: [String] { get }
    var signInPrompts: [SignInDemand.Item] { get }
}

extension ProVisorCenter: CompanionSource {}

/// Keeps the paired phone's view of ProVisor current, and brings in what is decided there.
///
/// Outward it publishes a sealed snapshot whenever what the phone would show changes
/// (`CompanionSnapshotBuilder`), and starts, updates, and ends the phone's Live Activity as
/// the person leaves and returns to the Mac (`CompanionIsland`, `DeskPresenceMonitor`). Inward
/// it asks the relay for decisions while the snapshot holds something to decide
/// (`CompanionPollSchedule`) and hands each to `PhoneDecisionIntake`. It adds nothing to what
/// ProVisor does: the notch, the sheet, and the review window behave as they do with no
/// phone paired.
@MainActor
final class ProVisorCompanion {
    static let shared = ProVisorCompanion(
        source: ProVisorCenter.shared,
        link: CompanionCenter.shared,
        changes: ProVisorCenter.shared.objectWillChange.map { _ in }.eraseToAnyPublisher(),
        presence: DeskPresenceMonitor(),
        ledgerURL: ProVisorHome.rootURL.appendingPathComponent("phone-decisions.json")
    )

    static let revisionKey = "companion.snapshotRevision"
    /// The ids of the proposals the phone has been told of, kept so a relaunch does not tell
    /// it of them again.
    static let toldKey = "companion.toldProposals"
    /// How long a change waits for others before one snapshot is published for them all. A
    /// decision changes a proposal's file, its row state, and the ledger within a moment.
    static let publishDelay: Duration = .milliseconds(400)
    /// The most decisions taken from one answer, which is the most the relay returns. An
    /// answer holding more is a relay misbehaving, and the rest wait for the next ask.
    static let decisionsPerPoll = 20

    private let source: any CompanionSource
    private let link: CompanionCenter
    private let changes: AnyPublisher<Void, Never>
    private let presence: DeskPresenceMonitor
    private let intake: PhoneDecisionIntake
    private let defaults: UserDefaults
    private let now: @Sendable () -> Date
    private let sleep: @Sendable (Duration) async throws -> Void

    private var subscriptions: Set<AnyCancellable> = []
    private var workspaceObservers: [NSObjectProtocol] = []
    private var publishTask: Task<Void, Never>?
    /// The publish under way or last finished. Each waits for the one before, so two never
    /// race to say which snapshot the relay holds.
    private var publishing: Task<Bool, Never>?
    private var pollTask: Task<Void, Never>?
    /// Tells one poll task from the next, so a task that has ended cannot clear its successor.
    private var pollGeneration = 0
    private var islandLook: Task<Void, Never>?
    private var isRunning = false
    /// The fingerprint of the snapshot the relay holds for the pairing in force, and whether
    /// it is one the phone can decide on.
    private var published: (pairing: String, fingerprint: LabelledDigest, awaitsDecisions: Bool)?
    private var phoneSeen: Date?
    /// When the present stretch of quick asks began.
    private var attentiveSince: Date?
    /// Requests in a row the relay did not answer, which sets how long the next one waits.
    private var failures = 0
    /// Whether the last publish left something unsent that only another try can send.
    private(set) var owesRelay = false
    private(set) var island: CompanionIsland

    /// Whether the one waking task is running. It runs only while the relay holds something
    /// the phone can decide on, or is owed a retry.
    var isPolling: Bool { pollTask != nil }

    init(
        source: any CompanionSource,
        link: CompanionCenter,
        changes: AnyPublisher<Void, Never>,
        presence: DeskPresenceMonitor,
        ledgerURL: URL,
        defaults: UserDefaults = .standard,
        now: @escaping @Sendable () -> Date = { Date() },
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.source = source
        self.link = link
        self.changes = changes
        self.presence = presence
        self.defaults = defaults
        island = CompanionIsland(told: defaults.stringArray(forKey: Self.toldKey) ?? [])
        self.now = now
        self.sleep = sleep
        intake = PhoneDecisionIntake(decider: source, ledgerURL: ledgerURL)
    }

    // MARK: - Lifecycle

    /// Begins following ProVisor and the pairing. Called when the ProVisor module activates.
    func start() {
        guard !isRunning else { return }
        isRunning = true
        // `objectWillChange` fires before the value is stored, and for changes the phone is
        // never shown. The snapshot is built a moment later from what the source then holds,
        // and is sent only if its fingerprint differs from the one the relay has.
        changes
            .sink { [weak self] in self?.publishSoon() }
            .store(in: &subscriptions)
        link.$pairing
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] _ in self?.pairingChanged() }
            .store(in: &subscriptions)
        presence.$isAway
            .dropFirst()
            .sink { [weak self] _ in self?.publishSoon() }
            .store(in: &subscriptions)
        presence.start()

        let center = NSWorkspace.shared.notificationCenter
        workspaceObservers = [
            center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.suspendTimers() }
            },
            center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.publishSoon() }
            },
        ]
        publishSoon()
    }

    /// Stops following. ProVisor has been switched off by then, so the last thing published
    /// says so: the phone stops offering decisions and an activity that is showing ends.
    func stop() {
        guard isRunning else { return }
        isRunning = false
        subscriptions.removeAll()
        for observer in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        workspaceObservers = []
        publishTask?.cancel()
        publishTask = nil
        suspendTimers()
        presence.stop()
        Task { await publish() }
    }

    /// The phone on the other end is another phone, or none: nothing has been published to
    /// it and it has been told of nothing.
    private func pairingChanged() {
        published = nil
        phoneSeen = nil
        attentiveSince = nil
        failures = 0
        owesRelay = false
        island = CompanionIsland()
        defaults.removeObject(forKey: Self.toldKey)
        suspendTimers()
        publishSoon()
    }

    private func suspendTimers() {
        pollTask?.cancel()
        pollTask = nil
        islandLook?.cancel()
        islandLook = nil
    }

    // MARK: - Publishing

    private func publishSoon() {
        publishTask?.cancel()
        publishTask = Task { [weak self] in
            guard let self else { return }
            try? await sleep(Self.publishDelay)
            guard !Task.isCancelled else { return }
            await publish()
        }
    }

    /// Publishes a snapshot when the phone would be shown something other than what the relay
    /// already holds, then brings the phone's Live Activity in line with whether the person is
    /// away. Returns whether the relay now holds the current view.
    @discardableResult
    func publish() async -> Bool {
        let earlier = publishing
        let task = Task { [weak self] in
            _ = await earlier?.value
            return await self?.publishNow() ?? false
        }
        publishing = task
        return await task.value
    }

    private func publishNow() async -> Bool {
        guard let pairing = link.pairing, let relay = link.client(),
              let agreement = try? pairing.agreement()
        else {
            presence.watching = false
            return false
        }
        let viewIsCurrent = await publishSnapshot(to: relay, pairing: pairing, agreement: agreement)
        // A pairing that ended while the relay was being asked takes nothing from the answer.
        guard link.pairing == pairing else { return false }
        let islandIsCurrent = await updateIsland(through: relay, pairing: pairing)
        guard link.pairing == pairing else { return false }
        owesRelay = !(viewIsCurrent && islandIsCurrent)
        reconcilePolling()
        return viewIsCurrent
    }

    private func publishSnapshot(
        to relay: RelayClient,
        pairing: CompanionPairing,
        agreement: Curve25519.KeyAgreement.PrivateKey
    ) async -> Bool {
        let stored = Int64(defaults.integer(forKey: Self.revisionKey))
        let revision = SnapshotRevision.next(after: stored, now: now())
        let built = CompanionSnapshotBuilder.build(
            revision: revision,
            now: now(),
            isActive: source.isActive,
            proposals: source.proposals,
            actingID: source.actingID,
            queuedIDs: source.queuedIDs,
            signIns: source.signInPrompts,
            receipts: intake.ledger.receipts
        )
        let fingerprint = CompanionSnapshotBuilder.fingerprint(of: built.snapshot)
        if let published, published.pairing == pairing.pairing, published.fingerprint == fingerprint {
            return true
        }

        // The revision is spent once it is on disk, sent or not, so no later snapshot can
        // carry a number the phone has already passed.
        defaults.set(Int(revision), forKey: Self.revisionKey)
        let ack: RelayClient.SnapshotAck
        do {
            let frame = try SnapshotFrame.seal(
                built.snapshot,
                pairing: pairing.pairing,
                from: agreement,
                to: pairing.phone
            )
            ack = try await relay.putSnapshot(revision: revision, frame: frame)
        } catch {
            note(error, pairing: pairing, what: "snapshot not published")
            return false
        }
        note(nil, pairing: pairing, what: "")
        guard link.pairing == pairing else { return false }
        phoneSeen = ack.phoneSeen ?? phoneSeen
        guard ack.stored else {
            // The relay holds a revision at or past this one, which a Mac whose count was
            // lost can cause. The count moves past the relay's and the snapshot goes again.
            defaults.set(Int(max(revision, ack.revision ?? revision)), forKey: Self.revisionKey)
            AppLog.notice(.provisor, "companion snapshot behind the relay's")
            return false
        }
        published = (pairing.pairing, fingerprint, CompanionSnapshotBuilder.awaitsDecisions(built.snapshot))
        if built.dropped > 0 {
            AppLog.notice(.provisor, "companion snapshot published \(built.snapshot.items.count) left out \(built.dropped)")
        }
        return true
    }

    /// Sends the island whatever `CompanionIsland` works out for the present moment, and keeps
    /// the new state only once the relay has taken the command. Returns whether nothing is
    /// left unsent.
    private func updateIsland(through relay: RelayClient, pairing: CompanionPairing) async -> Bool {
        // With ProVisor off the person counts as present and nothing as waiting, which ends
        // an activity that is showing and starts none.
        let isActive = source.isActive
        let waiting = isActive
            ? ProposalQueue.visible(source.proposals, now: now()).filter(\.isOpen).map(\.id)
            : []
        let input = CompanionIsland.Input(
            isAway: isActive && presence.isAway,
            waiting: waiting,
            signIns: isActive ? source.signInPrompts.count : 0,
            now: now()
        )
        let (next, command) = island.step(input)
        var sent = true
        if let command {
            do {
                let delivered = try await relay.island(
                    command.kind,
                    ideas: command.counts.ideas,
                    signIns: command.counts.signIns
                )
                note(nil, pairing: pairing, what: "")
                guard link.pairing == pairing else { return false }
                island = command.kind == .start && delivered == .none
                    ? island.afterUndeliveredStart(at: now())
                    : next
                AppLog.notice(.provisor, "companion island \(command.kind.rawValue): \(delivered.rawValue)")
            } catch {
                note(error, pairing: pairing, what: "island not sent")
                sent = false
            }
        } else {
            island = next
        }
        guard link.pairing == pairing else { return false }

        defaults.set(island.told, forKey: Self.toldKey)
        // Input is sampled only while leaving or returning would change something: an
        // activity is showing, or an idea waits that the phone has not been told of.
        presence.watching = isRunning && isActive && (island.isLive || island.hasUntold(waiting))
        armIslandLook(for: input)
        return sent
    }

    /// Arms the one wake the island needs with nothing else changing: when iOS ends the
    /// activity that is showing, or when a start held back by the spacing becomes possible.
    private func armIslandLook(for input: CompanionIsland.Input) {
        islandLook?.cancel()
        islandLook = nil
        guard isRunning, let look = island.nextLook(for: input) else { return }
        islandLook = Task { [weak self] in
            guard let self else { return }
            try? await sleep(.seconds(max(1, look.timeIntervalSince(now()))))
            guard !Task.isCancelled else { return }
            await publish()
        }
    }

    /// Takes in how the relay answered one request: its answer to Settings, and the count of
    /// unanswered requests that spaces out the next try. A relay that refuses the pairing is
    /// not a relay that is down, and is not asked again on a timer.
    private func note(_ error: Error?, pairing: CompanionPairing, what: String) {
        link.noteRelayAnswer(error, for: pairing)
        guard let error else {
            failures = 0
            return
        }
        failures += 1
        AppLog.error(.provisor, "companion \(what): \(CompanionCenter.logName(error))")
    }

    // MARK: - Decisions

    /// Whether there is reason to keep a task waking: the relay holds a snapshot the phone
    /// can decide on, or the last publish left something unsent. A relay that turns this Mac
    /// away, for its pairing or its clock, gives none: the next change to publish asks it
    /// again.
    private var hasReasonToPoll: Bool {
        isRunning && link.pairing != nil && !link.relayTurnsMacAway
            && (published?.awaitsDecisions == true || owesRelay)
    }

    /// Runs the one waking task while there is reason to, and none otherwise.
    private func reconcilePolling() {
        guard hasReasonToPoll else {
            pollTask?.cancel()
            pollTask = nil
            return
        }
        guard pollTask == nil else { return }
        pollGeneration += 1
        let generation = pollGeneration
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                try? await sleep(.seconds(nextPollDelay()))
                guard !Task.isCancelled else { return }
                if owesRelay {
                    await publish()
                }
                if published?.awaitsDecisions == true {
                    await poll()
                }
                guard hasReasonToPoll else {
                    if pollGeneration == generation { pollTask = nil }
                    return
                }
            }
        }
    }

    private func nextPollDelay() -> TimeInterval {
        let phoneIsOpen = phoneSeen.map {
            abs(now().timeIntervalSince($0)) <= CompanionPollSchedule.attentiveWindow
        } ?? false
        if !phoneIsOpen {
            attentiveSince = nil
        } else if attentiveSince == nil {
            attentiveSince = now()
        }
        return CompanionPollSchedule.delay(
            phoneSeen: phoneSeen,
            failures: failures,
            attentiveSince: attentiveSince,
            now: now()
        )
    }

    /// Asks the relay for decisions and takes each in the order the phone sent them. A
    /// decision is deleted from the relay once intake has finished with it; one whose delete
    /// fails comes back on the next ask and is recognised by its id.
    func poll() async {
        guard let pairing = link.pairing, let relay = link.client(),
              let agreement = try? pairing.agreement()
        else { return }
        let batch: RelayClient.DecisionBatch
        do {
            batch = try await relay.decisions()
        } catch {
            note(error, pairing: pairing, what: "decisions not fetched")
            return
        }
        note(nil, pairing: pairing, what: "")
        guard link.pairing == pairing else { return }
        phoneSeen = batch.phoneSeen ?? phoneSeen
        guard !batch.decisions.isEmpty else { return }

        for queued in batch.decisions.prefix(Self.decisionsPerPoll) {
            // The pairing can end while a decision is being taken; what was sealed for the
            // pairing that ended is not put to this Mac under another.
            guard link.pairing == pairing else { return }
            await intake.take(
                frame: queued.frame,
                filedAs: queued.id,
                pairing: pairing.pairing,
                mac: agreement,
                phone: pairing.phone,
                now: now()
            )
            try? await relay.deleteDecision(queued.id)
        }
        await publish()
    }
}
