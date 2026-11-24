import CompanionLink
import Foundation
import Testing

@testable import SuperVisor

private let start = Date(timeIntervalSince1970: 1_763_900_000)

private func input(
    away: Bool,
    waiting: [String] = ["a"],
    signIns: Int = 0,
    after seconds: TimeInterval = 0
) -> CompanionIsland.Input {
    CompanionIsland.Input(isAway: away, waiting: waiting, signIns: signIns, now: start.addingTimeInterval(seconds))
}

/// Runs the inputs in order from `island`, keeping each new state, and returns the commands
/// as `start 2 1`, with `-` where a step sent nothing.
private func run(_ inputs: [CompanionIsland.Input], from island: CompanionIsland = CompanionIsland()) -> (CompanionIsland, [String]) {
    var island = island
    var sent: [String] = []
    for input in inputs {
        let (next, command) = island.step(input)
        island = next
        sent.append(command.map { "\($0.kind.rawValue) \($0.counts.ideas) \($0.counts.signIns)" } ?? "-")
    }
    return (island, sent)
}

@Suite struct CompanionIslandTests {
    @Test func nothingStartsWhileThePersonIsAtTheMac() {
        let (island, sent) = run([input(away: false)])
        #expect(sent == ["-"])
        #expect(!island.isLive)
        #expect(island.told.isEmpty)
    }

    @Test func leavingWithAnIdeaThePhoneHasNotBeenToldOfStartsTheIsland() {
        let (island, sent) = run([input(away: true, waiting: ["a", "b"], signIns: 1)])
        #expect(sent == ["start 2 1"])
        #expect(island.isLive)
        #expect(island.told == ["a", "b"])
    }

    @Test func comingBackEndsIt() {
        let (island, sent) = run([input(away: true), input(away: false, after: 60)])
        #expect(sent == ["start 1 0", "end 1 0"])
        #expect(!island.isLive)
    }

    @Test func leavingAgainWithTheSameIdeasStartsNothing() {
        let (_, sent) = run([
            input(away: true),
            input(away: false, after: 60),
            input(away: true, after: 3600),
        ])
        #expect(sent == ["start 1 0", "end 1 0", "-"])
    }

    @Test func aNewIdeaWhileAwayUpdatesTheCountAndCountsAsTold() {
        let (island, sent) = run([
            input(away: true, waiting: ["a"]),
            input(away: true, waiting: ["a", "b"], after: 60),
            input(away: true, waiting: ["a", "b"], after: 120),
        ])
        #expect(sent == ["start 1 0", "update 2 0", "-"])
        #expect(island.told == ["a", "b"])
    }

    @Test func aChangeInSignInsAloneUpdatesTheIsland() {
        let (_, sent) = run([input(away: true), input(away: true, signIns: 2, after: 60)])
        #expect(sent == ["start 1 0", "update 1 2"])
    }

    @Test func signInsAloneStartNothing() {
        let (_, sent) = run([input(away: true, waiting: [], signIns: 3)])
        #expect(sent == ["-"])
    }

    @Test func decidingEverythingEndsTheIsland() {
        let (island, sent) = run([input(away: true), input(away: true, waiting: [], after: 60)])
        #expect(sent == ["start 1 0", "end 0 0"])
        #expect(!island.isLive)
    }

    @Test func aNewIdeaSoonAfterAnIslandEndedWaitsOutTheSpacing() {
        let (_, sent) = run([
            input(away: true, waiting: ["a"]),
            input(away: true, waiting: [], after: 60),
            input(away: true, waiting: ["b"], after: 120),
            input(away: true, waiting: ["b"], after: 60 * 15 - 1),
            input(away: true, waiting: ["b"], after: 60 * 15),
        ])
        #expect(sent == ["start 1 0", "end 0 0", "-", "-", "start 1 0"])
    }

    @Test func afterEightHoursNothingIsSentAndOnlyANewIdeaStartsAgain() {
        let eightHours: TimeInterval = 8 * 3600
        let (island, sent) = run([
            input(away: true, waiting: ["a"]),
            input(away: true, waiting: ["a"], after: eightHours - 1),
            input(away: true, waiting: ["a"], after: eightHours),
            input(away: true, waiting: ["a"], after: eightHours + 60),
            input(away: true, waiting: ["a", "b"], after: eightHours + 120),
        ])
        #expect(sent == ["start 1 0", "-", "-", "-", "start 2 0"])
        #expect(island.isLive)
    }

