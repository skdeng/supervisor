import Foundation
import Testing

@testable import SuperVisor

/// Drives the fleet center through a real session registry on disk, using this process's own
/// pid so the liveness check passes.
/// Serialized because the attention glow is a process-wide signal these tests both raise and
/// assert on.
@MainActor
@Suite("Attention queue", .serialized)
struct AgentFleetCenterTests {
    // MARK: - Harness

    private final class Harness {
        let registryURL: URL
        let monitor: ClaudeSessionMonitor
        let socket: AgentEventSocket
        let center: AgentFleetCenter
        let pid = ProcessInfo.processInfo.processIdentifier
        let sessionID = "11111111-2222-3333-4444-555555555555"

        /// Host resolution is stubbed: the test runner's own ancestry (a terminal, an IDE) would
        /// otherwise leak into every entry.
        @MainActor
        init(host: SessionHost? = nil) {
            registryURL = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("swarm-tests-\(UUID().uuidString)", isDirectory: true)
            try? FileManager.default.createDirectory(
                at: registryURL,
                withIntermediateDirectories: true
            )
            monitor = ClaudeSessionMonitor(registryURL: registryURL)
            socket = AgentEventSocket(
                socketPath: registryURL.appendingPathComponent("unused.sock").path
            )
            center = AgentFleetCenter(
                monitor: monitor,
                eventSocket: socket,
                hostResolver: { _ in host }
            )
        }

        @MainActor
        func start() {
            // The glow is process-wide and outlives whichever test raised it, so each harness
            // begins from a dark notch.
            AttentionGlowCenter.shared.clear()
            center.start()
            monitor.start()
        }

        @MainActor
        func tearDown() {
            AttentionGlowCenter.shared.clear()
            monitor.stop()
            center.stop()
            try? FileManager.default.removeItem(at: registryURL)
        }

        /// Rewrites the session's registry record. `waitingFor` is written only when present,
        /// matching Claude Code, which omits the key outside the waiting status.
        func write(
            status: String,
            statusUpdatedAt: Date,
            waitingFor: String? = nil,
            name: String = "test-session",
            entrypoint: String? = nil,
            hostSessionID: String? = nil
        ) {
            var record: [String: Any] = [
                "pid": pid,
                "sessionId": sessionID,
                "cwd": "/tmp/project",
                "kind": "interactive",
                "name": name,
                "status": status,
                "statusUpdatedAt": Int(statusUpdatedAt.timeIntervalSince1970 * 1_000),
            ]
            if let waitingFor {
                record["waitingFor"] = waitingFor
            }
            if let entrypoint {
                record["entrypoint"] = entrypoint
            }
            if let hostSessionID {
                record["hostSessionId"] = hostSessionID
            }
            let data = try! JSONSerialization.data(withJSONObject: record)
            try! data.write(
                to: registryURL.appendingPathComponent("\(pid).json"),
                options: .atomic
            )
        }

        @MainActor
        func send(
            event: String,
            lastAssistantMessage: String? = nil,
            notificationType: String? = nil,
            error: String? = nil
        ) {
            socket.onEvent?(
                FleetHookEvent(
                    sessionID: sessionID,
                    cwd: "/tmp/project",
                    event: event,
                    pid: pid,
                    tty: "/dev/ttys004",
                    status: .waitingForInput,
                    notificationType: notificationType,
                    message: notificationType == "idle_prompt"
                        ? "Claude is waiting for your input"
                        : nil,
                    lastAssistantMessage: lastAssistantMessage,
                    error: error,
                    errorDetails: nil
                )
            )
        }
    }

    /// False, with an issue recorded, when `condition` never held. The bound sits far above the
    /// milliseconds a change takes alone, since the suite runs beside every other under load; a
    /// test stops on false, because indexing what never arrived traps and ends the whole run.
    private func waitUntil(
        _ description: String,
        timeout: TimeInterval = 30,
        _ condition: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        Issue.record("timed out waiting for \(description)")
        return false
    }

