import CompanionLink
import CompanionLinkTesting
@testable import CompanionPhone
import CryptoKit
import Foundation
import Testing

@MainActor
@Suite struct PhoneSessionTests {
    private let clock = MovableClock()
    private let relay: InMemoryRelay
    private let mac: TestMac
    private let keys = TestPresenceKeys()
    private let storage = MemoryPhoneStorage()

    init() {
        let clock = clock
        relay = InMemoryRelay(clock: { clock.now })
        mac = TestMac(relay: relay, now: { clock.now })
    }

    private func session() -> PhoneSession {
        PhoneSession(
            storage: storage,
            keys: keys,
            transport: relay,
            now: { [clock] in clock.now },
            sleep: { _ in await Task.yield() }
        )
    }

    /// Lets the session's own tasks run until `condition` holds.
    private func wait(for condition: () -> Bool) async {
        for _ in 0..<20_000 where !condition() {
            await Task.yield()
        }
    }

    private func snapshot(_ proposals: [WireProposal], revision: Int64 = 1, receipts: [Snapshot.Receipt] = []) throws -> Snapshot {
        Snapshot(
            revision: revision,
            published: WireDate(clock.now),
            mode: .active,
            items: try proposals.map { try SnapshotItem($0, state: .idle) },
            signIns: [],
            receipts: receipts
        )
    }

    /// A session paired with the Mac and holding `proposals`.
    private func paired(_ proposals: [WireProposal] = [sampleProposal()]) async throws -> (PhoneSession, PhoneIdentity, String) {
        let session = session()
        let offer = try await mac.offer()
        session.pair(scanned: try offer.text, deviceName: "Sam's iPhone")
        await wait { session.stage == .awaitingMac }
        let (phone, _) = try await mac.welcome(offer)
        try await mac.confirm(offer)
        try await mac.publish(try snapshot(proposals), pairing: offer.pairing, to: phone)
        await wait { session.stage == .paired }
        return (session, phone, offer.pairing)
    }

    @Test func aScannedCodeBecomesAPairingOnceTheMacConfirmsTheSameDigits() async throws {
        let session = session()
        let offer = try await mac.offer()

        session.pair(scanned: try offer.text, deviceName: "Sam's iPhone")
        await wait { session.stage == .awaitingMac }
        #expect(storage.kept == nil)

        let (phone, macDigits) = try await mac.welcome(offer)
        await wait { session.stage != .awaitingMac }
        #expect(session.stage == .confirming(digits: macDigits))
        #expect(phone.name == "Sam's iPhone")
        #expect(storage.kept == nil)

        try await mac.confirm(offer)
        try await mac.publish(try snapshot([sampleProposal()]), pairing: offer.pairing, to: phone)
        await wait { session.stage == .paired }

        #expect(session.stage == .paired)
        #expect(session.problem == nil)
        #expect(storage.kept?.pairing == offer.pairing)
        #expect(storage.kept?.mac == mac.identity)
        #expect(session.inbox.waiting(at: clock.now).count == 1)
        #expect(storage.keptSealed == session.inbox.sealed)
        #expect(storage.keptSealed != nil)
    }

    @Test func aPairingAndItsLastViewAreStillThereAfterARelaunch() async throws {
        let (first, _, _) = try await paired()

        let relaunched = session()

        #expect(relaunched.stage == .paired)
        #expect(relaunched.inbox.snapshot == first.inbox.snapshot)
        #expect(relaunched.inbox.snapshot != nil)
    }

    @Test func textThatIsNotACodeIsRefusedBeforeAnythingIsMadeOrSent() async {
        let session = session()

        session.pair(scanned: "https://example.com", deviceName: "Sam's iPhone")
        await wait { session.stage == .unpaired && session.problem != nil }

        #expect(session.problem == .notACode)
        #expect(!keys.hasKeys)
        #expect(relay.count("POST enroll") == 0)
    }

