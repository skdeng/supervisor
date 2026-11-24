import CompanionLink
import CryptoKit
import Foundation
import Testing

@testable import SuperVisor

private let now = Date(timeIntervalSince1970: 1_763_900_000)

private func proposal(
    _ id: String,
    status: Proposal.Status = .proposed,
    created: TimeInterval = 0,
    expires: Date? = nil,
    why: String? = nil,
    isCleared: Bool = false
) -> Proposal {
    Proposal(
        id: id,
        title: "Title of \(id)",
        why: why,
        options: [ProposalOption(label: "Suggested", action: "Do \(id).")],
        kind: nil,
        created: now.addingTimeInterval(created),
        expires: expires,
        status: status,
        result: status == .done ? "Done." : nil,
        isCleared: isCleared,
        standingOffer: nil
    )
}

private func build(
    _ proposals: [Proposal],
    isActive: Bool = true,
    actingID: String? = nil,
    queuedIDs: [String] = [],
    signIns: [SignInDemand.Item] = [],
    receipts: [Snapshot.Receipt] = [],
    revision: Int64 = 7
) -> CompanionSnapshotBuilder.Built {
    CompanionSnapshotBuilder.build(
        revision: revision,
        now: now,
        isActive: isActive,
        proposals: proposals,
        actingID: actingID,
        queuedIDs: queuedIDs,
        signIns: signIns,
        receipts: receipts
    )
}

private func ids(_ built: CompanionSnapshotBuilder.Built) throws -> [String] {
    try built.snapshot.items.map { try $0.proposal().id }
}

@Suite struct CompanionSnapshotBuilderTests {
    @Test func openProposalsLeadThenFinishedOnesStillShowingAResult() throws {
        let built = build([
            proposal("finished", status: .done, created: -10),
            proposal("older-open", created: -20),
            proposal("newer-open", created: -5),
            proposal("cleared", status: .done, isCleared: true),
            proposal("dismissed", status: .dismissed),
            proposal("expired", expires: now.addingTimeInterval(-1)),
        ])

        #expect(try ids(built) == ["newer-open", "older-open", "finished"])
        #expect(built.dropped == 0)
        #expect(built.snapshot.mode == .active)
        #expect(built.snapshot.revision == 7)
        #expect(built.snapshot.published.date == now)
    }