    // MARK: - Tests

    @Test("A session's host app rides its entries, so a session with no tty can still be jumped to")
    func hostAppMakesSessionJumpable() async {
        let desktop = SessionHost(
            processIdentifier: 4242,
            bundleIdentifier: "com.anthropic.claudefordesktop",
            name: "Claude"
        )
        let harness = Harness(host: desktop)
        defer { harness.tearDown() }

        harness.write(status: "busy", statusUpdatedAt: Date().addingTimeInterval(-120))
        harness.start()
        guard await waitUntil("the busy session to load", { !harness.center.workingSessions.isEmpty }) else { return }

        let working = harness.center.workingSessions[0]
        #expect(working.tty == nil)
        #expect(working.host == desktop)
        #expect(working.jumpTarget?.selectsITermTab == false)
        #expect(working.jumpTarget?.label == "Open in Claude")

        harness.write(status: "idle", statusUpdatedAt: Date())
        harness.monitor.refreshSoon()
        guard await waitUntil("the finished turn to queue", { !harness.center.queue.isEmpty }) else { return }
        #expect(harness.center.queue[0].host == desktop)
    }

    @Test("A desktop-hosted session's registry record gives its entries a link to that session")
    func desktopSessionCarriesItsLink() async {
        let harness = Harness()
        defer { harness.tearDown() }
        let hostSessionID = "local_cce223bb-691d-4e02-8410-d293b45e3f76"

        harness.write(
            status: "busy",
            statusUpdatedAt: Date().addingTimeInterval(-120),
            entrypoint: "claude-desktop",
            hostSessionID: hostSessionID
        )
        harness.start()
        guard await waitUntil("the busy session to load", { !harness.center.workingSessions.isEmpty }) else { return }

        let expected = "claude://code/continue?session=\(hostSessionID)"
        let working = harness.center.workingSessions[0]
        #expect(working.jumpTarget?.sessionLink?.url.absoluteString == expected)
        #expect(working.jumpTarget?.label == "Open in Claude")

        harness.write(
            status: "idle",
            statusUpdatedAt: Date(),
            entrypoint: "claude-desktop",
            hostSessionID: hostSessionID
        )
        harness.monitor.refreshSoon()
        guard await waitUntil("the finished turn to queue", { !harness.center.queue.isEmpty }) else { return }
        #expect(harness.center.queue[0].jumpTarget?.sessionLink?.url.absoluteString == expected)

        // The hook's tty lands after the entry is queued; the rewrite keeps the link.
        harness.send(event: "Stop", lastAssistantMessage: "Done.")
        guard await waitUntil("the tty to reach the queued entry", { harness.center.queue.first?.tty != nil }) else { return }
        #expect(harness.center.queue[0].jumpTarget?.sessionLink?.url.absoluteString == expected)
        #expect(harness.center.queue[0].jumpTarget?.selectsITermTab == false)
    }

    @Test("A terminal-hosted session's registry record gives its entries no session link")
    func terminalSessionHasNoLink() async {
        let harness = Harness()
        defer { harness.tearDown() }

        harness.write(
            status: "busy",
            statusUpdatedAt: Date().addingTimeInterval(-120),
            entrypoint: "cli"
        )
        harness.start()
        guard await waitUntil("the busy session to load", { !harness.center.workingSessions.isEmpty }) else { return }

        #expect(harness.center.workingSessions[0].sessionLink == nil)
        #expect(harness.center.workingSessions[0].jumpTarget == nil)
    }

