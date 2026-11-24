import CompanionLink
import Foundation

/// Builds what the paired phone is shown of ProVisor.
enum CompanionSnapshotBuilder {
    /// The most bytes of encoded proposals one snapshot carries. Inside the snapshot each is
    /// base64, a third larger, and the whole must seal within
    /// `CompanionLimits.sealedSnapshotBytes`.
    static let itemBytes = 480 << 10
    static let maximumSignIns = 20

    struct Built: Equatable {
        let snapshot: Snapshot
        /// Rows the phone is not shown because the snapshot had no room for them.
        let dropped: Int
    }

    /// The snapshot for ProVisor as it stands.
    ///
    /// It carries the rows the sheet would (`ProposalQueue.visible`): proposals awaiting a
    /// decision, then finished ones whose result still shows, the newest twenty of those.
    /// When they do not fit, finished rows go first and then the oldest open ones, so what
    /// can still be decided is the last thing left out.
    static func build(
        revision: Int64,
        now: Date,
        isActive: Bool,
        proposals: [Proposal],
        actingID: String?,
        queuedIDs: [String],
        signIns: [SignInDemand.Item],
        receipts: [Snapshot.Receipt]
    ) -> Built {
        guard isActive else {
            return Built(
                snapshot: Snapshot(
                    revision: revision,
                    published: WireDate(now),
                    mode: .off,
                    items: [],
                    signIns: [],
                    receipts: receipts
                ),
                dropped: 0
            )
        }

        let visible = ProposalQueue.visible(proposals, now: now)
        let open = visible.filter(\.isOpen)
        let finished = visible.filter { !$0.isOpen }.prefix(CompanionLimits.finishedItems)

        var items: [SnapshotItem] = []
        var used = 0
        let rows = open + finished
        for proposal in rows {
            // The first row that does not fit ends the list, so what is left out is always
            // the tail: finished rows before open ones, and older open ones before newer.
            guard let encoded = try? proposal.companionEncoding(),
                  used + encoded.count <= itemBytes
            else { break }
            used += encoded.count
            items.append(SnapshotItem(
                encoded: encoded,
                state: state(of: proposal.id, actingID: actingID, queuedIDs: queuedIDs)
            ))
        }

        return Built(
            snapshot: Snapshot(
                revision: revision,
                published: WireDate(now),
                mode: .active,
                items: items,
                signIns: signIns.prefix(maximumSignIns).map {
                    Snapshot.SignIn(host: $0.host, name: $0.displayName)
                },
                receipts: receipts
            ),
            dropped: visible.count - items.count
        )
    }

    private static func state(of id: String, actingID: String?, queuedIDs: [String]) -> SnapshotItem.State {
        if actingID == id { return .working }
        return queuedIDs.contains(id) ? .queued : .idle
    }

    /// What a snapshot says, apart from when it was published and under which revision. Two
    /// snapshots with one fingerprint show the phone the same thing, so the second is not
    /// worth sending.
    static func fingerprint(of snapshot: Snapshot) -> LabelledDigest {
        let content = Snapshot(
            revision: 0,
            published: WireDate(Date(timeIntervalSinceReferenceDate: 0)),
            mode: snapshot.mode,
            items: snapshot.items,
            signIns: snapshot.signIns,
            receipts: snapshot.receipts
        )
        return LabelledDigest(
            label: "SuperVisor companion snapshot content v1",
            of: (try? Canonical.encode(content)) ?? Data()
        )
    }

    /// Whether the snapshot holds anything a decision could be sent for, which is when the
    /// Mac has reason to ask the relay for decisions.
    static func awaitsDecisions(_ snapshot: Snapshot) -> Bool {
        snapshot.mode == .active && !snapshot.items.isEmpty
    }
}

/// How long the Mac waits between asking the relay for decisions.
enum CompanionPollSchedule {
    /// The wait while the phone app is closed.
    static let idle: TimeInterval = 60
    /// The wait while the phone app is open, when a tap there should start its run promptly.
    static let attentive: TimeInterval = 3
    /// How long after the phone last fetched it still counts as open.
    static let attentiveWindow: TimeInterval = 120
    static let longestBackoff: TimeInterval = 15 * 60
    /// The longest unbroken stretch of quick asks. When the phone last fetched is the relay's
    /// word, and a relay that kept saying "just now" would otherwise hold the Mac asking
    /// every few seconds for good.
    static let longestAttention: TimeInterval = 10 * 60

    /// Seconds until the next ask. `failures` counts asks in a row that got no answer; each
    /// doubles the wait, so a relay that is down is not asked every minute. `attentiveSince`
    /// is when the present stretch of quick asks began, or nil when the last ask was a slow
    /// one.
    static func delay(phoneSeen: Date?, failures: Int, attentiveSince: Date? = nil, now: Date) -> TimeInterval {
        if failures > 0 {
            return min(longestBackoff, idle * pow(2, Double(min(failures, 10) - 1)))
        }
        if let attentiveSince, now.timeIntervalSince(attentiveSince) >= longestAttention {
            return idle
        }
        // The time is the relay's clock and `now` is this Mac's, so a fetch can read as a
        // little in the future.
        if let phoneSeen, abs(now.timeIntervalSince(phoneSeen)) <= attentiveWindow {
            return attentive
        }
        return idle
    }
}