    @Test func eachItemIsTheProposalsOwnEncodingWithWhatTheMacIsDoing() throws {
        let working = proposal("working")
        let queued = proposal("queued", created: -1)
        let idle = proposal("idle", created: -2)

        let built = build([working, queued, idle], actingID: "working", queuedIDs: ["queued"])

        #expect(built.snapshot.items.map(\.state) == [.working, .queued, .idle])
        #expect(built.snapshot.items.map(\.encoded) == [
            try working.companionEncoding(),
            try queued.companionEncoding(),
            try idle.companionEncoding(),
        ])
    }

    @Test func onlyTheNewestTwentyFinishedProposalsAreCarried() throws {
        let finished = (0..<25).map { proposal("f-\($0)", status: .done, created: TimeInterval(-$0)) }
        let built = build(finished + [proposal("open")])

        #expect(built.snapshot.items.count == 21)
        #expect(try ids(built).first == "open")
        #expect(try ids(built).last == "f-19")
        #expect(built.dropped == 5)
    }

    @Test func whenRowsDoNotFitFinishedOnesAreLeftOutBeforeOpenOnes() throws {
        // Ids of one width, so every open proposal encodes to the same size and the count
        // that exactly fills the budget can be worked out.
        let filler = String(repeating: "x", count: 400)
        func open(_ index: Int) -> Proposal {
            proposal(String(format: "open-%04d", index), created: TimeInterval(-index), why: filler)
        }
        let each = try open(0).companionEncoding().count
        let count = CompanionSnapshotBuilder.itemBytes / each
        let finished = (0..<3).map { proposal("done-\($0)", status: .done, created: TimeInterval(-$0), why: filler) }
        try #require(CompanionSnapshotBuilder.itemBytes - count * each < (try finished[0].companionEncoding().count))

        let built = build((0..<count).map(open) + finished)

        #expect(built.snapshot.items.count == count)
        #expect(built.dropped == 3)
        #expect(try ids(built).allSatisfy { $0.hasPrefix("open-") })
    }

    @Test func whenOpenRowsAloneDoNotFitTheOldestAreLeftOut() throws {
        let filler = String(repeating: "x", count: 400)
        func open(_ index: Int) -> Proposal {
            proposal(String(format: "open-%04d", index), created: TimeInterval(-index), why: filler)
        }
        let count = CompanionSnapshotBuilder.itemBytes / (try open(0).companionEncoding().count)

        let built = build((0..<(count + 4)).map(open))

        #expect(built.dropped == 4)
        #expect(try ids(built).last == String(format: "open-%04d", count - 1))
    }

    @Test func theLargestSnapshotTheBuilderMakesSeals() throws {
        let filler = String(repeating: "x", count: 400)
        let many = (0..<3000).map { proposal("p-\($0)", created: TimeInterval(-$0), why: filler) }
        let receipts = (0..<CompanionLimits.receipts).map { _ in
            Snapshot.Receipt(decision: UUID(), proposal: String(repeating: "p", count: 64), outcome: .unavailable)
        }
        let signIns = (0..<30).map { index in
            SignInDemand.Item(
                host: "site-\(index).example.com",
                displayName: String(repeating: "n", count: 60),
                kind: .signedOut(keepsSession: true),
                proposalID: nil
            )
        }
        let built = build(many, signIns: signIns, receipts: receipts)
        try #require(built.dropped > 0)

        let mac = Curve25519Keys()
        let frame = try SnapshotFrame.seal(
            built.snapshot,
            pairing: "Zm9vYmFyYmF6cXV4MTIzNA",
            from: mac.agreement,
            to: mac.phone
        )
        #expect(frame.count <= CompanionLimits.sealedSnapshotBytes)
        #expect(built.snapshot.signIns.count == CompanionSnapshotBuilder.maximumSignIns)
    }

    @Test func signInsAreNamedAsTheNotchNamesThem() {
        let item = SignInDemand.Item(
            host: "bank.example.com",
            displayName: "Bank",
            kind: .signedOut(keepsSession: true),
            proposalID: nil
        )
        #expect(build([], signIns: [item]).snapshot.signIns == [.init(host: "bank.example.com", name: "Bank")])
    }

    @Test func withProVisorOffNothingIsShownButReceipts() {
        let receipt = Snapshot.Receipt(decision: UUID(), proposal: "p", outcome: .unavailable)
        let item = SignInDemand.Item(host: "bank.example.com", displayName: "Bank", kind: .signedOut(keepsSession: true), proposalID: nil)

        let built = build([proposal("open")], isActive: false, signIns: [item], receipts: [receipt])

        #expect(built.snapshot.mode == .off)
        #expect(built.snapshot.items.isEmpty)
        #expect(built.snapshot.signIns.isEmpty)
        #expect(built.snapshot.receipts == [receipt])
        #expect(!CompanionSnapshotBuilder.awaitsDecisions(built.snapshot))
    }

    @Test func decisionsAreAwaitedOnlyWhileSomethingIsShown() {
        #expect(CompanionSnapshotBuilder.awaitsDecisions(build([proposal("open")]).snapshot))
        #expect(CompanionSnapshotBuilder.awaitsDecisions(build([proposal("done", status: .done)]).snapshot))
        #expect(!CompanionSnapshotBuilder.awaitsDecisions(build([]).snapshot))
    }

    @Test func theFingerprintIgnoresWhenAndUnderWhichRevisionItWasPublished() {
        let first = build([proposal("open")], revision: 1).snapshot
        let later = CompanionSnapshotBuilder.build(
            revision: 2,
            now: now.addingTimeInterval(60),
            isActive: true,
            proposals: [proposal("open")],
            actingID: nil,
            queuedIDs: [],
            signIns: [],
            receipts: []
        ).snapshot
        #expect(CompanionSnapshotBuilder.fingerprint(of: first) == CompanionSnapshotBuilder.fingerprint(of: later))
    }

    @Test func theFingerprintChangesWithAnythingThePhoneWouldShowDifferently() {
        let base = CompanionSnapshotBuilder.fingerprint(of: build([proposal("open")]).snapshot)
        let receipt = Snapshot.Receipt(decision: UUID(), proposal: "open", outcome: .taken)

        #expect(CompanionSnapshotBuilder.fingerprint(of: build([proposal("open")], actingID: "open").snapshot) != base)
        #expect(CompanionSnapshotBuilder.fingerprint(of: build([proposal("open", why: "Because.")]).snapshot) != base)
        #expect(CompanionSnapshotBuilder.fingerprint(of: build([proposal("open")], receipts: [receipt]).snapshot) != base)
        #expect(CompanionSnapshotBuilder.fingerprint(of: build([proposal("open")], isActive: false).snapshot) != base)
    }
}

