import CompanionLink
import Foundation
import Testing

@Suite struct WireDateTests {
    @Test func aDateWithAFractionComesBackBitForBit() throws {
        let date = Date(timeIntervalSinceReferenceDate: 785_000_000.123_456_789)
        let decoded = try Canonical.decode(WireDate.self, from: try Canonical.encode(WireDate(date)))
        #expect(decoded.date.timeIntervalSinceReferenceDate.bitPattern == date.timeIntervalSinceReferenceDate.bitPattern)
    }

    @Test func theWireFormIsSixteenHexDigits() throws {
        let encoded = String(decoding: try Canonical.encode(WireDate(Date(timeIntervalSinceReferenceDate: 0))), as: UTF8.self)
        #expect(encoded == "\"0000000000000000\"")
    }

    @Test(arguments: [
        "\"0\"",
        "\"00000000000000000\"",
        "\"zzzzzzzzzzzzzzzz\"",
        "12",
        "\"+00000000000000a\"",
        "\"-000000000000000\"",
        "\"000000000000000A\"",
        // Not a number, and infinity.
        "\"7ff8000000000000\"",
        "\"7ff0000000000000\"",
    ])
    func anythingElseIsRefused(_ json: String) {
        #expect(throws: (any Error).self) {
            try Canonical.decode(WireDate.self, from: Data(json.utf8))
        }
    }
}

@Suite struct ProposalDigestTests {
    @Test func theSameProposalEncodesToTheSameBytes() throws {
        #expect(try Canonical.encode(sampleProposal()) == Canonical.encode(sampleProposal()))
    }

    @Test func anItemDecodesToTheProposalItWasMadeFrom() throws {
        let item = try SnapshotItem(sampleProposal(), state: .queued)
        #expect(try item.proposal() == sampleProposal())
        #expect(item.digest == SnapshotItem.digest(of: item.encoded))
    }

    /// One variant per field of `WireProposal`, each differing from the sample in that field
    /// alone.
    static let variants: [(field: String, proposal: WireProposal)] = [
        ("id", sampleProposal(id: "other")),
        ("title", sampleProposal(title: "Cancel the gym membership.")),
        ("why", sampleProposal(why: nil)),
        ("options.label", sampleProposal(options: [
            .init(label: "Draft it", action: "Draft a cancellation email to the gym."),
            .init(label: "Remind me", action: "Raise this again in two weeks.")
        ])),
        ("options.action", sampleProposal(options: [
            .init(label: "Draft the email", action: "Send a cancellation email to the gym."),
            .init(label: "Remind me", action: "Raise this again in two weeks.")
        ])),
        ("options.order", sampleProposal(options: [
            .init(label: "Remind me", action: "Raise this again in two weeks."),
            .init(label: "Draft the email", action: "Draft a cancellation email to the gym.")
        ])),
        ("kind", sampleProposal(kind: "improve")),
        ("created", sampleProposal(created: Date(timeIntervalSince1970: 1_763_900_000.125).addingTimeInterval(0.000_001))),
        ("expires", sampleProposal(expires: nil)),
        ("status", sampleProposal(status: .failed)),
        ("result", sampleProposal(result: "The agent reached its spending limit before finishing.")),
        ("isCleared", sampleProposal(isCleared: true)),
        ("standingOffer.condition", sampleProposal(standingOffer: .init(condition: "always", action: "draft the cancellation", basis: "approved 3 of 3"))),
        ("standingOffer.action", sampleProposal(standingOffer: .init(condition: "when a gym bills an unused membership", action: "trash it", basis: "approved 3 of 3"))),
        ("standingOffer.basis", sampleProposal(standingOffer: .init(condition: "when a gym bills an unused membership", action: "draft the cancellation", basis: nil))),
        ("standingOffer", sampleProposal(standingOffer: nil)),
        ("under", sampleProposal(under: "s-0a1b2c3d")),
        ("isAutomatic", sampleProposal(isAutomatic: true)),
        ("decided", sampleProposal(decided: Date(timeIntervalSince1970: 1_763_950_000))),
        ("choice.option", sampleProposal(choice: .option(1))),
        ("choice.instruction", sampleProposal(choice: .instruction("Call them instead."))),
        ("site", sampleProposal(site: "gym.example.com")),
        ("handedOff", sampleProposal(handedOff: Date(timeIntervalSince1970: 1_763_960_000)))
    ]

    @Test(arguments: variants.map(\.field))
    func aChangeToAnyFieldChangesTheDigest(_ field: String) throws {
        let variant = try #require(Self.variants.first { $0.field == field }).proposal
        let original = try SnapshotItem(sampleProposal(), state: .idle)
        let changed = try SnapshotItem(variant, state: .idle)
        #expect(changed.digest != original.digest)
    }

    @Test func everyStoredFieldHasAVariant() {
        let fields = Set(Mirror(reflecting: sampleProposal()).children.compactMap(\.label))
        let covered = Set(Self.variants.map { String($0.field.split(separator: ".")[0]) })
        #expect(fields == covered)
    }

    @Test func whatTheMacIsDoingWithItStaysOutOfTheDigest() throws {
        let idle = try SnapshotItem(sampleProposal(), state: .idle)
        let working = try SnapshotItem(sampleProposal(), state: .working)
        #expect(idle.digest == working.digest)
    }

    @Test func aDigestMadeUnderOneLabelDiffersFromOneMadeUnderAnother() {
        let bytes = Data("same bytes".utf8)
        #expect(LabelledDigest(label: "one", of: bytes) != LabelledDigest(label: "two", of: bytes))
    }

    @Test func aDigestOfTheWrongLengthIsRefused() {
        let short = Data("\"\(Data(repeating: 1, count: 31).base64EncodedString())\"".utf8)
        #expect(throws: (any Error).self) {
            try Canonical.decode(LabelledDigest.self, from: short)
        }
    }
}