    @Test func comingBackAfterIOSEndedTheIslandSendsNothing() {
        let (_, sent) = run([
            input(away: true),
            input(away: false, after: 8 * 3600 + 1),
        ])
        #expect(sent == ["start 1 0", "-"])
    }

    @Test func whatWasToldStaysToldWhileNothingReadsAsWaiting() {
        // ProVisor switched off, or its folder not read yet: nothing reads as waiting.
        let (island, sent) = run([
            input(away: true, waiting: ["a"]),
            input(away: false, waiting: [], after: 60),
            input(away: true, waiting: ["a"], after: 3600),
        ])
        #expect(sent == ["start 1 0", "end 0 0", "-"])
        #expect(island.told == ["a"])
    }

    @Test func theOldestIDsAreForgottenPastTheLimit() {
        let many = (0..<(CompanionIsland.maximumTold + 5)).map { "p-\($0)" }
        let (island, _) = run([input(away: true, waiting: many)])
        #expect(island.told.count == CompanionIsland.maximumTold)
        #expect(island.told.last == many.last)
    }

    @Test func aShowingIslandIsLookedAtAgainWhenIOSWouldEndIt() {
        let (island, _) = run([input(away: true)])
        #expect(island.nextLook(for: input(away: true, after: 60)) == start.addingTimeInterval(8 * 3600))
    }

    @Test func aStartHeldBackByTheSpacingIsLookedAtAgainWhenItBecomesPossible() {
        let (island, _) = run([
            input(away: true, waiting: ["a"]),
            input(away: true, waiting: [], after: 60),
        ])
        let held = input(away: true, waiting: ["b"], after: 120)
        #expect(island.nextLook(for: held) == start.addingTimeInterval(15 * 60))
        #expect(island.nextLook(for: input(away: false, waiting: ["b"], after: 120)) == nil)
        #expect(island.nextLook(for: input(away: true, waiting: [], after: 120)) == nil)
    }

    @Test func withNothingHeldBackNoLookIsWanted() {
        #expect(CompanionIsland().nextLook(for: input(away: true)) == nil)
        #expect(CompanionIsland().nextLook(for: input(away: false)) == nil)
    }

    @Test func aStartThatReachedNoPhoneTellsNobodyAndHoldsOffTheNextTry() {
        let island = CompanionIsland().afterUndeliveredStart(at: start)

        #expect(!island.isLive)
        #expect(island.told.isEmpty)
        #expect(run([input(away: true, after: 60)], from: island).1 == ["-"])
        #expect(run([input(away: true, after: 15 * 60)], from: island).1 == ["start 1 0"])
    }

    @Test func whatWasToldBeforeARelaunchIsNotToldAgain() {
        let (_, sent) = run([input(away: true, waiting: ["a"])], from: CompanionIsland(told: ["a"]))
        #expect(sent == ["-"])
    }
}

@Suite struct DeskPresenceTests {
    private func presence(after events: [DeskPresence.Event]) -> DeskPresence {
        var presence = DeskPresence()
        for event in events { presence.receive(event) }
        return presence
    }

    @Test func thePersonIsPresentUntilSomethingSaysOtherwise() {
        #expect(!DeskPresence().isAway)
    }

    @Test func aLockedScreenIsAwayUntilItIsUnlocked() {
        #expect(presence(after: [.locked]).isAway)
        #expect(!presence(after: [.locked, .unlocked]).isAway)
    }

    @Test func sleepingDisplaysAreAwayUntilTheyWake() {
        #expect(presence(after: [.displaysSlept]).isAway)
        #expect(!presence(after: [.displaysSlept, .displaysWoke]).isAway)
    }

    @Test func aLockedScreenStaysAwayWhenTheDisplaysWake() {
        #expect(presence(after: [.locked, .displaysSlept, .displaysWoke]).isAway)
    }

    @Test func threeMinutesWithNoInputIsAway() {
        #expect(!presence(after: [.sampled(idle: 179)]).isAway)
        #expect(presence(after: [.sampled(idle: 180)]).isAway)
    }

    @Test func oneSampleWithInputIsNotYetBack() {
        #expect(presence(after: [.sampled(idle: 200), .sampled(idle: 2)]).isAway)
    }

    @Test func twoSamplesInARowWithInputAreBack() {
        #expect(!presence(after: [.sampled(idle: 200), .sampled(idle: 2), .sampled(idle: 5)]).isAway)
    }

    @Test func aSampleWithNoNewInputStartsTheCountAgain() {
        let events: [DeskPresence.Event] = [
            .sampled(idle: 200), .sampled(idle: 2), .sampled(idle: 17), .sampled(idle: 3),
        ]
        #expect(presence(after: events).isAway)
    }