/// A Mac agreement key and a phone identity to seal a snapshot between.
private struct Curve25519Keys {
    let agreement = Curve25519.KeyAgreement.PrivateKey()

    var phone: PhoneIdentity {
        PhoneIdentity(
            agreement: Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation,
            signing: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation,
            approval: P256.Signing.PrivateKey().publicKey.x963Representation,
            dismissal: P256.Signing.PrivateKey().publicKey.x963Representation,
            name: "Test iPhone"
        )
    }
}

@Suite struct CompanionPollScheduleTests {
    @Test func theMacAsksOnceAMinuteWhileThePhoneAppIsClosed() {
        #expect(CompanionPollSchedule.delay(phoneSeen: nil, failures: 0, now: now) == 60)
        #expect(CompanionPollSchedule.delay(phoneSeen: now.addingTimeInterval(-121), failures: 0, now: now) == 60)
    }

    @Test func itAsksEveryFewSecondsForTwoMinutesAfterThePhoneFetches() {
        #expect(CompanionPollSchedule.delay(phoneSeen: now.addingTimeInterval(-1), failures: 0, now: now) == 3)
        #expect(CompanionPollSchedule.delay(phoneSeen: now.addingTimeInterval(-120), failures: 0, now: now) == 3)
    }

    @Test func aFetchTheRelaysClockPutsSlightlyAheadStillCounts() {
        #expect(CompanionPollSchedule.delay(phoneSeen: now.addingTimeInterval(30), failures: 0, now: now) == 3)
        #expect(CompanionPollSchedule.delay(phoneSeen: now.addingTimeInterval(3600), failures: 0, now: now) == 60)
    }

    @Test(arguments: [(1, 60.0), (2, 120.0), (3, 240.0), (4, 480.0), (5, 900.0), (50, 900.0)])
    func eachUnansweredAskDoublesTheWaitUpToAQuarterHour(_ failures: Int, _ expected: TimeInterval) {
        let recentlySeen = now.addingTimeInterval(-1)
        #expect(CompanionPollSchedule.delay(phoneSeen: recentlySeen, failures: failures, now: now) == expected)
    }
}

@Suite struct CompanionAttentionCapTests {
    @Test func quickAsksStopAfterTenMinutesEvenWhileTheRelaySaysThePhoneIsOpen() {
        let since = now.addingTimeInterval(-10 * 60)
        #expect(CompanionPollSchedule.delay(phoneSeen: now, failures: 0, attentiveSince: since, now: now) == 60)
        #expect(CompanionPollSchedule.delay(phoneSeen: now, failures: 0, attentiveSince: since.addingTimeInterval(1), now: now) == 3)
    }
}

@MainActor
@Suite struct CompanionSettingsRowTests {
    @Test func theRowSaysWhereThePairingStands() {
        #expect(ProVisorSettingsView.companionSummary(.needsRelay) == "Not set up")
        #expect(ProVisorSettingsView.companionSummary(.unpaired) == "Not paired")
        #expect(ProVisorSettingsView.companionSummary(.offering(code: "x", expires: now)) == "Pairing")
        #expect(ProVisorSettingsView.companionSummary(.paired(phoneName: "Sam's iPhone", since: now)) == "Paired with Sam's iPhone")
        #expect(ProVisorSettingsView.companionButton(.needsRelay) == "Set Up…")
        #expect(ProVisorSettingsView.companionButton(.paired(phoneName: "x", since: now)) == "Manage…")
    }

    @Test func aRelayTurningTheMacAwayIsSaidInPlaceOfTheSummary() {
        #expect(ProVisorSettingsView.companionNotice(refusesPairing: false, clockOff: false) == nil)
        #expect(ProVisorSettingsView.companionNotice(refusesPairing: true, clockOff: false) == "The relay no longer knows this pairing")
        #expect(ProVisorSettingsView.companionNotice(refusesPairing: false, clockOff: true) == "This Mac's clock is off")
    }
}
