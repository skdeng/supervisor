import CompanionLink
import CompanionPhone
import SwiftUI

/// What ProVisor has waiting: proposals to decide, sites to sign in to at the Mac, and
/// results still showing.
struct QueueView: View {
    let session: PhoneSession

    @Environment(\.scenePhase) private var scenePhase
    @State private var reviewing: ReviewPin?
    @State private var showsSettings = false
    /// Moved with each refresh, so ages and expiries on screen are judged by the present.
    @State private var now = Date()

    var body: some View {
        NavigationStack {
            List {
                if let notice = staleNotice {
                    Section {
                        Label(notice, systemImage: "moon.zzz")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
                if let problem = session.problem {
                    Section {
                        Text(problem.sentence)
                            .font(.callout)
                            .foregroundStyle(.red)
                    }
                }

                let rows = session.inbox.items(at: now)
                let waiting = rows.filter { $0.proposal.isOpen }
                let finished = rows.filter { !$0.proposal.isOpen }

                if session.inbox.snapshot?.mode == .off {
                    ContentUnavailableView(
                        "ProVisor is off",
                        systemImage: "power",
                        description: Text("Turn it on in SuperVisor's settings on your Mac.")
                    )
                } else if waiting.isEmpty, finished.isEmpty, signIns.isEmpty {
                    ContentUnavailableView(
                        "Nothing waiting",
                        systemImage: "checkmark.circle",
                        description: Text("Ideas ProVisor has for you will appear here.")
                    )
                }

                if !waiting.isEmpty {
                    Section("Waiting for you") {
                        ForEach(waiting, id: \.proposal.id) { row in
                            Button { reviewing = try? ReviewPin(row.item) } label: {
                                ProposalRow(
                                    proposal: row.proposal,
                                    state: row.item.state,
                                    status: session.status(of: row.proposal.id)
                                )
                            }
                        }
                    }
                }
                if !signIns.isEmpty {
                    Section("Sign in at your Mac") {
                        ForEach(signIns, id: \.host) { site in
                            Label(site.name, systemImage: "person.badge.key")
                        }
                    }
                }
                if !finished.isEmpty {
                    Section("Done") {
                        ForEach(finished, id: \.proposal.id) { row in
                            Button { reviewing = try? ReviewPin(row.item) } label: {
                                ProposalRow(proposal: row.proposal, state: row.item.state, status: nil)
                            }
                        }
                    }
                }
            }
            .navigationTitle("ProVisor")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Settings", systemImage: "gearshape") { showsSettings = true }
                }
            }
            .refreshable { await session.refresh() }
            .sheet(item: $reviewing) { pin in
                ReviewView(session: session, pin: pin) {
                    // A send that finishes after its screen was closed must not close the
                    // screen opened since.
                    if reviewing?.proposal.id == pin.proposal.id { reviewing = nil }
                }
            }
            .sheet(isPresented: $showsSettings) {
                LinkSettingsView(session: session)
            }
        }
        // While the app is in front it asks the relay every few seconds, which is also what
        // tells the Mac the phone is open and worth answering quickly.
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            while !Task.isCancelled {
                await session.refresh()
                now = Date()
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    private var signIns: [Snapshot.SignIn] {
        guard session.inbox.snapshot?.mode == .active else { return [] }
        return session.inbox.snapshot?.signIns ?? []
    }

    /// Says so when the relay has not heard from the Mac for long enough that it is probably
    /// asleep, off, or out of reach.
    private var staleNotice: String? {
        guard let silence = session.inbox.silence(at: now), silence > 15 * 60 else { return nil }
        let since = Date(timeIntervalSinceNow: -silence).formatted(.relative(presentation: .named))
        return "Last heard from your Mac \(since). What you decide here runs when it next checks in."
    }
}

extension ReviewPin: @retroactive Identifiable {
    public var id: String { proposal.id }
}

private struct ProposalRow: View {
    let proposal: WireProposal
    let state: SnapshotItem.State
    let status: PhoneOutbox.Status?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(proposal.title)
                .font(.body.weight(.medium))
                .foregroundStyle(.primary)
            if let caption {
                Text(caption.text)
                    .font(.caption)
                    .foregroundStyle(caption.tint)
            } else if let why = proposal.why {
                Text(why)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 2)
    }

    /// What the Mac is doing with it, or what became of the last decision sent for it.
    private var caption: (text: String, tint: Color)? {
        switch state {
        case .working: return ("Your Mac is carrying this out", .green)
        case .queued: return ("Approved, waiting its turn on your Mac", .green)
        case .idle: break
        }
        if proposal.status == .done, let result = proposal.result {
            return (result, .secondary)
        }
        if proposal.status == .failed {
            return ("It could not be carried out. You can try again.", .orange)
        }
        switch status {
        case .waiting: return ("Sent, waiting for your Mac", .secondary)
        case let .answered(outcome): return outcome.notice.map { ($0, .orange) }
        case .unanswered: return ("Your Mac never answered. Nothing was run.", .orange)
        case nil: return nil
        }
    }
}

struct LinkSettingsView: View {
    let session: PhoneSession

    @Environment(\.dismiss) private var dismiss
    @State private var confirmsUnpair = false

    var body: some View {
        NavigationStack {
            Form {
                if let pairing = session.pairing {
                    Section {
                        LabeledContent("Relay", value: pairing.relay.host ?? "")
                        LabeledContent("Paired", value: pairing.paired.formatted(date: .abbreviated, time: .shortened))
                    } footer: {
                        Text("Proposals are sealed between this iPhone and your Mac; the relay carries them and can read none of them. Approving here asks for Face ID and runs on your Mac exactly as an approval there does.")
                    }
                }
                Section {
                    Button("Unpair", role: .destructive) { confirmsUnpair = true }
                } footer: {
                    Text("Unpairing erases this iPhone's keys and everything it kept, and deletes what the relay holds.")
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .confirmationDialog("Unpair from your Mac?", isPresented: $confirmsUnpair, titleVisibility: .visible) {
                Button("Unpair", role: .destructive) {
                    Task {
                        await session.unpair()
                        dismiss()
                    }
                }
            }
        }
    }
}