    @Test func unlockingIsBackAtOnceEvenFromIdleness() {
        #expect(!presence(after: [.sampled(idle: 400), .locked, .unlocked]).isAway)
    }

    @Test func noSampleIsWantedWhileNothingDependsOnTheAnswer() {
        #expect(DeskPresence().nextSample(watching: false, idle: 10) == nil)
        #expect(presence(after: [.sampled(idle: 200)]).nextSample(watching: false, idle: 200) == nil)
    }

    @Test func whilePresentTheNextSampleIsTimedForTheThreshold() {
        #expect(DeskPresence().nextSample(watching: true, idle: 30) == 150)
        #expect(DeskPresence().nextSample(watching: true, idle: 500) == 1)
    }

    @Test func whileIdleSamplesComeEveryFifteenSeconds() {
        #expect(presence(after: [.sampled(idle: 200)]).nextSample(watching: true, idle: 215) == 15)
    }

    @Test func aLockOrSleepingDisplaysNeedNoSamplesIdleOrNot() {
        #expect(presence(after: [.locked]).nextSample(watching: true, idle: 10) == nil)
        #expect(presence(after: [.displaysSlept]).nextSample(watching: true, idle: 10) == nil)
        #expect(presence(after: [.sampled(idle: 200), .locked]).nextSample(watching: true, idle: 400) == nil)
        #expect(presence(after: [.sampled(idle: 200), .displaysSlept]).nextSample(watching: true, idle: 400) == nil)
    }

    @Test func idlenessIsForgottenWhenTheSamplesStop() {
        var idle = presence(after: [.sampled(idle: 200)])
        idle.stopSampling()
        #expect(!idle.isAway)

        var locked = presence(after: [.sampled(idle: 200), .locked])
        locked.stopSampling()
        #expect(locked.isAway)
    }
}

@MainActor
@Suite struct DeskPresenceMonitorTests {
    /// A monitor whose idle time a test sets, and whose waits pass at once.
    private final class Idle: @unchecked Sendable {
        private let lock = NSLock()
        private var seconds: TimeInterval = 0
        var value: TimeInterval {
            get { lock.withLock { seconds } }
            set { lock.withLock { seconds = newValue } }
        }
    }

    private let idle = Idle()

    private func monitor() -> DeskPresenceMonitor {
        DeskPresenceMonitor(idleSeconds: { [idle] in idle.value }, sleep: { _ in await Task.yield() })
    }

    private func wait(for condition: () -> Bool) async {
        for _ in 0..<20_000 where !condition() {
            await Task.yield()
        }
    }

    @Test func withNothingDependingOnItInputIsNeverSampled() async {
        let monitor = monitor()
        idle.value = 600
        monitor.start()
        defer { monitor.stop() }

        for _ in 0..<500 { await Task.yield() }

        #expect(!monitor.isAway)
    }

    @Test func onceWatchedAPersonWhoHasBeenIdleReadsAsAway() async {
        let monitor = monitor()
        idle.value = 600
        monitor.start()
        defer { monitor.stop() }

        monitor.watching = true
        await wait { monitor.isAway }

        #expect(monitor.isAway)
    }

    @Test func inputAfterIdlenessReadsAsBackWithinTwoSamples() async {
        let monitor = monitor()
        idle.value = 600
        monitor.start()
        defer { monitor.stop() }
        monitor.watching = true
        await wait { monitor.isAway }

        idle.value = 1
        await wait { !monitor.isAway }

        #expect(!monitor.isAway)
    }

    @Test func whenNothingDependsOnItAnyMoreIdlenessIsForgotten() async {
        let monitor = monitor()
        idle.value = 600
        monitor.start()
        defer { monitor.stop() }
        monitor.watching = true
        await wait { monitor.isAway }

        monitor.watching = false

        #expect(!monitor.isAway)
    }

    @Test func aLockedScreenIsAwayWhetherOrNotAnythingIsWatching() {
        let monitor = monitor()
        monitor.start()
        defer { monitor.stop() }

        monitor.receive(.locked)
        #expect(monitor.isAway)
        monitor.receive(.unlocked)
        #expect(!monitor.isAway)
    }

    @Test func stoppingLeavesNothingWatchedAndNobodyAway() {
        let monitor = monitor()
        monitor.start()
        monitor.watching = true
        monitor.receive(.locked)

        monitor.stop()

        #expect(!monitor.watching)
        #expect(!monitor.isAway)
    }
}
