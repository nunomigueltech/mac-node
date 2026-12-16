import SwiftUI

@main
struct MacNodeFixtureApp: App {
    #if os(iOS)
    @State private var notifications = NotificationModel()
    #endif

    var body: some Scene {
        WindowGroup {
            VStack(spacing: 24) {
                CounterView()
                DropTargetView()
                #if os(iOS)
                Text("Notification: \(notifications.lastNotificationTitle ?? "none")")
                    .accessibilityIdentifier("notificationLabel")
                    .onAppear { notifications.registerForNotifications() }
                #endif
            }
        }
    }
}
