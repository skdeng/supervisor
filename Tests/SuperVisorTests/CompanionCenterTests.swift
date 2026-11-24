import CompanionLink
import CompanionLinkTesting
import CryptoKit
import Foundation
import Testing

@testable import SuperVisor

@MainActor
@Suite struct CompanionCenterTests {
    private let clock: CompanionClock
    private let relay: FakeRelay
    private let store = InMemorySecretStore()

    init() {
        let clock = CompanionClock()
        self.clock = clock
        relay = FakeRelay(adminToken: companionAdminToken, clock: { clock.now })
    }

    private func center() -> CompanionCenter {
        CompanionCenter(
            vault: CompanionVault(store: store),
            transport: relay,
            now: { [clock] in clock.now },
            sleep: { _ in await Task.yield() }
        )
    }

    private func configured() -> CompanionCenter {
        let center = center()
        center.setRelay(address: companionRelayAddress, adminToken: companionAdminToken)
        return center
    }

    /// Lets the center's own tasks run until `condition` holds.
    private func wait(for condition: () -> Bool) async {
        for _ in 0..<10_000 where !condition() {
            await Task.yield()
        }
    }

    private func code(_ center: CompanionCenter) throws -> String {
        guard case let .offering(code, _) = center.stage else {
            Issue.record("no code is on screen")
            throw CancellationError()
        }
        return code
    }

    private func isConfirming(_ center: CompanionCenter) -> Bool {
        if case .confirming = center.stage { return true }
        return false
    }

    @Test func aMacWithNoRelayOnFileAsksForOne() {
        #expect(center().stage == .needsRelay)
    }

    @Test func aUsableRelayIsKeptAndPairingBecomesPossible() {
        let center = center()

        #expect(center.setRelay(address: " https://relay.example.com/some/path ", adminToken: companionAdminToken))

        #expect(center.stage == .unpaired)
        #expect(center.relayAddress == URL(string: companionRelayAddress))
        #expect(center.problem == nil)
    }

    @Test(arguments: [
        ("http://relay.example.com", companionAdminToken),
        ("relay.example.com", companionAdminToken),
        ("https://user:pw@relay.example.com", companionAdminToken),
        (companionRelayAddress, "short"),
        (companionRelayAddress, "has a space in the token"),
    ])
    func anAddressOrTokenThatCannotBeUsedIsRefused(_ address: String, _ token: String) {
        let center = center()

        #expect(!center.setRelay(address: address, adminToken: token))

        #expect(center.stage == .needsRelay)
        #expect(center.problem == .relayAddress)
        #expect(store.accounts.isEmpty)
    }

    @Test func aPhoneThatScansTheCodeIsPairedOnceTheOwnerConfirmsTheSameDigits() async throws {
        let center = configured()
        let phone = FakePhone()

        await center.beginPairing()
        let offer = try await phone.enroll(scanning: try code(center), through: relay)
        await wait { isConfirming(center) }

        guard case let .confirming(digits, phoneName) = center.stage else {
            Issue.record("the Mac is not asking for confirmation")
            return
        }
        let onPhone = try await phone.digits(for: offer, through: relay, clock: { [clock] in clock.now })
        #expect(digits == onPhone)
        #expect(phoneName == "Sam's iPhone")
        #expect(center.pairing == nil)
        #expect(store.accounts == ["relay"])
        #expect(relay.pairings[offer.pairing]?.isActive == false)

        await center.confirmPairing()

        #expect(center.stage == .paired(phoneName: "Sam's iPhone", since: clock.now))
        #expect(relay.pairings[offer.pairing]?.isActive == true)
        let kept = try #require(center.pairing)
        #expect(kept.phone == phone.identity)
        #expect(kept.pairing == offer.pairing)
        #expect(try kept.mac == offer.mac)
        #expect(CompanionVault(store: store).pairing() == kept)
    }

    @Test func aPairingIsStillInForceAfterARelaunch() async throws {
        let first = configured()
        await first.beginPairing()
        _ = try await FakePhone().enroll(scanning: try code(first), through: relay)
        await wait { isConfirming(first) }
        await first.confirmPairing()

        let relaunched = center()

        #expect(relaunched.stage == first.stage)
        #expect(relaunched.pairing == first.pairing)
        #expect(relaunched.client() != nil)
    }

