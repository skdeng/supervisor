import Combine
import CompanionLink
import Foundation
import Testing

@testable import SuperVisor

private func proposal(_ id: String, why: String? = nil) -> Proposal {
    Proposal(
        id: id,
        title: "Title of \(id)",
        why: why,
        options: [
            ProposalOption(label: "Suggested", action: "Do \(id)."),
            ProposalOption(label: "Other", action: "Do something else about \(id)."),
        ],
        kind: nil,
        created: Date(timeIntervalSince1970: 1_763_800_000),
        expires: nil,
        status: .proposed,
        result: nil,
        isCleared: false,
        standingOffer: nil
    )
}

@MainActor
@Suite struct ProVisorCompanionTests {
    private let clock: CompanionClock
    private let relay: FakeRelay
    private let phone = FakePhone()
    private let folder = ScratchFolder()
    private let store = InMemorySecretStore()
    private let suite = "companion-tests-\(UUID().uuidString)"
    private let presence = DeskPresenceMonitor(idleSeconds: { 0 }, sleep: { _ in try await Task.sleep(for: .seconds(3600)) })

    private var defaults: UserDefaults { UserDefaults(suiteName: suite)! }

    init() {
        let clock = CompanionClock()
        self.clock = clock
        relay = FakeRelay(adminToken: companionAdminToken, clock: { clock.now })
    }

    private let changes = PassthroughSubject<Void, Never>()

    private func companion(_ source: FakeCompanionSource, link: CompanionCenter) -> ProVisorCompanion {
        ProVisorCompanion(
            source: source,
            link: link,
            changes: changes.eraseToAnyPublisher(),
            presence: presence,
            ledgerURL: folder.url.appendingPathComponent("ledger.json"),
            defaults: defaults,
            now: { [clock] in clock.now },
            // The wait before a publish passes at once; the waits between asks of the relay
            // never do, so a started companion asks only when a test tells it to.
            sleep: { duration in
                if duration < .seconds(1) {
                    await Task.yield()
                } else {
                    try await Task.sleep(for: .seconds(3600))
                }
            }
        )
    }

    /// Lets the companion's own tasks run until `condition` holds.
    private func wait(for condition: () -> Bool) async {
        for _ in 0..<20_000 where !condition() {
            await Task.yield()
        }
    }

    private func cleanUp() {
        folder.remove()
        UserDefaults.standard.removePersistentDomain(forName: suite)
    }

    private func ids(_ snapshot: Snapshot) throws -> [String] {
        try snapshot.items.map { try $0.proposal().id }
    }

    @Test func thePhoneOpensWhatTheMacPublished() async throws {
        defer { cleanUp() }
        let link = try pairedCenter(with: phone, through: relay, store: store, clock: clock)
        let pairing = try #require(link.pairing)
        let source = FakeCompanionSource([proposal("unused-gym")])
        source.signInPrompts = [
            SignInDemand.Item(host: "bank.example.com", displayName: "Bank", kind: .signedOut(keepsSession: true), proposalID: nil),
        ]

        let sent = await companion(source, link: link).publish()

        #expect(sent)
        let snapshot = try phone.snapshot(from: relay, pairing: pairing)
        #expect(try ids(snapshot) == ["unused-gym"])
        #expect(snapshot.mode == .active)
        #expect(snapshot.signIns == [.init(host: "bank.example.com", name: "Bank")])
        #expect(snapshot.published.date == clock.now)
    }

    @Test func aViewThatHasNotChangedIsNotSentAgain() async throws {
        defer { cleanUp() }
        let link = try pairedCenter(with: phone, through: relay, store: store, clock: clock)
        let companion = companion(FakeCompanionSource([proposal("unused-gym")]), link: link)

        await companion.publish()
        clock.advance(60)
        let current = await companion.publish()

        #expect(current)
        #expect(relay.count("PUT snapshot") == 1)
    }

    @Test func aChangeIsSentUnderAHigherRevision() async throws {
        defer { cleanUp() }
        let link = try pairedCenter(with: phone, through: relay, store: store, clock: clock)
        let pairing = try #require(link.pairing)
        let source = FakeCompanionSource([proposal("unused-gym")])
        let companion = companion(source, link: link)

        await companion.publish()
        let first = try phone.snapshot(from: relay, pairing: pairing).revision
        source.actingID = "unused-gym"
        await companion.publish()

        let second = try phone.snapshot(from: relay, pairing: pairing)
        #expect(second.revision > first)
        #expect(second.items.map(\.state) == [.working])
        #expect(relay.count("PUT snapshot") == 2)
    }

