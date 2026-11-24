import AppKit
import CoreImage.CIFilterBuiltins
import SwiftUI

/// The window where an iPhone is paired with this Mac: the relay's address, the code to scan,
/// the digits to compare, and the way to end a pairing. Settings opens it.
///
/// Its size is fixed and its hosting controller carries no sizing options (the hazard
/// `FittedWindow` describes), so nothing a stage shows or hides resizes it from inside a
/// layout pass. Closing it by any route withdraws a pairing that is not confirmed.
@MainActor
final class CompanionPairingWindow: NSObject, NSWindowDelegate {
    static let shared = CompanionPairingWindow()

    static let contentSize = NSSize(width: 420, height: 520)

    private(set) var window: NSWindow?
    private var center: CompanionCenter = .shared

    func show(center: CompanionCenter = .shared) {
        self.center = center
        let window = reusableWindow(center: center)
        window.makeKeyAndOrderFront(nil)
        // An accessory app is never frontmost by itself.
        NSApp.activate(ignoringOtherApps: true)
    }

    private func reusableWindow(center: CompanionCenter) -> NSWindow {
        if let window {
            (window.contentViewController as? NSHostingController<CompanionPairingView>)?.rootView =
                CompanionPairingView(center: center)
            return window
        }
        let hosting = NSHostingController(rootView: CompanionPairingView(center: center))
        hosting.sizingOptions = []
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: Self.contentSize),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: true
        )
        window.title = "Pair iPhone"
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.moveToActiveSpace]
        window.contentViewController = hosting
        // Taking the controller sizes the window to the controller's view; the window's own
        // size is set after.
        window.setContentSize(Self.contentSize)
        window.delegate = self
        window.center()
        self.window = window
        return window
    }

    func windowWillClose(_ notification: Notification) {
        let center = center
        Task { await center.cancelPairing() }
    }
}

struct CompanionPairingView: View {
    @ObservedObject var center: CompanionCenter

    @State private var address = ""
    @State private var token = ""
    @State private var changesRelay = false
    @State private var isBusy = false
    @State private var confirmsUnpair = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            stage
            if let problem = center.problem {
                Text(problem.sentence)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .disabled(isBusy)
    }

    @ViewBuilder
    private var stage: some View {
        switch center.stage {
        case .needsRelay:
            relayForm
        case .unpaired:
            if changesRelay { relayForm } else { unpaired }
        case let .offering(code, expires):
            offering(code: code, expires: expires)
        case let .confirming(digits, phoneName):
            confirming(digits: digits, phoneName: phoneName)
        case let .paired(phoneName, since):
            paired(phoneName: phoneName, since: since)
        }
    }

    private var relayForm: some View {
        VStack(alignment: .leading, spacing: 12) {
            heading("Your relay", "The Mac and the iPhone leave sealed messages for each other at a small relay you run. It can read none of them. Enter its address and the admin token you chose when you deployed it; the token is kept in your Keychain.")
            TextField("https://relay.example.com", text: $address)
                .textFieldStyle(.roundedBorder)
            SecureField("Admin token", text: $token)
                .textFieldStyle(.roundedBorder)
            HStack {
                Spacer()
                if center.stage == .unpaired {
                    Button("Cancel") { changesRelay = false }
                }
                Button("Save") {
                    if center.setRelay(address: address, adminToken: token) {
                        token = ""
                        changesRelay = false
                    }
                }
                .disabled(address.isEmpty || token.isEmpty)
            }
        }
    }

    private var unpaired: some View {
        VStack(alignment: .leading, spacing: 12) {
            heading("Pair an iPhone", "Paired, your iPhone shows ProVisor's ideas when you are away from this Mac, and you can read and decide them there. Approving on the phone asks for Face ID and runs here exactly as an approval in the review window does.")
            HStack {
                Button("Change Relay…") {
                    address = center.relayAddress?.absoluteString ?? ""
                    token = ""
                    changesRelay = true
                }
                Spacer()
                Button("Show Code") { run { await center.beginPairing() } }
            }
        }
    }

    private func offering(code: String, expires: Date) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            heading("Scan with your iPhone", "Open SuperVisor on the iPhone and scan this code. It works once and runs out \(expires.formatted(date: .omitted, time: .shortened)). Anyone who can see this window can scan it, so compare the digits both devices show next before you confirm.")
            if let image = PairingCodeImage.make(for: code, side: 260) {
                Image(nsImage: image)
                    .interpolation(.none)
                    .resizable()
                    .frame(width: 260, height: 260)
                    .frame(maxWidth: .infinity)
                    .accessibilityLabel("Pairing code")
            }
            HStack {
                Spacer()
                Button("Cancel") { run { await center.cancelPairing() } }
            }
        }
    }

    private func confirming(digits: String, phoneName: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            heading("Do the digits match?", "\(phoneName) answered. Confirm only if it is your iPhone and it shows these same four digits. If your iPhone shows an error or other digits, cancel: another phone scanned the code first.")
            Text(digits)
                .font(.system(size: 56, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .kerning(8)
                .foregroundStyle(NotchTheme.brandGradient)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .accessibilityLabel(digits.map(String.init).joined(separator: " "))
            // Neither button is the default, so Return confirms nothing.
            HStack {
                Spacer()
                Button("Cancel") { run { await center.cancelPairing() } }
                Button("They Match") { run { await center.confirmPairing() } }
            }
        }
    }

    private func paired(phoneName: String, since: Date) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            heading("Paired with \(phoneName)", "Since \(since.formatted(date: .abbreviated, time: .shortened)). Unpairing deletes what the relay holds and discards this pairing's keys on the Mac; the iPhone then shows nothing until it is paired again.")
            if center.relayFindsClockOff {
                Label("The relay says this Mac's clock is off by more than five minutes, so it is refusing its requests. Set the clock and it will be heard again.", systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            } else if center.relayRefusesPairing {
                Label("The relay no longer knows this pairing. If you unpaired on the iPhone, unpair here too and pair again.", systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Unpair…") { confirmsUnpair = true }
            }
        }
        .confirmationDialog("Unpair \(phoneName)?", isPresented: $confirmsUnpair) {
            Button("Unpair", role: .destructive) { run { await center.unpair() } }
        } message: {
            Text("Decisions made on the iPhone that this Mac has not picked up yet are discarded.")
        }
    }

    private func heading(_ title: String, _ explanation: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.title3.weight(.semibold))
            Text(explanation)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func run(_ work: @escaping @MainActor () async -> Void) {
        isBusy = true
        Task {
            await work()
            isBusy = false
        }
    }
}

/// A pairing code drawn as a QR code.
enum PairingCodeImage {
    /// Nil when the text cannot be encoded. The image is drawn at whole multiples of a module,
    /// so its edges stay sharp when the view scales it.
    static func make(for text: String, side: CGFloat) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage, output.extent.width > 0 else { return nil }
        let scale = max(1, (side * 2 / output.extent.width).rounded(.down))
        let scaled = output.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let rendered = CIContext().createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: rendered, size: NSSize(width: side, height: side))
    }
}
