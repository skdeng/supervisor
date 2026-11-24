import AppKit
import Combine
import CoreGraphics
import Foundation

/// Whether the person is away from this Mac, judged from the Mac's own display and input.
///
/// Away means the screen is locked, the displays are asleep, or nothing has been typed,
/// clicked, or moved for three minutes. A lock or a sleeping display ends with its own event.
/// Idleness has no event to end it, so coming back from it is read from input: two samples
/// in a row, fifteen seconds apart, that each saw input since the one before.
struct DeskPresence: Equatable, Sendable {
    /// How long with no input counts as away.
    static let idleThreshold: TimeInterval = 180
    /// How often input is sampled while idleness is what makes the person away.
    static let sampleInterval: TimeInterval = 15
    /// How many samples in a row must have seen input before the person counts as back.
    static let samplesToReturn = 2

    private(set) var isLocked = false
    private(set) var displaysAsleep = false
    private(set) var isIdle = false
    private var activeSamples = 0

    var isAway: Bool { isLocked || displaysAsleep || isIdle }

    enum Event: Equatable, Sendable {
        case locked
        case unlocked
        case displaysSlept
        case displaysWoke
        /// Seconds since the last keyboard or pointer input.
        case sampled(idle: TimeInterval)
    }

    mutating func receive(_ event: Event) {
        switch event {
        case .locked:
            isLocked = true
        case .unlocked:
            // Unlocking is input. The person is at the Mac whatever the idle samples said.
            isLocked = false
            comeBack()
        case .displaysSlept:
            displaysAsleep = true
        case .displaysWoke:
            displaysAsleep = false
        case let .sampled(idle):
            if idle >= Self.idleThreshold {
                isIdle = true
                activeSamples = 0
            } else if isIdle {
                activeSamples = idle < Self.sampleInterval ? activeSamples + 1 : 0
                if activeSamples >= Self.samplesToReturn { comeBack() }
            }
        }
    }

    private mutating func comeBack() {
        isIdle = false
        activeSamples = 0
    }

    /// Forgets that the person was idle. Idleness ends only by being sampled, so when the
    /// samples stop it can no longer be known and must not be left standing: the person is
    /// taken as present until a sample says otherwise.
    mutating func stopSampling() {
        comeBack()
    }

    /// Seconds until input should next be sampled, or nil when no sample is wanted.
    ///
    /// A sample is wanted only if `watching`, meaning something would change when the person
    /// leaves or returns. A locked screen or sleeping displays need none, idle or not: their
    /// own events end them. While idleness alone makes the person away, samples come every
    /// interval to see them return. While they are present, one sample is timed for the
    /// moment the idle threshold would be reached.
    func nextSample(watching: Bool, idle: TimeInterval) -> TimeInterval? {
        guard watching, !isLocked, !displaysAsleep else { return nil }
        if isIdle { return Self.sampleInterval }
        return max(1, Self.idleThreshold - idle)
    }
}

/// Follows the Mac's lock, display, and input state and publishes whether the person is away.
///
/// It listens for lock and display events for as long as it runs, which costs nothing between
/// events. Input is sampled by one timer that exists only while `watching` is set, so with
/// nothing depending on the answer the monitor never wakes the app.
@MainActor
final class DeskPresenceMonitor: ObservableObject {
    @Published private(set) var isAway = false

    /// Whether anything would change when the person leaves or returns. The input timer runs
    /// only while this is set.
    var watching = false {
        didSet {
            guard watching != oldValue else { return }
            if !watching {
                presence.stopSampling()
                publish()
            }
            rearm()
        }
    }

    private var presence = DeskPresence()
    private var observers: [(center: NotificationCenter, token: NSObjectProtocol)] = []
    private var sampleTask: Task<Void, Never>?
    private let idleSeconds: @MainActor () -> TimeInterval
    private let sleep: @Sendable (Duration) async throws -> Void

    init(
        idleSeconds: @escaping @MainActor () -> TimeInterval = DeskPresenceMonitor.systemIdleSeconds,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.idleSeconds = idleSeconds
        self.sleep = sleep
    }

    /// Seconds since the last keyboard or pointer event in this login session.
    static func systemIdleSeconds() -> TimeInterval {
        // The event type that stands for any input.
        guard let anyInput = CGEventType(rawValue: ~0) else { return 0 }
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput)
    }

    func start() {
        guard observers.isEmpty else { return }
        let workspace = NSWorkspace.shared.notificationCenter
        let distributed = DistributedNotificationCenter.default()
        observe(workspace, NSWorkspace.screensDidSleepNotification, .displaysSlept)
        observe(workspace, NSWorkspace.screensDidWakeNotification, .displaysWoke)
        observe(distributed, Notification.Name("com.apple.screenIsLocked"), .locked)
        observe(distributed, Notification.Name("com.apple.screenIsUnlocked"), .unlocked)
        rearm()
    }

    func stop() {
        for observer in observers {
            observer.center.removeObserver(observer.token)
        }
        observers = []
        sampleTask?.cancel()
        sampleTask = nil
        watching = false
        presence = DeskPresence()
        isAway = false
    }

    private func observe(_ center: NotificationCenter, _ name: Notification.Name, _ event: DeskPresence.Event) {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.receive(event) }
        }
        observers.append((center, token))
    }

    func receive(_ event: DeskPresence.Event) {
        presence.receive(event)
        publish()
        rearm()
    }

    private func publish() {
        guard presence.isAway != isAway else { return }
        isAway = presence.isAway
        AppLog.debug(.provisor, isAway ? "desk presence: away" : "desk presence: back")
    }

    /// Replaces the input timer with one for the present state, or with none.
    private func rearm() {
        sampleTask?.cancel()
        sampleTask = nil
        guard !observers.isEmpty,
              let delay = presence.nextSample(watching: watching, idle: idleSeconds())
        else { return }
        sampleTask = Task { [weak self] in
            guard let self else { return }
            try? await sleep(.seconds(delay))
            guard !Task.isCancelled else { return }
            receive(.sampled(idle: idleSeconds()))
        }
    }
}