    @Test func revisionsKeepRisingAcrossARelaunchWithTheClockStill() async throws {
        defer { cleanUp() }
        let link = try pairedCenter(with: phone, through: relay, store: store, clock: clock)
        let pairing = try #require(link.pairing)
        await companion(FakeCompanionSource([proposal("unused-gym")]), link: link).publish()
        let before = try phone.snapshot(from: relay, pairing: pairing).revision

        let relaunched = companion(FakeCompanionSource([proposal("unused-gym")]), link: link)
        await relaunched.publish()

        #expect(try phone.snapshot(from: relay, pairing: pairing).revision == before + 1)
    }

    @Test func withNoPhonePairedNothingIsSent() async {
        defer { cleanUp() }
        let link = CompanionCenter(vault: CompanionVault(store: store), transport: relay, now: { [clock] in clock.now })

        let sent = await companion(FakeCompanionSource([proposal("unused-gym")]), link: link).publish()

        #expect(!sent)
        #expect(relay.count("PUT snapshot") == 0)
    }

    @Test func aPublishThatFailsIsSentOnTheNextTry() async throws {
        defer { cleanUp() }
        let link = try pairedCenter(with: phone, through: relay, store: store, clock: clock)
        let pairing = try #require(link.pairing)
        let companion = companion(FakeCompanionSource([proposal("unused-gym")]), link: link)
        relay.goOffline()

        let failed = await companion.publish()
        relay.goOffline(false)
        let sent = await companion.publish()

        #expect(!failed)
        #expect(sent)
        #expect(try ids(phone.snapshot(from: relay, pairing: pairing)) == ["unused-gym"])
    }

    @Test func withProVisorOffThePhoneIsToldSo() async throws {
        defer { cleanUp() }
        let link = try pairedCenter(with: phone, through: relay, store: store, clock: clock)
        let pairing = try #require(link.pairing)
        let source = FakeCompanionSource([proposal("unused-gym")])
        let companion = companion(source, link: link)
        await companion.publish()

        source.isActive = false
        await companion.publish()

        let snapshot = try phone.snapshot(from: relay, pairing: pairing)
        #expect(snapshot.mode == .off)
        #expect(snapshot.items.isEmpty)
    }

    @Test func aDecisionMadeOnThePhoneIsPutToProVisorDeletedAndAnswered() async throws {
        defer { cleanUp() }
        let link = try pairedCenter(with: phone, through: relay, store: store, clock: clock)
        let pairing = try #require(link.pairing)
        let source = FakeCompanionSource([proposal("unused-gym")])
        let companion = companion(source, link: link)
        await companion.publish()
        let shown = try #require(try phone.snapshot(from: relay, pairing: pairing).items.first)

        let decision = try await phone.send(
            .approve(option: 1, always: false),
            on: shown,
            pairing: pairing,
            through: relay,
            made: clock.now,
            clock: { [clock] in clock.now }
        )
        await companion.poll()

        #expect(source.calls == [.approve("unused-gym", option: 1, always: false)])
        #expect(relay.pairings[pairing.pairing]?.decisions.isEmpty == true)
        let after = try phone.snapshot(from: relay, pairing: pairing)
        #expect(after.receipts == [.init(decision: decision, proposal: "unused-gym", outcome: .taken)])
        #expect(after.items.map(\.state) == [.queued])
    }

    @Test func aDecisionOnTextTheMacNoLongerHoldsIsAnsweredAsChanged() async throws {
        defer { cleanUp() }
        let link = try pairedCenter(with: phone, through: relay, store: store, clock: clock)
        let pairing = try #require(link.pairing)
        let source = FakeCompanionSource([proposal("unused-gym")])
        let companion = companion(source, link: link)
        await companion.publish()
        let shown = try #require(try phone.snapshot(from: relay, pairing: pairing).items.first)

        source.proposals = [proposal("unused-gym", why: "Rewritten since.")]
        let decision = try await phone.send(.dismiss, on: shown, pairing: pairing, through: relay, made: clock.now, clock: { [clock] in clock.now })
        await companion.poll()

        #expect(source.calls.isEmpty)
        let after = try phone.snapshot(from: relay, pairing: pairing)
        #expect(after.receipts == [.init(decision: decision, proposal: "unused-gym", outcome: .changed)])
    }

