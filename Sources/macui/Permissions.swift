import ApplicationServices
import CoreGraphics
import Foundation
import UICore

struct PermissionReport: Encodable {
    let accessibility: Bool
    let screenRecording: Bool
    let responsibility: String
}

enum Permissions {
    /// With `prompt`, asks macOS to show its permission dialogs for whatever is missing.
    static func report(prompt: Bool) -> PermissionReport {
        if prompt {
            _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
            _ = CGRequestScreenCaptureAccess()
        }
        return PermissionReport(
            accessibility: AXIsProcessTrusted(),
            screenRecording: CGPreflightScreenCaptureAccess(),
            responsibility: ResponsibilityDisclaim.isDisclaimed ? "disclaimed" : "inherited")
    }

    static func requireAccessibility() throws {
        guard AXIsProcessTrusted() else {
            throw MacUIError.permissionMissing(
                "Accessibility permission is missing for macui; grant it in System Settings > Privacy & Security")
        }
    }

    static func requireScreenRecording() throws {
        guard CGPreflightScreenCaptureAccess() else {
            throw MacUIError.permissionMissing(
                "Screen Recording permission is missing for macui; grant it in System Settings > Privacy & Security")
        }
    }
}
