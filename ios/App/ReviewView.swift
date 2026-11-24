import CompanionLink
import CompanionPhone
import SwiftUI

/// One proposal, read in full and decided.
///
/// The screen shows the text it opened with for as long as it is up. When the Mac publishes
/// other text for the same proposal, the screen says so and stops offering to decide until
/// the person asks for the new text, so nothing is approved that was not on screen. What is
/// shown and what is sent both come from one `ReviewSelection`.
struct ReviewView: View {
    let session: PhoneSession
    let onClose: () -> Void

    @State private var pin: ReviewPin
    @State private var selection = ReviewSelection()
    @State private var isSending = false
    /// Why the last decision from this screen was not sent.
    @State private var sendProblem: PhoneLinkError?
    /// The instruction as it will be sent, shown once more before Face ID.
    @State private var confirmingInstruction: String?

    init(session: PhoneSession, pin: ReviewPin, onClose: @escaping () -> Void) {
        self.session = session
        self.onClose = onClose
        _pin = State(initialValue: pin)
    }

    private var proposal: WireProposal { pin.proposal }
    private var standing: ReviewPin.Standing { pin.standing(in: session.inbox, at: Date()) }
    private var isWaitingOnMac: Bool { session.isWaiting(on: proposal.id) }
    private var canDecide: Bool { standing == .current(.idle) && !isSending && !isWaitingOnMac }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text(proposal.title)
                        .font(.title3.weight(.semibold))
                    if let why = proposal.why {
                        Text(why)
                            .foregroundStyle(.secondary)
                    }
                    standingNotice
                    content
                    if let sendProblem {
                        Text(sendProblem.sentence)
                            .font(.callout)
                            .foregroundStyle(.red)
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", action: onClose)
                        .disabled(isSending)
                }
            }
            .safeAreaInset(edge: .bottom) { footer }
            .alert(
                "Send this to your Mac?",
                isPresented: Binding(get: { confirmingInstruction != nil }, set: { if !$0 { confirmingInstruction = nil } }),
                presenting: confirmingInstruction
            ) { _ in
                Button("Send") {
                    if let choice = selection.approval(always: false, for: proposal) { send(choice) }
                }
                Button("Cancel", role: .cancel) {}
            } message: { text in
                // Exactly the words the Mac will carry out, with the suggestion they are
                // carried out against.
                if let suggested = selection.option(in: proposal) {
                    Text("\(text)\n\nIn place of: \(suggested.action)")
                } else {
                    Text(text)
                }
            }
        }
        .interactiveDismissDisabled(isSending)
    }

    // MARK: - Content

    @ViewBuilder
    private var standingNotice: some View {
        switch standing {
        case .current(.idle):
            if isWaitingOnMac {
                notice("Sent. Waiting for your Mac to take it.", tint: .secondary)
            }
        case .current(.queued):
            notice("Approved. It is waiting its turn on your Mac.", tint: .green)
        case .current(.working):
            notice("Your Mac is carrying this out.", tint: .green)
        case .changed:
            VStack(alignment: .leading, spacing: 8) {
                notice("This proposal changed on your Mac. What is below is the text this screen opened with.", tint: .orange)
                Button("Show the New Text") { showNewText() }
            }
        case .gone:
            notice("This is no longer waiting.", tint: .orange)
        }
    }

    private func notice(_ text: String, tint: Color) -> some View {
        Label(text, systemImage: "info.circle")
            .font(.callout)
            .foregroundStyle(tint)
    }

    @ViewBuilder
    private var content: some View {
        if proposal.status == .done {
            section("What happened") {
                Text(proposal.result ?? "Carried out.")
            }
        } else if proposal.isImprovement {
            section("What it suggests") {
                Text(proposal.options[0].action)
            }
            Text("This is about ProVisor itself, so no approval carries it out. Continue it in Claude from the review window on your Mac.")
                .font(.callout)
                .foregroundStyle(.secondary)
        } else {
            if proposal.status == .failed, let result = proposal.result {
                section("Last try") { Text(result) }
            }
            if let site = proposal.site {
                Text("This needs you to sign in to \(site) on your Mac.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            choices
            if let option = selection.option(in: proposal) {
                // With the text box up the option stays on screen as the suggestion, since
                // the Mac hands it to the run beside the typed words.
                section(selection.isCustom ? "Suggested" : "What will be done") {
                    Text(option.action)
                        .textSelection(.enabled)
                        .foregroundStyle(selection.isCustom ? .secondary : .primary)
                }
            }
            if selection.isCustom {
                instructionBox
            }
            if selection.showsOffer(for: proposal), let offer = proposal.standingOffer {
                offerBox(offer)
            }
        }
    }

    private var choices: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(Array(proposal.options.enumerated()), id: \.offset) { index, option in
                    chip(option.label, isSelected: !selection.isCustom && selection.optionIndex == index) {
                        selection.isCustom = false
                        selection.optionIndex = index
                    }
                }
                chip("Something else…", isSelected: selection.isCustom) { selection.isCustom = true }
            }
        }
    }

    private func chip(_ title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.callout.weight(.medium))
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(isSelected ? AnyShapeStyle(Brand.gradient) : AnyShapeStyle(.quaternary), in: Capsule())
                .foregroundStyle(isSelected ? .white : .primary)
        }
        .buttonStyle(.plain)
    }

    private var instructionBox: some View {
        VStack(alignment: .leading, spacing: 6) {
            TextEditor(text: $selection.typed)
                .frame(minHeight: 110)
                .padding(8)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
            Text(instructionCaption)
                .font(.caption)
                .foregroundStyle(selection.instruction == nil && !selection.typed.isEmpty ? .red : .secondary)
        }
    }

    private var instructionCaption: String {
        if selection.overflow > 0 {
            return "\(selection.overflow) characters too long."
        }
        if selection.instruction == nil, !TypedText.cleaned(selection.typed).isEmpty {
            return "Too long to send. Emoji and accented letters count for more."
        }
        return "Your own words, carried out in place of the options."
    }

    private func offerBox(_ offer: WireProposal.Offer) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("ProVisor offers a rule")
                .font(.callout.weight(.semibold))
            Text("When: \(offer.condition)")
            Text("Do: \(offer.action)")
            if let basis = offer.basis {
                Text(basis)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text("Always makes it a rule: later ones are done without asking, limited to steps that can be undone, and can be removed in SuperVisor's settings.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
    }

    private func section(_ title: String, @ViewBuilder body: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            body()
        }
    }

    // MARK: - Deciding

    @ViewBuilder
    private var footer: some View {
        HStack(spacing: 12) {
            if proposal.status == .done {
                Spacer()
                Button("Clear") { send(.clear) }
                    .disabled(!canDecide)
            } else {
                Button("Dismiss", role: .destructive) { send(.dismiss) }
                    .disabled(!canDecide)
                Spacer()
                if !proposal.isImprovement {
                    if selection.isCustom {
                        Button("Do It") { confirmingInstruction = selection.instruction }
                            .buttonStyle(.borderedProminent)
                            .disabled(!canDecide || selection.approval(always: false, for: proposal) == nil)
                    } else if selection.showsOffer(for: proposal) {
                        approve("Always", always: true, isProminent: false)
                        approve("Just Once", always: false, isProminent: true)
                    } else {
                        approve(proposal.status == .failed ? "Try Again" : "Do It", always: false, isProminent: true)
                    }
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(.bar)
    }

    @ViewBuilder
    private func approve(_ title: String, always: Bool, isProminent: Bool) -> some View {
        let choice = selection.approval(always: always, for: proposal)
        let button = Button(title) {
            if let choice { send(choice) }
        }
        .disabled(!canDecide || choice == nil)
        if isProminent {
            button.buttonStyle(.borderedProminent)
        } else {
            button.buttonStyle(.bordered)
        }
    }

    private func send(_ choice: Decision.Choice) {
        isSending = true
        sendProblem = nil
        Task {
            sendProblem = await session.send(choice, from: pin)
            isSending = false
            if sendProblem == nil { onClose() }
        }
    }

    /// Re-pins the screen to the proposal as the Mac now holds it. The selection goes back to
    /// the first option, since the options themselves may be other ones.
    private func showNewText() {
        guard let current = session.inbox.items(at: Date()).first(where: { $0.proposal.id == proposal.id }),
              let fresh = try? ReviewPin(current.item)
        else { return }
        pin = fresh
        selection = ReviewSelection()
        sendProblem = nil
    }
}