    @Test func aDecisionTheRelayHandsOverAgainIsNotPutToProVisorAgain() async throws {
        defer { cleanUp() }
        let link = try pairedCenter(with: phone, through: relay, store: store, clock: clock)
        let pairing = try #require(link.pairing)
        let source = FakeCompanionSource([proposal("unused-gym"), proposal("other")])
        let companion = companion(source, link: link)
        await companion.publish()
        let shown = try #require(try phone.snapshot(from: relay, pairing: pairing).items.last)
        try await phone.send(.dismiss, on: shown, pairing: pairing, through: relay, made: clock.now, clock: { [clock] in clock.now })
        let held = try #require(relay.pairings[pairing.pairing]?.decisions.first)

        await companion.poll()
        relay.redeliver(held, for: pairing.pairing)
        await companion.poll()

        #expect(source.calls.count == 1)
        #expect(relay.pairings[pairing.pairing]?.decisions.isEmpty == true)
    }

    @Test func whileThePersonIsAtTheMacThePhonesIslandIsLeftAlone() async throws {
        defer { cleanUp() }
        let link = try pairedCenter(with: phone, through: relay, store: store, clock: clock)

        await companion(FakeCompanionSource([proposal("unused-gym")]), link: link).publish()

        #expect(relay.islandCommands.isEmpty)
    }

    @Test func leavingWithAnIdeaWaitingStartsTheIslandAndComingBackEndsIt() async throws {
        defer { cleanUp() }
        let link = try pairedCenter(with: phone, through: relay, store: store, clock: clock)
        let source = FakeCompanionSource([proposal("unused-gym"), proposal("other")])
        source.signInPrompts = [
            SignInDemand.Item(host: "bank.example.com", displayName: "Bank", kind: .signedOut(keepsSession: true), proposalID: nil),
        ]
        let companion = companion(source, link: link)
        presence.start()
        defer { presence.stop() }

        presence.receive(.locked)
        await companion.publish()
        #expect(relay.islandCommands == ["start 2 1"])
        #expect(companion.island.isLive)

        source.proposals.removeLast()
        await companion.publish()
        #expect(relay.islandCommands == ["start 2 1", "update 1 1"])

        presence.receive(.unlocked)
        await companion.publish()
        #expect(relay.islandCommands == ["start 2 1", "update 1 1", "end 1 1"])
        #expect(!companion.island.isLive)
    }

    @Test func leavingAgainWithTheSameIdeasWaitingStartsNothing() async throws {
        defer { cleanUp() }
        let link = try pairedCenter(with: phone, through: relay, store: store, clock: clock)
        let companion = companion(FakeCompanionSource([proposal("unused-gym")]), link: link)
        presence.start()
        defer { presence.stop() }

        presence.receive(.locked)
        await companion.publish()
        presence.receive(.unlocked)
        await companion.publish()
        clock.advance(3600)
        presence.receive(.locked)
        await companion.publish()

        #expect(relay.islandCommands == ["start 1 0", "end 1 0"])
    }

    @Test func whatThePhoneWasToldSurvivesARelaunch() async throws {
        defer { cleanUp() }
        let link = try pairedCenter(with: phone, through: relay, store: store, clock: clock)
        presence.start()
        defer { presence.stop() }
        presence.receive(.locked)
        await companion(FakeCompanionSource([proposal("unused-gym")]), link: link).publish()
        presence.receive(.unlocked)

        clock.advance(3600)
        let relaunched = companion(FakeCompanionSource([proposal("unused-gym")]), link: link)
        presence.receive(.locked)
        await relaunched.publish()

        #expect(relay.islandCommands == ["start 1 0"])
    }

    @Test func aStartTheRelayCouldNotSendIsTriedAgainOnTheNextLook() async throws {
        defer { cleanUp() }
        let link = try pairedCenter(with: phone, through: relay, store: store, clock: clock)
        let companion = companion(FakeCompanionSource([proposal("unused-gym")]), link: link)
        presence.start()
        defer { presence.stop() }
        await companion.publish()
        presence.receive(.locked)

        relay.goOffline()
        await companion.publish()
        #expect(!companion.island.isLive)

        relay.goOffline(false)
        await companion.publish()
        #expect(companion.island.isLive)
        #expect(relay.islandCommands == ["start 1 0"])
    }

    @Test func aStartThatReachedNoPhoneLeavesTheIdeaUntold() async throws {
        defer { cleanUp() }
        let link = try pairedCenter(with: phone, through: relay, store: store, clock: clock)
        let companion = companion(FakeCompanionSource([proposal("unused-gym")]), link: link)
        presence.start()
        defer { presence.stop() }
        relay.deliver(as: "none")
        presence.receive(.locked)

        await companion.publish()
        await companion.publish()
        #expect(relay.islandCommands == ["start 1 0"])
        #expect(!companion.island.isLive)

        relay.deliver(as: "activity")
        clock.advance(CompanionIsland.startSpacing)
        await companion.publish()
        #expect(relay.islandCommands == ["start 1 0", "start 1 0"])
        #expect(companion.island.isLive)
    }

