import ActivityKit
import CompanionPhone
import UIKit
import UserNotifications

/// Keeps the relay told where this phone's pushes go: the token that starts the Live
/// Activity, the device token for a plain alert in its place, and whether Live Activities are
/// allowed at all.
///
/// The start token exists only once this code has asked for it, so a phone that has never
/// opened the app after pairing gets alerts and no activity.
@MainActor
final class PushRegistration: NSObject, UIApplicationDelegate {
    var session: PhoneSession?
    private var deviceToken: String?
    private var startToken: String?
    private var startTokens: Task<Void, Never>?

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        application.registerForRemoteNotifications()
        startTokens = Task { [weak self] in
            for await token in Activity<WaitingAttributes>.pushToStartTokenUpdates {
                self?.startToken = Self.hex(token)
                await self?.report()
            }
        }
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken token: Data) {
        deviceToken = Self.hex(token)
        Task { await report() }
    }

    /// Sends what is known now. Called when a token changes, when a pairing is made, and when
    /// the app comes forward, since the person can switch Live Activities off in Settings.
    func report() async {
        await session?.registerPush(
            startToken: startToken,
            deviceToken: deviceToken,
            activitiesEnabled: ActivityAuthorizationInfo().areActivitiesEnabled
        )
    }

    /// Asks once for alerts and the badge, which carry the count when no activity can.
    func askForAlerts() async {
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge])
    }

    private static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }
}
