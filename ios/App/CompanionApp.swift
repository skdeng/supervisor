import ActivityKit
import CompanionPhone
import SwiftUI
import UserNotifications

@main
struct CompanionApp: App {
    @UIApplicationDelegateAdaptor(PushRegistration.self) private var push
    @State private var session = PhoneSession(storage: DevicePhoneStorage(), keys: EnclaveKeys())
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView(session: session)
                .tint(Brand.pink)
                .task {
                    push.session = session
                    await push.report()
                }
                .onChange(of: session.stage) { old, stage in
                    switch stage {
                    case .paired:
                        Task {
                            await push.askForAlerts()
                            await push.report()
                        }
                    case .unpaired where old == .paired:
                        Task { await Self.clearWaiting() }
                    default:
                        break
                    }
                }
                .onChange(of: scenePhase) { _, phase in
                    guard phase == .active else { return }
                    // The app can have been started in the background on a locked phone,
                    // when nothing it kept could be read.
                    session.load()
                    Task { await push.report() }
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
                    session.load()
                }
        }
    }
}

extension CompanionApp {
    /// Takes down what an unpaired phone has no business showing: a Live Activity the relay
    /// can no longer end, and the badge.
    static func clearWaiting() async {
        for activity in Activity<WaitingAttributes>.activities {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
        try? await UNUserNotificationCenter.current().setBadgeCount(0)
    }
}

struct RootView: View {
    let session: PhoneSession

    var body: some View {
        switch session.stage {
        case .locked:
            // Shown only if the app is brought forward before the phone has been unlocked
            // long enough for its storage to open.
            ContentUnavailableView("Unlock to continue", systemImage: "lock")
        case .paired:
            QueueView(session: session)
        case .unpaired, .enrolling, .awaitingMac, .confirming:
            PairingView(session: session)
        }
    }
}

extension PhoneLinkError {
    /// What the app says for each way a step can fail.
    var sentence: String {
        switch self {
        case .notACode: "That is not a SuperVisor pairing code."
        case .codeExpired: "That code has run out. Show a new one on your Mac."
        case .codeUsed: "That code was already used. If it was not by this iPhone, cancel on your Mac and show a new one."
        case .turnedAway: "Your Mac ended the pairing."
        case .notForThisPhone: "Your Mac answered another phone. Cancel on your Mac and show a new code."
        case .timedOut: "Your Mac did not confirm in time."
        case .relayUnreachable: "The relay could not be reached."
        case .relayRefused: "The relay no longer knows this pairing. If you unpaired on your Mac, unpair here too."
        case .clockSkew: "This iPhone's clock is off by more than five minutes, so the relay is refusing it. Set the clock and try again."
        case .presenceDeclined: "Face ID did not confirm it was you, so nothing was sent."
        case .presenceUnavailable: "Face ID is off or locked, so nothing was sent. Turn it on or unlock it in Settings and try again."
        case .notOffered: "This can no longer be decided here, so nothing was sent."
        case .unreadable: "What your Mac sent could not be opened. Unpair and pair again if this goes on."
        case .keys: "This iPhone's keys for the pairing can no longer be used. Unpair and pair again."
        }
    }
}
