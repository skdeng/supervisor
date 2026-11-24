import CompanionLink
import Foundation
import Testing

@testable import SuperVisor

private let created = Date(timeIntervalSince1970: 1_763_900_000.125)

private func proposal(
    id: String = "unused-gym",
    title: String = "Cancel the gym membership",
    why: String? = "No visit since March.",
    options: [ProposalOption] = [
        ProposalOption(label: "Draft the email", action: "Draft a cancellation email to the gym."),
        ProposalOption(label: "Remind me", action: "Raise this again in two weeks."),
    ],
    kind: String? = "subscription",
    created: Date = created,
    expires: Date? = Date(timeIntervalSince1970: 1_764_500_000),
    status: Proposal.Status = .proposed,
    result: String? = nil,
    isCleared: Bool = false,
    standingOffer: StandingOffer? = StandingOffer(
        condition: "when a gym bills an unused membership",
        action: "draft the cancellation",
        basis: "approved 3 of 3"
    ),
    under: String? = nil,
    isAutomatic: Bool = false,
    decided: Date? = nil,
    choice: ProposalChoice? = nil,
    site: String? = nil,
    handedOff: Date? = nil
) -> Proposal {
    Proposal(
        id: id,
        title: title,
        why: why,
        options: options,
        kind: kind,
        created: created,
        expires: expires,
        status: status,
        result: result,
        isCleared: isCleared,
        standingOffer: standingOffer,
        under: under,
        isAutomatic: isAutomatic,
        decided: decided,
        choice: choice,
        site: site,
        handedOff: handedOff
    )
}

private func digest(_ proposal: Proposal) throws -> LabelledDigest {
    SnapshotItem.digest(of: try proposal.companionEncoding())
}

/// Proposals that each differ from `proposal()` in one stored field, named by that field's
/// label and, after a dot, the part of it that differs.
private let variants: [(field: String, proposal: Proposal)] = [
    ("id", proposal(id: "other")),
    ("title", proposal(title: "Cancel the gym membership.")),
    ("why", proposal(why: nil)),
    ("options.label", proposal(options: [
        ProposalOption(label: "Draft it", action: "Draft a cancellation email to the gym."),
        ProposalOption(label: "Remind me", action: "Raise this again in two weeks."),
    ])),
    ("options.action", proposal(options: [
        ProposalOption(label: "Draft the email", action: "Send a cancellation email to the gym."),
        ProposalOption(label: "Remind me", action: "Raise this again in two weeks."),
    ])),
    ("options.order", proposal(options: [
        ProposalOption(label: "Remind me", action: "Raise this again in two weeks."),
        ProposalOption(label: "Draft the email", action: "Draft a cancellation email to the gym."),
    ])),
    ("kind", proposal(kind: Proposal.improvementKind)),
    ("created.lastBit", proposal(created: Date(
        timeIntervalSinceReferenceDate: Double(bitPattern: created.timeIntervalSinceReferenceDate.bitPattern + 1)
    ))),
    ("expires", proposal(expires: nil)),
    ("status.failed", proposal(status: .failed)),
    ("status.done", proposal(status: .done)),
    ("status.dismissed", proposal(status: .dismissed)),
    ("status.withdrawn", proposal(status: .withdrawn)),
    ("result", proposal(result: "The agent reached its spending limit before finishing.")),
    ("isCleared", proposal(isCleared: true)),
    ("standingOffer.condition", proposal(standingOffer: StandingOffer(
        condition: "always", action: "draft the cancellation", basis: "approved 3 of 3"
    ))),
    ("standingOffer.action", proposal(standingOffer: StandingOffer(
        condition: "when a gym bills an unused membership", action: "trash it", basis: "approved 3 of 3"
    ))),
    ("standingOffer.basis", proposal(standingOffer: StandingOffer(
        condition: "when a gym bills an unused membership", action: "draft the cancellation", basis: nil
    ))),
    ("standingOffer.absent", proposal(standingOffer: nil)),
    ("under", proposal(under: "s-0a1b2c3d")),
    ("isAutomatic", proposal(isAutomatic: true)),
    ("decided", proposal(decided: Date(timeIntervalSince1970: 1_763_950_000))),
    ("choice.option", proposal(choice: .option(1))),
    ("choice.instruction", proposal(choice: .instruction("Call them instead."))),
    ("site", proposal(site: "gym.example.com")),
    ("handedOff", proposal(handedOff: Date(timeIntervalSince1970: 1_763_960_000))),
]

@Suite struct CompanionProposalTests {
    @Test func everyStoredFieldOfAProposalHasAVariant() {
        let stored = Set(Mirror(reflecting: proposal()).children.compactMap(\.label))
        let covered = Set(variants.map { String($0.field.split(separator: ".")[0]) })
        #expect(stored == covered)
    }

    @Test(arguments: variants.map(\.field))
    func aProposalTheMacTellsApartHasAnotherDigest(_ field: String) throws {
        let variant = try #require(variants.first { $0.field == field }).proposal
        #expect(variant != proposal())
        #expect(try digest(variant) != digest(proposal()))
    }

