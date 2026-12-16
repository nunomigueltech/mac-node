#if os(iOS)
import Observation
import UserNotifications

/// Registers the app with UserNotifications so the system accepts pushes for it, and shows the last notification that arrived in the foreground.
@MainActor
@Observable
final class NotificationModel: NSObject, UNUserNotificationCenterDelegate {
    private(set) var lastNotificationTitle: String?

    func registerForNotifications() {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.provisional, .alert, .sound, .badge]) { _, _ in }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        await showNotificationTitle(notification.request.content.title)
        return [.banner, .list]
    }

    private func showNotificationTitle(_ title: String) {
        lastNotificationTitle = title
    }
}
#endif