    @Test func aHelloFromSomethingThatNeverSawTheCodeEndsTheAttempt() async throws {
        let center = configured()
        await center.beginPairing()
        let shown = try #require(PairingOffer(text: try code(center)))
        let guessed = PairingOffer(
            relay: shown.relay,
            pairing: shown.pairing,
            mac: shown.mac,
            secret: Data(repeating: 9, count: 32),
            expires: shown.expires
        )
        let intruder = FakePhone()
        // Left with no enrollment token asked for: what a relay that had been taken over
        // could hand the Mac.
        relay.plantHello(
            try PairingHello.seal(intruder.identity, offer: guessed),
            phoneSigning: intruder.identity.signing,
            for: shown.pairing
        )

        await wait { center.stage == .unpaired && relay.deleted.contains(shown.pairing) }

        #expect(center.problem == .helloUnreadable)
        #expect(relay.deleted == [shown.pairing])
        #expect(center.pairing == nil)
        #expect(store.accounts == ["relay"])
    }

    @Test func aCodeNobodyScansRunsOutAndIsWithdrawn() async throws {
        let center = configured()
        await center.beginPairing()
        let offer = try #require(PairingOffer(text: try code(center)))

        clock.advance(PairingOffer.lifetime)
        await wait { center.stage == .unpaired && relay.deleted.contains(offer.pairing) }

        #expect(center.problem == .timedOut)
        #expect(relay.deleted == [offer.pairing])
    }

    @Test func digitsNobodyConfirmsRunOutAndThePhoneIsTurnedAway() async throws {
        let center = configured()
        await center.beginPairing()
        let offer = try await FakePhone().enroll(scanning: try code(center), through: relay)
        await wait { isConfirming(center) }

        clock.advance(CompanionCenter.confirmationLifetime)
        await wait { center.stage == .unpaired && relay.deleted.contains(offer.pairing) }

        #expect(center.problem == .timedOut)
        #expect(relay.deleted == [offer.pairing])
        #expect(center.pairing == nil)
    }

    @Test func cancellingWhileTheDigitsAreUpKeepsNothing() async throws {
        let center = configured()
        await center.beginPairing()
        let offer = try await FakePhone().enroll(scanning: try code(center), through: relay)
        await wait { isConfirming(center) }

        await center.cancelPairing()

        #expect(center.stage == .unpaired)
        #expect(center.problem == nil)
        #expect(relay.deleted == [offer.pairing])
        #expect(store.accounts == ["relay"])

        await center.confirmPairing()
        #expect(center.stage == .unpaired)
    }

    @Test func closingTheWindowWhileAConfirmationIsOnItsWayKeepsThePairing() async throws {
        let gate = GatedTransport(relay)
        let center = CompanionCenter(
            vault: CompanionVault(store: store),
            transport: gate,
            now: { [clock] in clock.now },
            sleep: { _ in await Task.yield() }
        )
        center.setRelay(address: companionRelayAddress, adminToken: companionAdminToken)
        await center.beginPairing()
        let offer = try await FakePhone().enroll(scanning: try code(center), through: relay)
        await wait { isConfirming(center) }

        gate.hold("POST confirm")
        let confirming = Task { await center.confirmPairing() }
        await wait { gate.waiting("POST confirm") == 1 }
        await center.cancelPairing()
        gate.release("POST confirm")
        await confirming.value

        #expect(center.stage == .paired(phoneName: "Sam's iPhone", since: clock.now))
        #expect(relay.deleted.isEmpty)
        #expect(relay.pairings[offer.pairing]?.isActive == true)
        #expect(CompanionVault(store: store).pairing() == center.pairing)
    }

    @Test func confirmingTwiceAtOnceConfirmsOnce() async throws {
        let center = configured()
        await center.beginPairing()
        _ = try await FakePhone().enroll(scanning: try code(center), through: relay)
        await wait { isConfirming(center) }

        async let first: Void = center.confirmPairing()
        async let second: Void = center.confirmPairing()
        _ = await (first, second)

        #expect(relay.count("POST confirm") == 1)
        #expect(center.pairing != nil)
        #expect(CompanionVault(store: store).pairing() == center.pairing)
    }