    @Test func aCodeThatRanOutIsNotUsed() async throws {
        let session = session()
        let offer = try await mac.offer()
        clock.advance(PairingOffer.lifetime)

        session.pair(scanned: try offer.text, deviceName: "Sam's iPhone")
        await wait { session.problem != nil }

        #expect(session.problem == .codeExpired)
        #expect(relay.count("POST enroll") == 0)
        #expect(!keys.hasKeys)
    }

    @Test func aCodeTheRelayFindsExpiredIsReportedAsRunOut() async throws {
        // The relay's clock is past the offer's end while the phone's is not.
        let offer = try await mac.offer()
        let late = PhonePairingFlow(
            transport: relay,
            now: { [clock] in clock.now.addingTimeInterval(-PairingOffer.lifetime) },
            sleep: { _ in await Task.yield() }
        )
        clock.advance(PairingOffer.lifetime)

        await #expect(throws: PhoneLinkError.codeExpired) {
            try await late.enroll(scanned: try offer.text, deviceName: "Sam's iPhone", keys: keys)
        }
    }

    @Test func aPhoneWhoseClockIsOffIsToldSoWhilePairing() async throws {
        let session = session()
        let offer = try await mac.offer()
        session.pair(scanned: try offer.text, deviceName: "Sam's iPhone")
        await wait { session.stage == .awaitingMac }

        relay.refuse(with: 401, word: "clock_skew")
        await wait { session.problem != nil }

        #expect(session.problem == .clockSkew)
        #expect(session.stage == .unpaired)
    }

    @Test func cancellingWhileEnrollingShowsNoErrorAndWithdrawsTheEnrollment() async throws {
        let gate = GatedTransport(relay)
        let session = PhoneSession(
            storage: storage,
            keys: keys,
            transport: gate,
            now: { [clock] in clock.now },
            sleep: { _ in await Task.yield() }
        )
        let offer = try await mac.offer()

        gate.hold("POST enroll")
        session.pair(scanned: try offer.text, deviceName: "Sam's iPhone")
        await wait { gate.waiting("POST enroll") == 1 }
        await session.cancelPairing()
        gate.release("POST enroll")
        await wait { relay.deleted.contains(offer.pairing) }

        #expect(session.stage == .unpaired)
        #expect(session.problem == nil)
        #expect(relay.deleted == [offer.pairing])
        #expect(!keys.hasKeys)
    }

    @Test func aSecondScanIsIgnoredWhileOnePairingIsUnderWay() async throws {
        let session = session()
        let offer = try await mac.offer()
        session.pair(scanned: try offer.text, deviceName: "Sam's iPhone")
        await wait { session.stage == .awaitingMac }

        session.pair(scanned: try offer.text, deviceName: "Sam's iPhone")

        #expect(session.stage == .awaitingMac)
        #expect(relay.count("POST enroll") == 1)
        await session.cancelPairing()
    }

    @Test func aPhoneStartedWhileLockedDoesNotTakeItselfForUnpaired() async throws {
        let (first, _, _) = try await paired()
        let item = try #require(first.inbox.waiting(at: clock.now).first)
        _ = await first.send(.dismiss, from: try ReviewPin(item))
        let sentBefore = try #require(storage.keptSent)

        storage.isLocked = true
        let woken = session()
        #expect(woken.stage == .locked)
        #expect(woken.pairing == nil)

        // Nothing is offered or written while it cannot read what it kept.
        woken.pair(scanned: "anything", deviceName: "Sam's iPhone")
        await woken.refresh()
        #expect(woken.stage == .locked)
        #expect(keys.hasKeys)
        #expect(storage.keptSent == sentBefore)

        storage.isLocked = false
        woken.load()
        #expect(woken.stage == .paired)
        #expect(woken.inbox.snapshot == first.inbox.snapshot)
        #expect(woken.outbox == sentBefore)
    }

    @Test func aSecondDecisionIsNotSentWhileTheFirstWaitsOnTheMac() async throws {
        let (session, _, pairing) = try await paired()
        let pin = try ReviewPin(try #require(session.inbox.waiting(at: clock.now).first))

        let first = await session.send(.dismiss, from: pin)
        let second = await session.send(.approve(option: 0, always: false), from: pin)

        #expect(first == nil)
        #expect(second == .notOffered)
        #expect(session.isWaiting(on: "unused-gym"))
        #expect(relay.pairings[pairing]?.decisions.count == 1)
        #expect(keys.presencePrompts == 0)
    }

    @Test func aRefreshCutShortSaysNothingOfTheRelay() async throws {
        let (session, _, _) = try await paired()
        relay.goOffline()

        let refreshing = Task { await session.refresh() }
        refreshing.cancel()
        await refreshing.value

        #expect(session.problem == nil)
    }

    @Test func aSnapshotThatDoesNotOpenIsReportedAsUnreadable() async throws {
        let (session, phone, pairing) = try await paired()
        // Sealed by another Mac's key under a higher revision: it reaches the phone and does
        // not open.
        let stranger = TestDevices(seed: 40)
        let frame = try SnapshotFrame.seal(try snapshot([], revision: 9), pairing: pairing, from: stranger.macAgreement, to: phone)
        let macClient = RelayClient(base: mac.base, pairing: pairing, role: .mac, key: mac.signing, transport: relay, clock: { [clock] in clock.now })
        _ = try await macClient.putSnapshot(revision: 9, frame: frame)
        let before = session.inbox

        await session.refresh()

        #expect(session.problem == .unreadable)
        #expect(session.inbox.snapshot == before.snapshot)
    }

    @Test func aCodeAnotherPhoneUsedFirstShowsNoDigitsAndKeepsNoKeys() async throws {
        let offer = try await mac.offer()
        let other = PhoneSession(
            storage: MemoryPhoneStorage(),
            keys: TestPresenceKeys(),
            transport: relay,
            now: { [clock] in clock.now },
            sleep: { _ in await Task.yield() }
        )
        other.pair(scanned: try offer.text, deviceName: "Other phone")
        await wait { other.stage == .awaitingMac }

        let session = session()
        session.pair(scanned: try offer.text, deviceName: "Sam's iPhone")
        await wait { session.problem != nil }

        #expect(session.problem == .codeUsed)
        #expect(session.stage == .unpaired)
        #expect(!keys.hasKeys)
        // The pairing the other phone holds is left as it was.
        #expect(relay.pairings[offer.pairing] != nil)
        await other.cancelPairing()
    }

    @Test func aWelcomeWrittenForAnotherPhoneShowsNoDigits() async throws {
        let session = session()
        let offer = try await mac.offer()
        session.pair(scanned: try offer.text, deviceName: "Sam's iPhone")
        await wait { session.stage == .awaitingMac }
        // A Mac that took another phone's hello seals its welcome to that phone.
        let stranger = TestDevices(seed: 90).phone
        let frame = try PairingWelcome.seal(PairingWelcome.makeValue(), pairing: offer.pairing, from: mac.agreement, to: stranger)
        let macClient = RelayClient(base: mac.base, pairing: offer.pairing, role: .mac, key: mac.signing, transport: relay, clock: { [clock] in clock.now })
        try await macClient.putWelcome(frame)

        var sawDigits = false
        for _ in 0..<20_000 where session.problem == nil {
            if case .confirming = session.stage { sawDigits = true }
            await Task.yield()
        }

        #expect(!sawDigits)
        #expect(session.problem == .notForThisPhone)
        #expect(session.stage == .unpaired)
        #expect(storage.kept == nil)
    }

    @Test func aMacThatWithdrawsTheCodeTurnsThePhoneAway() async throws {
        let session = session()
        let offer = try await mac.offer()
        session.pair(scanned: try offer.text, deviceName: "Sam's iPhone")
        await wait { session.stage == .awaitingMac }
        _ = try await mac.welcome(offer)
        await wait { session.stage != .awaitingMac }

        try await mac.cancel(offer)
        await wait { session.stage == .unpaired }

        #expect(session.problem == .turnedAway)
        #expect(storage.kept == nil)
        #expect(!keys.hasKeys)
    }

    @Test func digitsTheMacNeverConfirmsRunOut() async throws {
        let session = session()
        let offer = try await mac.offer()
        session.pair(scanned: try offer.text, deviceName: "Sam's iPhone")
        await wait { session.stage == .awaitingMac }
        _ = try await mac.welcome(offer)
        await wait { session.stage != .awaitingMac }

        // In steps the relay's five-minute allowance for a request's time covers, so a request
        // signed before a step is still taken after it.
        for _ in 0..<13 {
            clock.advance(60)
            for _ in 0..<50 { await Task.yield() }
        }
        await wait { session.stage == .unpaired }

        #expect(session.problem == .timedOut)
        #expect(storage.kept == nil)
    }

    @Test func cancellingOnThePhoneEndsThePairingAtTheRelay() async throws {
        let session = session()
        let offer = try await mac.offer()
        session.pair(scanned: try offer.text, deviceName: "Sam's iPhone")
        await wait { session.stage == .awaitingMac }

        await session.cancelPairing()

        #expect(session.stage == .unpaired)
        #expect(session.problem == nil)
        #expect(relay.deleted == [offer.pairing])
        #expect(!keys.hasKeys)
    }

    @Test func aNewerSnapshotReplacesTheViewAndAnOlderOneDoesNot() async throws {
        let (session, phone, pairing) = try await paired([sampleProposal()])

        try await mac.publish(try snapshot([sampleProposal(), sampleProposal(id: "second")], revision: 5), pairing: pairing, to: phone)
        await session.refresh()
        #expect(session.inbox.snapshot?.revision == 5)
        #expect(session.inbox.waiting(at: clock.now).count == 2)

        // A relay handing back an earlier frame, as one hiding a change would.
        var inbox = session.inbox
        let old = try SnapshotFrame.seal(try snapshot([sampleProposal()], revision: 3), pairing: pairing, from: mac.agreement, to: phone)
        let kept = try #require(storage.kept)
        let changed = try inbox.take(.init(revision: 3, frame: old, macSeen: nil), pairing: kept)
        #expect(!changed)
        #expect(inbox.snapshot?.revision == 5)
    }

    @Test func aSnapshotFiledUnderANumberItWasNotSealedWithIsRefused() async throws {
        let (session, phone, pairing) = try await paired()
        let frame = try SnapshotFrame.seal(try snapshot([], revision: 9), pairing: pairing, from: mac.agreement, to: phone)
        var inbox = session.inbox
        let kept = try #require(storage.kept)

        #expect(throws: CompanionError.badSignature) {
            try inbox.take(.init(revision: 10, frame: frame, macSeen: nil), pairing: kept)
        }
        #expect(inbox == session.inbox)
    }

    @Test func aViewThatCannotBeRefreshedStaysAsItWas() async throws {
        let (session, _, _) = try await paired()
        let before = session.inbox
        relay.goOffline()

        await session.refresh()

        #expect(session.inbox == before)
        #expect(session.problem == .relayUnreachable)
    }

    @Test func anApprovalAsksForAFaceAndReachesTheMacNamingWhatWasShown() async throws {
        let (session, phone, pairing) = try await paired()
        let item = try #require(session.inbox.waiting(at: clock.now).first)
        let pin = try ReviewPin(item)

        let refused = await session.send(.approve(option: 1, always: false), from: pin)

        #expect(refused == nil)
        #expect(keys.presencePrompts == 1)
        let decisions = try await mac.decisions(pairing: pairing, from: phone)
        #expect(decisions.map(\.choice) == [.approve(option: 1, always: false)])
        #expect(decisions.first?.digest == item.digest)
        #expect(decisions.first?.proposal == "unused-gym")
        #expect(decisions.first?.made.date == clock.now)
        #expect(session.status(of: "unused-gym") == .waiting(since: clock.now))
    }

    @Test func aDismissalAsksForNoFace() async throws {
        let (session, phone, pairing) = try await paired()
        let pin = try ReviewPin(try #require(session.inbox.waiting(at: clock.now).first))

        let refused = await session.send(.dismiss, from: pin)

        #expect(refused == nil)
        #expect(keys.presencePrompts == 0)
        #expect(try await mac.decisions(pairing: pairing, from: phone).map(\.choice) == [.dismiss])
    }

    @Test func aDeclinedFaceSendsNothing() async throws {
        let (session, _, pairing) = try await paired()
        let pin = try ReviewPin(try #require(session.inbox.waiting(at: clock.now).first))
        keys.decline()

        let refused = await session.send(.approve(option: 0, always: false), from: pin)

        #expect(refused == .presenceDeclined)
        #expect(session.problem == nil)
        #expect(relay.pairings[pairing]?.decisions.isEmpty == true)
        #expect(session.status(of: "unused-gym") == nil)
    }

    @Test func aDecisionIsNotSentFromAScreenShowingTextTheMacHasReplaced() async throws {
        let (session, phone, pairing) = try await paired()
        let pin = try ReviewPin(try #require(session.inbox.waiting(at: clock.now).first))
        try await mac.publish(
            try snapshot([sampleProposal(title: "Cancel the gym membership today")], revision: 2),
            pairing: pairing,
            to: phone
        )
        await session.refresh()

        #expect(pin.standing(in: session.inbox, at: clock.now) == .changed)
        let refused = await session.send(.approve(option: 0, always: false), from: pin)

        #expect(refused == .notOffered)
        #expect(keys.presencePrompts == 0)
        #expect(relay.pairings[pairing]?.decisions.isEmpty == true)
    }

    @Test func aChoiceTheProposalDoesNotOfferIsNotSent() async throws {
        let (session, _, pairing) = try await paired([sampleProposal(standingOffer: nil)])
        let pin = try ReviewPin(try #require(session.inbox.waiting(at: clock.now).first))

        let refused = await session.send(.approve(option: 0, always: true), from: pin)

        #expect(refused == .notOffered)
        #expect(relay.pairings[pairing]?.decisions.isEmpty == true)
    }

    @Test func whatTheMacSaidOfADecisionShowsOnceItsReceiptArrives() async throws {
        let (session, phone, pairing) = try await paired()
        let pin = try ReviewPin(try #require(session.inbox.waiting(at: clock.now).first))
        _ = await session.send(.dismiss, from: pin)
        let decision = try #require(try await mac.decisions(pairing: pairing, from: phone).first)

        let receipt = Snapshot.Receipt(decision: decision.id, proposal: "unused-gym", outcome: .changed)
        try await mac.publish(try snapshot([sampleProposal()], revision: 2, receipts: [receipt]), pairing: pairing, to: phone)
        await session.refresh()

        #expect(session.status(of: "unused-gym") == .answered(.changed))
    }

    @Test func aDecisionTheMacNeverAnswersStopsShowingAsWaitingAfterTwelveHours() async throws {
        let (session, _, _) = try await paired()
        let pin = try ReviewPin(try #require(session.inbox.waiting(at: clock.now).first))
        _ = await session.send(.dismiss, from: pin)

        clock.advance(12 * 3600 + 1)

        #expect(session.status(of: "unused-gym") == .unanswered)
    }

    @Test func unpairingErasesEverythingOnThePhoneAndAtTheRelay() async throws {
        let (session, _, pairing) = try await paired()

        await session.unpair()

        #expect(session.stage == .unpaired)
        #expect(session.inbox.snapshot == nil)
        #expect(storage.kept == nil)
        #expect(storage.keptSealed == nil)
        #expect(storage.keptSent == nil)
        #expect(!keys.hasKeys)
        #expect(relay.deleted == [pairing])
    }

    @Test func unpairingWithTheRelayOutOfReachStillErasesThePhone() async throws {
        let (session, _, _) = try await paired()
        relay.goOffline()

        await session.unpair()

        #expect(session.stage == .unpaired)
        #expect(storage.kept == nil)
        #expect(!keys.hasKeys)
    }
}

@Suite struct PhoneInboxTests {
    private let now = Date(timeIntervalSince1970: 1_763_900_000)

    private let devices = TestDevices()

    private var pairing: PhonePairing {
        PhonePairing(
            relay: URL(string: "https://relay.example.com")!,
            pairing: testPairing,
            mac: devices.mac,
            agreementKey: devices.phoneAgreement.rawRepresentation,
            signingKey: devices.phoneSigning.rawRepresentation,
            paired: now
        )
    }

    /// An inbox that took `proposals` from the Mac, published 90 seconds before `now`.
    private func inbox(
        _ proposals: [WireProposal],
        mode: Snapshot.Mode = .active,
        macSeen: Date? = nil
    ) throws -> PhoneInbox {
        let snapshot = Snapshot(
            revision: 1,
            published: WireDate(now.addingTimeInterval(-90)),
            mode: mode,
            items: try proposals.map { try SnapshotItem($0, state: .idle) },
            signIns: [],
            receipts: []
        )
        let frame = try SnapshotFrame.seal(snapshot, pairing: testPairing, from: devices.macAgreement, to: devices.phone)
        var inbox = PhoneInbox()
        _ = try inbox.take(.init(revision: 1, frame: frame, macSeen: macSeen), pairing: pairing)
        return inbox
    }

    @Test func aProposalPastItsExpiryIsNotListed() throws {
        let inbox = try inbox([
            sampleProposal(id: "expired", expires: now.addingTimeInterval(-1)),
            sampleProposal(id: "live", expires: now.addingTimeInterval(60)),
            sampleProposal(id: "never", expires: nil),
        ])
        #expect(inbox.waiting(at: now).compactMap { try? $0.proposal().id } == ["live", "never"])
    }

    @Test func finishedProposalsAreListedButDoNotWait() throws {
        let inbox = try inbox([sampleProposal(id: "done", status: .done, result: "Drafted.")])
        #expect(inbox.waiting(at: now).isEmpty)
        #expect(inbox.items(at: now).map(\.proposal.id) == ["done"])
    }

    @Test func withProVisorOffNothingIsListed() throws {
        #expect(try inbox([sampleProposal()], mode: .off).items(at: now).isEmpty)
    }

    @Test func theMacsSilenceIsCountedFromWhenTheRelayLastHeardFromIt() throws {
        // Published 90 seconds ago, and heard from 10 seconds ago: a Mac that is awake with
        // nothing new to publish.
        #expect(try inbox([], macSeen: now.addingTimeInterval(-10)).silence(at: now) == 10)
    }

    @Test func beforeTheRelayHasSaidSilenceIsCountedFromThePublishing() throws {
        #expect(try inbox([]).silence(at: now) == 90)
        #expect(PhoneInbox().silence(at: now) == nil)
    }

    @Test func whatIsKeptOnDiskIsTheSealedFrameAndRestoresTheView() throws {
        let taken = try inbox([sampleProposal()])
        let sealed = try #require(taken.sealed)

        #expect(!String(decoding: sealed.frame, as: UTF8.self).contains("gym"))
        #expect(PhoneInbox(restoring: sealed, pairing: pairing).snapshot == taken.snapshot)
    }

    @Test func aKeptFrameThatNoLongerOpensRestoresAnEmptyView() throws {
        let sealed = try #require(try inbox([sampleProposal()]).sealed)
        let otherKeys = PhonePairing(
            relay: pairing.relay,
            pairing: testPairing,
            mac: devices.mac,
            agreementKey: TestDevices(seed: 90).phoneAgreement.rawRepresentation,
            signingKey: devices.phoneSigning.rawRepresentation,
            paired: now
        )
        #expect(PhoneInbox(restoring: sealed, pairing: otherKeys).snapshot == nil)
    }
}

@Suite struct ReviewPinTests {
    private let now = Date(timeIntervalSince1970: 1_763_900_000)

    private let devices = TestDevices()

    private func inbox(_ items: [SnapshotItem]) -> PhoneInbox {
        let pairing = PhonePairing(
            relay: URL(string: "https://relay.example.com")!,
            pairing: testPairing,
            mac: devices.mac,
            agreementKey: devices.phoneAgreement.rawRepresentation,
            signingKey: devices.phoneSigning.rawRepresentation,
            paired: now
        )
        let snapshot = Snapshot(revision: 1, published: WireDate(now), mode: .active, items: items, signIns: [], receipts: [])
        var inbox = PhoneInbox()
        let frame = try! SnapshotFrame.seal(snapshot, pairing: testPairing, from: devices.macAgreement, to: devices.phone)
        _ = try! inbox.take(.init(revision: 1, frame: frame, macSeen: nil), pairing: pairing)
        return inbox
    }

    @Test func aPinStandsWhileTheNewestViewHoldsItsBytes() throws {
        let item = try SnapshotItem(sampleProposal(), state: .idle)
        let pin = try ReviewPin(item)

        #expect(pin.standing(in: inbox([item]), at: now) == .current(.idle))
        #expect(pin.canSend(.dismiss, in: inbox([item]), at: now))
    }

    @Test func aProposalTheMacIsAlreadyCarryingOutCannotBeDecidedAgain() throws {
        let pin = try ReviewPin(try SnapshotItem(sampleProposal(), state: .idle))
        let working = inbox([try SnapshotItem(sampleProposal(), state: .working)])

        #expect(pin.standing(in: working, at: now) == .current(.working))
        #expect(!pin.canSend(.dismiss, in: working, at: now))

        let queued = inbox([try SnapshotItem(sampleProposal(), state: .queued)])
        #expect(!pin.canSend(.approve(option: 0, always: false), in: queued, at: now))
    }

    @Test func aRewrittenProposalReadsAsChangedAndARemovedOneAsGone() throws {
        let pin = try ReviewPin(try SnapshotItem(sampleProposal(), state: .idle))
        let rewritten = inbox([try SnapshotItem(sampleProposal(why: "Rewritten."), state: .idle)])

        #expect(pin.standing(in: rewritten, at: now) == .changed)
        #expect(!pin.canSend(.dismiss, in: rewritten, at: now))
        #expect(pin.standing(in: inbox([]), at: now) == .gone)
    }

    @Test func aProposalThatExpiredWhileOnScreenReadsAsGone() throws {
        let item = try SnapshotItem(sampleProposal(expires: now.addingTimeInterval(60)), state: .idle)
        let pin = try ReviewPin(item)

        #expect(pin.standing(in: inbox([item]), at: now.addingTimeInterval(61)) == .gone)
    }
}

@Suite struct ReceiptNoticeTests {
    @Test func aDecisionTheMacTookNeedsNoNotice() {
        #expect(Snapshot.Receipt.Outcome.taken.notice == nil)
    }

    @Test(arguments: [Snapshot.Receipt.Outcome.changed, .unavailable, .notSaved, .late])
    func everyRefusalSaysNothingWasRun(_ outcome: Snapshot.Receipt.Outcome) {
        #expect(outcome.notice?.hasSuffix("Nothing was run.") == true || outcome.notice?.hasSuffix("nothing was run.") == true)
    }
}

@Suite struct ReviewSelectionTests {
    private let proposal = sampleProposal()

    @Test func theOptionOnScreenIsTheOneAnApprovalSends() {
        var selection = ReviewSelection()
        selection.optionIndex = 1

        #expect(selection.option(in: proposal)?.action == "Raise this again in two weeks.")
        #expect(selection.approval(always: false, for: proposal) == .approve(option: 1, always: false))
    }

    @Test func aTypedInstructionCarriesTheOptionShownBesideIt() {
        var selection = ReviewSelection()
        selection.optionIndex = 1
        selection.isCustom = true
        selection.typed = "  Call them\n instead.\u{202E} "

        #expect(selection.instruction == "Call them instead.")
        #expect(selection.option(in: proposal)?.label == "Remind me")
        #expect(selection.approval(always: false, for: proposal) == .instruct(text: "Call them instead.", reference: 1))
    }

    @Test func theRuleIsOfferedOnlyBesideTheFirstOptionAndNeverWithTypedWords() {
        var selection = ReviewSelection()
        #expect(selection.showsOffer(for: proposal))
        #expect(selection.approval(always: true, for: proposal) == .approve(option: 0, always: true))

        selection.optionIndex = 1
        #expect(!selection.showsOffer(for: proposal))
        #expect(selection.approval(always: true, for: proposal) == nil)

        selection.optionIndex = 0
        selection.isCustom = true
        selection.typed = "Do something else."
        #expect(!selection.showsOffer(for: proposal))
        #expect(selection.approval(always: true, for: proposal) == nil)
    }

    @Test func noRuleIsOfferedWhereTheProposalOffersNone() {
        let plain = sampleProposal(standingOffer: nil)
        #expect(!ReviewSelection().showsOffer(for: plain))
        #expect(ReviewSelection().approval(always: true, for: plain) == nil)
    }

    @Test func emptyOrOverlongTypingSendsNothing() {
        var selection = ReviewSelection()
        selection.isCustom = true
        #expect(selection.approval(always: false, for: proposal) == nil)

        selection.typed = String(repeating: "a", count: 605)
        #expect(selection.instruction == nil)
        #expect(selection.overflow == 5)
        #expect(selection.approval(always: false, for: proposal) == nil)
    }

    @Test func nothingIsApprovedOnAProposalAboutProVisorItselfOrAFinishedOne() {
        #expect(ReviewSelection().approval(always: false, for: sampleProposal(kind: WireProposal.improvementKind)) == nil)
        #expect(ReviewSelection().approval(always: false, for: sampleProposal(status: .done)) == nil)
    }

    @Test func anIndexThatNamesNoOptionSendsNothing() {
        var selection = ReviewSelection()
        selection.optionIndex = 7
        #expect(selection.option(in: proposal) == nil)
        #expect(selection.approval(always: false, for: proposal) == nil)
    }
}

@Suite struct TypedTextTests {
    @Test func whatCouldDisguiseOrRedrawTheTextIsRemovedAndTheRestKept() {
        #expect(TypedText.cleaned("  Archive\u{202E} it\n\ninstead\u{1B}[2J ") == "Archive it instead[2J")
        #expect(TypedText.cleaned("Label it Family \u{1F468}\u{200D}\u{1F469}") == "Label it Family \u{1F468}\u{200D}\u{1F469}")
        #expect(TypedText.cleaned(" \n\t ") == "")
    }

    @Test func cleaningTwiceChangesNothingMore() {
        let once = TypedText.cleaned("a\tb\u{2066}c\r\nd")
        #expect(TypedText.cleaned(once) == once)
    }
}

@Suite struct PhoneOutboxTests {
    private let now = Date(timeIntervalSince1970: 1_763_900_000)

    private func decision(made: Date) -> Decision {
        Decision(id: UUID(), proposal: "unused-gym", digest: LabelledDigest(label: "t", of: Data()), choice: .dismiss, made: WireDate(made))
    }

    @Test func decisionsOlderThanADayAreForgotten() {
        var outbox = PhoneOutbox()
        outbox.record(decision(made: now.addingTimeInterval(-25 * 3600)))
        outbox.record(decision(made: now.addingTimeInterval(-3600)))

        outbox.prune(at: now)

        #expect(outbox.sent.count == 1)
        #expect(outbox.isWaiting(on: "unused-gym", receipts: [], at: now))
    }
}