    @Test func onceStartedAChangeInProVisorIsPublishedWithoutBeingAsked() async throws {
        defer { cleanUp() }
        let link = try pairedCenter(with: phone, through: relay, store: store, clock: clock)
        let pairing = try #require(link.pairing)
        let source = FakeCompanionSource([proposal("unused-gym")])
        let companion = companion(source, link: link)

        companion.start()
        await wait { relay.count("PUT snapshot") == 1 }
        source.proposals.append(proposal("second"))
        changes.send()
        await wait { relay.count("PUT snapshot") == 2 }
        companion.stop()

        #expect(try ids(phone.snapshot(from: relay, pairing: pairing)).count == 2)
    }

    @Test func changesThePhoneIsNeverShownSendNothing() async throws {
        defer { cleanUp() }
        let link = try pairedCenter(with: phone, through: relay, store: store, clock: clock)
        let companion = companion(FakeCompanionSource([proposal("unused-gym")]), link: link)

        companion.start()
        await wait { relay.count("PUT snapshot") == 1 }
        for _ in 0..<5 { changes.send() }
        for _ in 0..<2_000 { await Task.yield() }
        companion.stop()

        #expect(relay.count("PUT snapshot") == 1)
    }

    @Test func theRelayIsAskedForDecisionsOnlyWhileSomethingCanBeDecided() async throws {
        defer { cleanUp() }
        let link = try pairedCenter(with: phone, through: relay, store: store, clock: clock)
        let source = FakeCompanionSource([proposal("unused-gym")])
        let companion = companion(source, link: link)

        companion.start()
        await wait { companion.isPolling }
        #expect(companion.isPolling)

        source.proposals = []
        changes.send()
        await wait { !companion.isPolling }
        #expect(!companion.isPolling)
        companion.stop()
    }

    @Test func stoppingTellsThePhoneProVisorIsOffAndLeavesNothingWaking() async throws {
        defer { cleanUp() }
        let link = try pairedCenter(with: phone, through: relay, store: store, clock: clock)
        let pairing = try #require(link.pairing)
        let source = FakeCompanionSource([proposal("unused-gym")])
        let companion = companion(source, link: link)
        companion.start()
        await wait { companion.isPolling }

        // The module switches ProVisor off, then stops the companion.
        source.isActive = false
        companion.stop()
        await wait { (try? phone.snapshot(from: relay, pairing: pairing).mode) == .off }

        #expect(try phone.snapshot(from: relay, pairing: pairing).mode == .off)
        #expect(!companion.isPolling)
    }

    @Test func aRelayThatRefusesThePairingIsReportedAndNotAskedOnATimer() async throws {
        defer { cleanUp() }
        let link = try pairedCenter(with: phone, through: relay, store: store, clock: clock)
        let companion = companion(FakeCompanionSource([proposal("unused-gym")]), link: link)
        relay.refuse(with: 401)

        companion.start()
        await wait { link.relayRefusesPairing }

        #expect(link.relayRefusesPairing)
        #expect(companion.owesRelay)
        #expect(!companion.isPolling)
        #expect(link.pairing != nil)

        relay.refuse(with: nil)
        changes.send()
        await wait { !link.relayRefusesPairing }
        #expect(!link.relayRefusesPairing)
        #expect(!companion.owesRelay)
        companion.stop()
    }

    @Test func anIslandCommandThatFailedOnceLeavesNothingWakingOnceItIsSent() async throws {
        defer { cleanUp() }
        let link = try pairedCenter(with: phone, through: relay, store: store, clock: clock)
        let source = FakeCompanionSource([proposal("unused-gym")])
        let companion = companion(source, link: link)
        presence.start()
        defer { presence.stop() }
        presence.receive(.locked)
        await companion.publish()
        #expect(companion.island.isLive)

        // Everything is decided while the relay is out of reach: the end cannot be sent.
        source.proposals = []
        relay.goOffline()
        await companion.publish()
        #expect(companion.owesRelay)

        relay.goOffline(false)
        await companion.publish()
        #expect(!companion.owesRelay)
        #expect(!companion.isPolling)
        #expect(relay.islandCommands.last == "end 0 0")
    }