    /// `Proposal.wire` copies an option and an offer part by part, so a part added to either
    /// needs a variant of its own before the digest can be shown to cover it.
    @Test func everyPartOfAnOptionAndAnOfferHasAVariant() throws {
        func parts(of field: String) -> Set<String> {
            Set(variants.compactMap { variant in
                let names = variant.field.split(separator: ".")
                return names.count == 2 && names[0] == field ? String(names[1]) : nil
            })
        }
        let option = Set(Mirror(reflecting: proposal().options[0]).children.compactMap(\.label))
        let offer = Set(Mirror(reflecting: try #require(proposal().standingOffer)).children.compactMap(\.label))

        #expect(option.isSubset(of: parts(of: "options")))
        #expect(offer.isSubset(of: parts(of: "standingOffer")))
    }

    @Test func aRecordedChoiceOfAnotherOptionHasAnotherDigest() throws {
        #expect(try digest(proposal(choice: .option(0))) != digest(proposal(choice: .option(1))))
        #expect(try digest(proposal(choice: .instruction("a"))) != digest(proposal(choice: .instruction("b"))))
    }

    @Test func equalProposalsShareADigest() throws {
        #expect(try digest(proposal()) == digest(proposal()))
    }

    @Test func thePhoneReadsBackWhatTheMacHolds() throws {
        let held = proposal(
            status: .done,
            result: "Drafted.",
            decided: Date(timeIntervalSince1970: 1_763_950_000.5),
            choice: .instruction("Call them instead."),
            site: "gym.example.com"
        )
        let read = try Canonical.decode(WireProposal.self, from: held.companionEncoding())

        #expect(read.id == held.id)
        #expect(read.title == held.title)
        #expect(read.why == held.why)
        #expect(read.options.map(\.label) == held.options.map(\.label))
        #expect(read.options.map(\.action) == held.options.map(\.action))
        #expect(read.status == .done)
        #expect(read.result == "Drafted.")
        #expect(read.created.date == held.created)
        #expect(read.decided?.date == held.decided)
        #expect(read.choice == .instruction("Call them instead."))
        #expect(read.standingOffer?.condition == held.standingOffer?.condition)
        #expect(read.site == "gym.example.com")
        #expect(!read.isImprovement)
        #expect(!read.isOpen)
    }

    @Test func theImprovementKindIsTheSameWordOnBothEnds() {
        #expect(WireProposal.improvementKind == Proposal.improvementKind)
    }
}

@Suite struct SnapshotRevisionTests {
    @Test func aRevisionIsTheClockInMilliseconds() {
        let now = Date(timeIntervalSince1970: 1_763_900_000.5)
        #expect(SnapshotRevision.next(after: 0, now: now) == 1_763_900_000_500)
    }

    @Test func aClockThatHasNotMovedOnStillGivesAHigherRevision() {
        let now = Date(timeIntervalSince1970: 1_763_900_000)
        #expect(SnapshotRevision.next(after: 1_763_900_000_000, now: now) == 1_763_900_000_001)
    }

    @Test func aClockSetBackNeverLowersTheRevision() {
        let earlier = Date(timeIntervalSince1970: 1_700_000_000)
        #expect(SnapshotRevision.next(after: 1_763_900_000_000, now: earlier) == 1_763_900_000_001)
    }
}

@Suite struct ClearRefusalTests {
    private let finished = proposal(status: .done, result: "Drafted.")

    @Test func aFinishedProposalStillShowingItsResultCanBeCleared() {
        #expect(ProposalReview.clearRefusal(displayed: finished, onFile: finished, isActive: true) == nil)
    }

    @Test func aCopyThatChangedOnFileIsRefused() {
        let rewritten = proposal(status: .done, result: "Drafted and sent.")
        #expect(ProposalReview.clearRefusal(displayed: finished, onFile: rewritten, isActive: true) == .changed)
    }

    @Test(arguments: [Proposal.Status.proposed, .failed, .dismissed, .withdrawn])
    func aProposalThatWasNotCarriedOutIsRefused(_ status: Proposal.Status) {
        let other = proposal(status: status)
        #expect(ProposalReview.clearRefusal(displayed: other, onFile: other, isActive: true) == .unavailable)
    }

    @Test func aResultAlreadyClearedIsRefused() {
        let cleared = proposal(status: .done, result: "Drafted.", isCleared: true)
        #expect(ProposalReview.clearRefusal(displayed: cleared, onFile: cleared, isActive: true) == .unavailable)
    }

    @Test func aProposalNoLongerOnFileIsRefused() {
        #expect(ProposalReview.clearRefusal(displayed: finished, onFile: nil, isActive: true) == .unavailable)
    }

    @Test func nothingIsClearedWhileProVisorIsOff() {
        #expect(ProposalReview.clearRefusal(displayed: finished, onFile: finished, isActive: false) == .unavailable)
    }
}
