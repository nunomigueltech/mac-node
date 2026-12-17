import SwiftUI

/// Gives the UI test target an app to belong to. The driver never launches it.
@main
struct HostApp: App {
    var body: some Scene {
        WindowGroup {}
    }
}