    @Test("A busy session is listed as working, with the tty a hook validated, until it stops")
    func busySessionIsWorking() async {
        let harness = Harness()
        defer { harness.tearDown() }

        let startedAt = Date().addingTimeInterval(-120)
        harness.write(status: "busy", statusUpdatedAt: startedAt, name: "refactor-auth")
        harness.start()
        guard await waitUntil("the busy session to load", { !harness.center.workingSessions.isEmpty }) else { return }

        let working = harness.center.workingSessions
        #expect(working.count == 1)
        #expect(working[0].sessionPID == harness.pid)
        #expect(working[0].name == "refactor-auth")
        #expect(working[0].cwd == "/tmp/project")
        #expect(working[0].tty == nil, "no hook has reported a tty yet")
        #expect(abs(working[0].since.timeIntervalSince(startedAt)) < 0.01)

        harness.send(event: "UserPromptSubmit")
        #expect(harness.center.workingSessions[0].tty == "/dev/ttys004")

        harness.write(status: "idle", statusUpdatedAt: Date())
        harness.monitor.refreshSoon()
        guard await waitUntil("the session to stop working", { harness.center.workingSessions.isEmpty }) else { return }
        #expect(harness.center.workingCount == 0)
    }

    @Test("A session stopped on its own dialog queues without lighting the notch")
    func openDialogQueuesSilently() async {
        let harness = Harness()
        defer { harness.tearDown() }

        harness.write(status: "waiting", statusUpdatedAt: Date(), waitingFor: "dialog open")
        harness.start()
        guard await waitUntil("the dialog wait to queue", { !harness.center.queue.isEmpty }) else { return }

        #expect(harness.center.queue[0].reason == .waiting(detail: "dialog open"))
        #expect(!AttentionGlowCenter.shared.isRaised, "an open dialog is already on screen")

        // The same session then stops on an approval, which the user has not seen.
        harness.write(status: "waiting", statusUpdatedAt: Date(), waitingFor: "approve Bash")
        harness.monitor.refreshSoon()
        guard await waitUntil("the approval to light the notch", { AttentionGlowCenter.shared.isRaised }) else { return }

        #expect(harness.center.queue[0].reason == .waiting(detail: "approve Bash"))
    }

    @Test("A finished turn enters the queue naming how long it ran")
    func finishedTurnEnters() async {
        let harness = Harness()
        defer { harness.tearDown() }

        harness.write(status: "busy", statusUpdatedAt: Date().addingTimeInterval(-120))
        harness.start()
        guard await waitUntil("the busy session to load", { !harness.center.sessions.isEmpty }) else { return }
        #expect(harness.center.queue.isEmpty, "a busy session needs no attention")

        harness.write(status: "idle", statusUpdatedAt: Date())
        harness.monitor.refreshSoon()
        guard await waitUntil("the finished turn to queue", { !harness.center.queue.isEmpty }) else { return }

        guard case let .finished(turnDuration, summary) = harness.center.queue[0].reason else {
            Issue.record("expected a finished reason, got \(harness.center.queue[0].reason)")
            return
        }
        #expect(turnDuration ?? 0 >= 100)
        #expect(summary == nil, "no Stop hook fired, so no closing message was captured")
    }

    @Test("The idle notification never replaces what the turn actually said")
    func idleNotificationDoesNotDowngrade() async {
        let harness = Harness()
        defer { harness.tearDown() }

        harness.write(status: "busy", statusUpdatedAt: Date().addingTimeInterval(-120))
        harness.start()
        guard await waitUntil("the busy session to load", { !harness.center.sessions.isEmpty }) else { return }

        harness.send(event: "Stop", lastAssistantMessage: "Tests pass and the build is clean.")
        harness.write(status: "idle", statusUpdatedAt: Date())
        harness.monitor.refreshSoon()
        guard await waitUntil("the finished turn to queue", { !harness.center.queue.isEmpty }) else { return }

        let queuedAt = harness.center.queue[0].since
        guard case let .finished(_, summary) = harness.center.queue[0].reason else {
            Issue.record("expected a finished reason, got \(harness.center.queue[0].reason)")
            return
        }
        #expect(summary == "Tests pass and the build is clean.")

        // The idle notification arrives a minute later carrying only a fixed sentence.
        harness.send(event: "Notification", notificationType: "idle_prompt")
        try? await Task.sleep(for: .milliseconds(300))

        guard case let .finished(_, stillSummary) = harness.center.queue[0].reason else {
            Issue.record("the closing summary was replaced by the generic notification")
            return
        }
        #expect(stillSummary == "Tests pass and the build is clean.")
        #expect(harness.center.queue[0].since == queuedAt, "the row's age must not restart")
    }

