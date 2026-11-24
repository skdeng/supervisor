import CompanionLink
import Foundation

extension Proposal {
    /// The proposal as the paired phone is sent it.
    ///
    /// It carries every stored field, dates exact to the bit, so the digest of its encoding
    /// answers the question `==` answers in the review window: is the copy on file the one
    /// that was on screen. A stored field left out here would be a way for two proposals the
    /// Mac tells apart to look the same to a phone's decision; `CompanionProposalTests` fails
    /// when one is.
    var wire: WireProposal {
        WireProposal(
            id: id,
            title: title,
            why: why,
            options: options.map { WireProposal.Option(label: $0.label, action: $0.action) },
            kind: kind,
            created: WireDate(created),
            expires: expires.map(WireDate.init),
            status: status.wire,
            result: result,
            isCleared: isCleared,
            standingOffer: standingOffer.map {
                WireProposal.Offer(condition: $0.condition, action: $0.action, basis: $0.basis)
            },
            under: under,
            isAutomatic: isAutomatic,
            decided: decided.map(WireDate.init),
            choice: choice.map { choice in
                switch choice {
                case let .option(index): .option(index)
                case let .instruction(text): .instruction(text)
                }
            },
            site: site,
            handedOff: handedOff.map(WireDate.init)
        )
    }

    /// The bytes a snapshot carries for this proposal, and what a phone's decision names by
    /// digest.
    func companionEncoding() throws -> Data {
        try Canonical.encode(wire)
    }
}

extension Proposal.Status {
    var wire: WireProposal.Status {
        switch self {
        case .proposed: .proposed
        case .done: .done
        case .failed: .failed
        case .dismissed: .dismissed
        case .withdrawn: .withdrawn
        }
    }
}

/// The number each published snapshot carries, which the phone orders them by.
enum SnapshotRevision {
    /// The revision after `stored`: the clock in milliseconds, or one past the last when the
    /// clock has not moved on. The app keeps the last one on disk, because a relaunch that
    /// started counting again would publish revisions the phone has already passed and
    /// ignores.
    static func next(after stored: Int64, now: Date) -> Int64 {
        max(stored + 1, Int64(now.timeIntervalSince1970 * 1000))
    }
}