    @Test func aMacWhoseRevisionCountWasLostCatchesUpWithTheRelay() async throws {
        defer { cleanUp() }
        let link = try pairedCenter(with: phone, through: relay, store: store, clock: clock)
        let pairing = try #require(link.pairing)
        // The relay holds a snapshot numbered from a clock a day ahead of this Mac's.
        clock.advance(86_400)
        await companion(FakeCompanionSource([proposal("old")]), link: link).publish()
        let ahead = try phone.snapshot(from: relay, pairing: pairing).revision
        clock.advance(-86_400)
        UserDefaults.standard.removePersistentDomain(forName: suite)

        let fresh = companion(FakeCompanionSource([proposal("new")]), link: link)
        let first = await fresh.publish()
        let second = await fresh.publish()

        #expect(!first)
        #expect(second)
        let held = try phone.snapshot(from: relay, pairing: pairing)
        #expect(held.revision > ahead)
        #expect(try ids(held) == ["new"])
    }

    @Test func noMoreThanTwentyDecisionsAreTakenFromOneAnswer() async throws {
        defer { cleanUp() }
        let link = try pairedCenter(with: phone, through: relay, store: store, clock: clock)
        let pairing = try #require(link.pairing)
        let proposals = (0..<25).map { proposal(String(format: "p-%02d", $0)) }
        let source = FakeCompanionSource(proposals)
        let companion = companion(source, link: link)
        await companion.publish()
        // A relay that hands over more than the twenty it should.
        relay.decisionPageSize = 100
        for item in try phone.snapshot(from: relay, pairing: pairing).items {
            try await phone.send(.dismiss, on: item, pairing: pairing, through: relay, made: clock.now, clock: { [clock] in clock.now })
        }

        await companion.poll()

        #expect(source.calls.count == 20)
        #expect(relay.pairings[pairing.pairing]?.decisions.count == 5)
    }

    @Test func decisionsPastOnePageAreTakenOnTheNextAsk() async throws {
        defer { cleanUp() }
        let link = try pairedCenter(with: phone, through: relay, store: store, clock: clock)
        let pairing = try #require(link.pairing)
        let source = FakeCompanionSource((0..<25).map { proposal(String(format: "p-%02d", $0)) })
        let companion = companion(source, link: link)
        await companion.publish()
        for item in try phone.snapshot(from: relay, pairing: pairing).items {
            try await phone.send(.dismiss, on: item, pairing: pairing, through: relay, made: clock.now, clock: { [clock] in clock.now })
        }

        await companion.poll()
        #expect(source.calls.count == 20)
        await companion.poll()

        #expect(source.calls.count == 25)
        #expect(relay.pairings[pairing.pairing]?.decisions.isEmpty == true)
    }

    @Test func aMacWhoseClockIsOffIsToldSoAndIsNotTakenForUnpaired() async throws {
        defer { cleanUp() }
        let link = try pairedCenter(with: phone, through: relay, store: store, clock: clock)
        let companion = companion(FakeCompanionSource([proposal("unused-gym")]), link: link)
        relay.refuse(with: 401, word: "clock_skew")

        companion.start()
        await wait { link.relayFindsClockOff }

        #expect(link.relayFindsClockOff)
        #expect(!link.relayRefusesPairing)
        #expect(!companion.isPolling)
        #expect(link.pairing != nil)

        relay.refuse(with: nil)
        changes.send()
        await wait { !link.relayFindsClockOff }
        #expect(!link.relayFindsClockOff)
        companion.stop()
    }

    @Test func aNewPairingStartsWithNothingPublishedAndNobodyTold() async throws {
        defer { cleanUp() }
        let link = try pairedCenter(with: phone, through: relay, store: store, clock: clock)
        let companion = companion(FakeCompanionSource([proposal("unused-gym")]), link: link)
        presence.start()
        defer { presence.stop() }
        presence.receive(.locked)
        companion.start()
        await wait { companion.island.isLive }
        #expect(companion.island.told == ["unused-gym"])

        await link.unpair()
        await wait { companion.island.told.isEmpty }

        #expect(companion.island.told.isEmpty)
        #expect(!companion.island.isLive)
        #expect(!companion.isPolling)
        companion.stop()
    }

    @Test func aRelayThatCannotBeReachedLeavesDecisionsWhereTheyAre() async throws {
        defer { cleanUp() }
        let link = try pairedCenter(with: phone, through: relay, store: store, clock: clock)
        let pairing = try #require(link.pairing)
        let source = FakeCompanionSource([proposal("unused-gym")])
        let companion = companion(source, link: link)
        await companion.publish()
        let shown = try #require(try phone.snapshot(from: relay, pairing: pairing).items.first)
        try await phone.send(.dismiss, on: shown, pairing: pairing, through: relay, made: clock.now, clock: { [clock] in clock.now })

        relay.goOffline()
        await companion.poll()
        #expect(source.calls.isEmpty)

        relay.goOffline(false)
        await companion.poll()
        #expect(source.calls == [.dismiss("unused-gym")])
    }
}