    @Test("A turn ending in a question is distinguished from one ending in a report")
    func questionIsDetected() async {
        let harness = Harness()
        defer { harness.tearDown() }

        harness.write(status: "busy", statusUpdatedAt: Date().addingTimeInterval(-120))
        harness.start()
        guard await waitUntil("the busy session to load", { !harness.center.sessions.isEmpty }) else { return }

        harness.send(
            event: "Stop",
            lastAssistantMessage: "Which auth approach do you want?"
        )
        harness.write(status: "idle", statusUpdatedAt: Date())
        harness.monitor.refreshSoon()
        guard await waitUntil("the question to queue", { !harness.center.queue.isEmpty }) else { return }

        #expect(
            harness.center.queue[0].reason == .asked(question: "Which auth approach do you want?")
        )
    }

    @Test("A session blocked on approval enters immediately, however short the turn")
    func waitingEntersRegardlessOfTurnLength() async {
        let harness = Harness()
        defer { harness.tearDown() }

        // One second of work — far below the threshold a finished turn must clear.
        harness.write(status: "busy", statusUpdatedAt: Date().addingTimeInterval(-1))
        harness.start()
        guard await waitUntil("the busy session to load", { !harness.center.sessions.isEmpty }) else { return }

        harness.write(status: "waiting", statusUpdatedAt: Date(), waitingFor: "approve Bash")
        harness.monitor.refreshSoon()
        guard await waitUntil("the blocked session to queue", { !harness.center.queue.isEmpty }) else { return }

        #expect(harness.center.queue[0].reason == .waiting(detail: "approve Bash"))
        #expect(harness.center.queue[0].reason.isBlocking)
    }

    @Test("A failed turn outranks every other reason for the same session")
    func failureOutranksFinished() async {
        let harness = Harness()
        defer { harness.tearDown() }

        harness.write(status: "busy", statusUpdatedAt: Date().addingTimeInterval(-120))
        harness.start()
        guard await waitUntil("the busy session to load", { !harness.center.sessions.isEmpty }) else { return }

        harness.send(event: "Stop", lastAssistantMessage: "Partial work done.")
        harness.write(status: "idle", statusUpdatedAt: Date())
        harness.monitor.refreshSoon()
        guard await waitUntil("the finished turn to queue", { !harness.center.queue.isEmpty }) else { return }

        harness.send(event: "StopFailure", error: "rate_limit")
        guard await waitUntil("the failure to take over", {
            if case .failed = harness.center.queue.first?.reason { return true }
            return false
        }) else { return }

        #expect(harness.center.queue[0].reason == .failed(error: "rate_limit", details: nil))
    }

    @Test("Resuming a session clears its attention entry")
    func resumingClearsTheEntry() async {
        let harness = Harness()
        defer { harness.tearDown() }

        harness.write(status: "busy", statusUpdatedAt: Date().addingTimeInterval(-120))
        harness.start()
        guard await waitUntil("the busy session to load", { !harness.center.sessions.isEmpty }) else { return }

        harness.write(status: "idle", statusUpdatedAt: Date())
        harness.monitor.refreshSoon()
        guard await waitUntil("the finished turn to queue", { !harness.center.queue.isEmpty }) else { return }

        harness.write(status: "busy", statusUpdatedAt: Date())
        harness.monitor.refreshSoon()
        guard await waitUntil("the entry to clear", { harness.center.queue.isEmpty }) else { return }

        #expect(harness.center.queue.isEmpty)
    }
}