    @Test func cancellingBeforeTheRelayHasRegisteredTheOfferShowsNoCodeAndWithdrawsIt() async throws {
        let gate = GatedTransport(relay)
        let center = CompanionCenter(
            vault: CompanionVault(store: store),
            transport: gate,
            now: { [clock] in clock.now },
            sleep: { _ in await Task.yield() }
        )
        center.setRelay(address: companionRelayAddress, adminToken: companionAdminToken)

        gate.hold("POST pairings")
        let beginning = Task { await center.beginPairing() }
        await wait { gate.waiting("POST pairings") == 1 }
        await center.cancelPairing()
        gate.release("POST pairings")
        await beginning.value
        await wait { !relay.deleted.isEmpty }

        #expect(center.stage == .unpaired)
        #expect(relay.pairings.isEmpty)
        #expect(relay.deleted.count == 1)
    }

    @Test func aSecondOfferIsNotBegunWhileOneIsBeingRegistered() async throws {
        let gate = GatedTransport(relay)
        let center = CompanionCenter(
            vault: CompanionVault(store: store),
            transport: gate,
            now: { [clock] in clock.now },
            sleep: { _ in await Task.yield() }
        )
        center.setRelay(address: companionRelayAddress, adminToken: companionAdminToken)

        gate.hold("POST pairings")
        let first = Task { await center.beginPairing() }
        await wait { gate.waiting("POST pairings") == 1 }
        await center.beginPairing()
        gate.release("POST pairings")
        await first.value

        #expect(relay.count("POST pairings") == 1)
        #expect(relay.pairings.count == 1)
    }

    @Test func aRelayThatStopsKnowingThePairingIsToldToTheOwnerAndTheKeysAreKept() async throws {
        let center = configured()
        await center.beginPairing()
        _ = try await FakePhone().enroll(scanning: try code(center), through: relay)
        await wait { isConfirming(center) }
        await center.confirmPairing()
        let pairing = try #require(center.pairing)

        center.noteRelayAnswer(RelayError.unreachable, for: pairing)
        #expect(!center.relayRefusesPairing)

        center.noteRelayAnswer(RelayError.refused(status: 401, code: "unauthorized"), for: pairing)
        #expect(center.relayRefusesPairing)
        #expect(center.pairing == pairing)
        #expect(CompanionVault(store: store).pairing() == pairing)

        center.noteRelayAnswer(nil, for: pairing)
        #expect(!center.relayRefusesPairing)

        center.noteRelayAnswer(RelayError.refused(status: 401, code: "clock_skew"), for: pairing)
        #expect(center.relayFindsClockOff)
        #expect(!center.relayRefusesPairing)
        #expect(center.relayTurnsMacAway)

        center.noteRelayAnswer(nil, for: pairing)
        #expect(!center.relayTurnsMacAway)
    }

    @Test func unpairingFromARelayThatNoLongerKnowsThePairingLeavesNoWarning() async throws {
        let center = configured()
        await center.beginPairing()
        _ = try await FakePhone().enroll(scanning: try code(center), through: relay)
        await wait { isConfirming(center) }
        await center.confirmPairing()
        relay.refuse(with: 401)

        await center.unpair()

        #expect(center.stage == .unpaired)
        #expect(center.problem == nil)
        #expect(store.accounts == ["relay"])
    }

    @Test func aRelayThatRefusesTheOfferShowsNoCode() async {
        let center = configured()
        relay.refuse(with: 401)

        await center.beginPairing()

        #expect(center.stage == .unpaired)
        #expect(center.problem == .relayRefused)
    }

    @Test func aRelayThatCannotBeReachedShowsNoCode() async {
        let center = configured()
        relay.goOffline()

        await center.beginPairing()

        #expect(center.stage == .unpaired)
        #expect(center.problem == .relayUnreachable)
    }

    @Test func aConfirmationTheRelayDoesNotTakeLeavesNoPairingBehind() async throws {
        let center = configured()
        await center.beginPairing()
        _ = try await FakePhone().enroll(scanning: try code(center), through: relay)
        await wait { isConfirming(center) }
        relay.refuse(with: 409)

        await center.confirmPairing()

        #expect(center.stage == .unpaired)
        #expect(center.problem == .relayRefused)
        #expect(center.pairing == nil)
        #expect(store.accounts == ["relay"])
    }

