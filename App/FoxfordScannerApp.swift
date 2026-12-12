import SwiftUI
import UserNotifications

@main
struct FoxfordScannerApp: App {
    init() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
        UNUserNotificationCenter.current().delegate = ForegroundNotifications.shared
    }
    var body: some Scene { WindowGroup { ContentView().preferredColorScheme(.dark) } }
}

/// Показывать уведомления с ответом, даже когда приложение открыто.
final class ForegroundNotifications: NSObject, UNUserNotificationCenterDelegate {
    static let shared = ForegroundNotifications()
    func userNotificationCenter(_ c: UNUserNotificationCenter, willPresent n: UNNotification,
                                withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner, .sound, .list])
    }
}
