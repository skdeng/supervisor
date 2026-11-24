import CompanionPhone
import SwiftUI
import VisionKit

/// Pairing with a Mac: scan its code, then show the digits for its owner to compare.
struct PairingView: View {
    let session: PhoneSession

    @State private var isScanning = false
    @State private var pasted = ""

    var body: some View {
        VStack(spacing: 24) {
            Image(systemName: "visionpro")
                .font(.system(size: 44))
                .foregroundStyle(Brand.gradient)
                .padding(.top, 48)

            switch session.stage {
            case .unpaired, .paired, .locked:
                unpaired
            case .enrolling, .awaitingMac:
                waiting("Waiting for your Mac")
            case let .confirming(digits):
                confirming(digits)
            }

            if let problem = session.problem {
                Text(problem.sentence)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
            }
            Spacer()
        }
        .padding(24)
        .sheet(isPresented: $isScanning) {
            CodeScanner { text in
                isScanning = false
                session.pair(scanned: text, deviceName: UIDevice.current.name)
            }
            .ignoresSafeArea()
        }
    }

    private var unpaired: some View {
        VStack(spacing: 16) {
            Text("Pair with your Mac")
                .font(.title2.weight(.semibold))
            Text("In SuperVisor's settings on your Mac, open ProVisor, choose Pair next to iPhone, and show the code.")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if CodeScanner.isUsable {
                Button("Scan Code") { isScanning = true }
                    .buttonStyle(.borderedProminent)
            } else {
                // No camera to scan with, as in the simulator: the code's text is pasted.
                TextField("Paste the code's text", text: $pasted, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(3)
                Button("Pair") { session.pair(scanned: pasted, deviceName: UIDevice.current.name) }
                    .buttonStyle(.borderedProminent)
                    .disabled(pasted.isEmpty)
            }
        }
    }

    private func waiting(_ title: String) -> some View {
        VStack(spacing: 16) {
            ProgressView()
            Text(title)
                .foregroundStyle(.secondary)
            Button("Cancel") { Task { await session.cancelPairing() } }
        }
    }

    private func confirming(_ digits: String) -> some View {
        VStack(spacing: 16) {
            Text("Check your Mac")
                .font(.title2.weight(.semibold))
            Text(digits)
                .font(.system(size: 64, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .kerning(8)
                .foregroundStyle(Brand.gradient)
                .accessibilityLabel(digits.map(String.init).joined(separator: " "))
            Text("If your Mac shows these same digits, confirm there. If it shows other digits, cancel on both.")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("Cancel") { Task { await session.cancelPairing() } }
        }
    }
}

/// The camera, reading one QR code and handing over its text.
struct CodeScanner: UIViewControllerRepresentable {
    let onCode: (String) -> Void

    @MainActor static var isUsable: Bool {
        DataScannerViewController.isSupported && DataScannerViewController.isAvailable
    }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])],
            qualityLevel: .balanced,
            isHighlightingEnabled: true
        )
        scanner.delegate = context.coordinator
        try? scanner.startScanning()
        return scanner
    }

    func updateUIViewController(_ scanner: DataScannerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onCode: onCode) }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        private let onCode: (String) -> Void
        private var hasReported = false

        init(onCode: @escaping (String) -> Void) {
            self.onCode = onCode
        }

        func dataScanner(_ scanner: DataScannerViewController, didAdd added: [RecognizedItem], allItems: [RecognizedItem]) {
            guard !hasReported else { return }
            for case let .barcode(code) in added {
                guard let text = code.payloadStringValue else { continue }
                hasReported = true
                scanner.stopScanning()
                onCode(text)
                return
            }
        }
    }
}