    @Test func unpairingDiscardsTheKeysAndDeletesThePairingAtTheRelay() async throws {
        let center = configured()
        await center.beginPairing()
        let offer = try await FakePhone().enroll(scanning: try code(center), through: relay)
        await wait { isConfirming(center) }
        await center.confirmPairing()

        await center.unpair()

        #expect(center.stage == .unpaired)
        #expect(center.pairing == nil)
        #expect(center.problem == nil)
        #expect(relay.deleted == [offer.pairing])
        #expect(store.accounts == ["relay"])
    }

    @Test func unpairingWithTheRelayOutOfReachStillDiscardsTheKeys() async throws {
        let center = configured()
        await center.beginPairing()
        _ = try await FakePhone().enroll(scanning: try code(center), through: relay)
        await wait { isConfirming(center) }
        await center.confirmPairing()
        relay.goOffline()

        await center.unpair()

        #expect(center.stage == .unpaired)
        #expect(center.pairing == nil)
        #expect(center.problem == .phoneNotTold)
        #expect(store.accounts == ["relay"])
    }
}

@Suite struct CompanionVaultTests {
    private func pairing(relay: String = companionRelayAddress, pairing: String = "Zm9vYmFyYmF6cXV4MTIzNA") -> CompanionPairing {
        let phone = FakePhone()
        return CompanionPairing(
            relay: URL(string: relay)!,
            pairing: pairing,
            agreementKey: Curve25519.KeyAgreement.PrivateKey().rawRepresentation,
            signingKey: Curve25519.Signing.PrivateKey().rawRepresentation,
            phone: phone.identity,
            paired: Date(timeIntervalSince1970: 1_763_900_000)
        )
    }

    @Test func aSavedPairingReadsBack() throws {
        let vault = CompanionVault(store: InMemorySecretStore())
        let saved = pairing()

        try vault.save(saved)

        #expect(vault.pairing() == saved)
    }

    @Test(arguments: ["http://relay.example.com", "https://user:pw@relay.example.com"])
    func aStoredPairingNamingARelayThisAppWouldNotUseReadsAsAbsent(_ relay: String) throws {
        let vault = CompanionVault(store: InMemorySecretStore())
        try vault.save(pairing(relay: relay))
        #expect(vault.pairing() == nil)
    }

    @Test func aStoredPairingWithAnIDOfTheWrongShapeReadsAsAbsent() throws {
        let vault = CompanionVault(store: InMemorySecretStore())
        try vault.save(pairing(pairing: "../other"))
        #expect(vault.pairing() == nil)
    }

    @Test func anItemTooLargeOrNotAPairingReadsAsAbsent() throws {
        let store = InMemorySecretStore()
        let vault = CompanionVault(store: store)

        try store.write(Data("not json".utf8), account: "pairing")
        #expect(vault.pairing() == nil)

        try store.write(Data(repeating: UInt8(ascii: " "), count: CompanionVault.maximumItemBytes + 1), account: "pairing")
        #expect(vault.pairing() == nil)
    }

    @Test func aStoredRelayThatWasNotTypedInReadsAsAbsent() throws {
        let store = InMemorySecretStore()
        try store.write(
            Data(#"{"address":"http://relay.example.com","adminToken":"admin-token-0123456789"}"#.utf8),
            account: "relay"
        )
        #expect(CompanionVault(store: store).relay() == nil)
    }

    @Test func noTextualFormShowsAKeyOrTheToken() throws {
        let saved = pairing()
        let relay = try #require(CompanionRelay(address: companionRelayAddress, adminToken: companionAdminToken))
        var dumped = ""
        dump(saved, to: &dumped)
        dump(relay, to: &dumped)

        #expect("\(saved)" == "CompanionPairing(redacted)")
        #expect(String(reflecting: relay) == "CompanionRelay(redacted)")
        #expect(!dumped.contains(companionAdminToken))
        #expect(!dumped.contains("agreementKey"))
    }
}
