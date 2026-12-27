import AVFoundation
import SwiftUI

/// Device permissions belong to the app. Camera sharing is per installation.
struct RequiredAccess: Equatable {
    let keys: Bool
    let microphone: AVAuthorizationStatus
    let camera: AVAuthorizationStatus

    static func current() -> Self {
        Self(keys: Permissions.keys, microphone: AVCaptureDevice.authorizationStatus(for: .audio),
             camera: AVCaptureDevice.authorizationStatus(for: .video))
    }

    var granted: Bool { keys && microphone == .authorized && camera == .authorized }

}

struct ShortcutAccess: View {
    var body: some View {
        HStack {
            Note("Allow Accessibility to send system shortcuts to Linux.")
            Spacer()
            AccessAction(item: .accessibility, status: .notDetermined, refresh: {})
        }
    }
}

struct AccessAction: View {
    let item: Permissions.Privacy
    let status: AVAuthorizationStatus
    let refresh: () -> Void
    @State private var waiting = false
    @State private var askedForKeys = false

    var body: some View {
        switch status {
        case .authorized:
            Text("Allowed").foregroundStyle(.secondary)
            Button("Manage") { Permissions.openPrivacySettings(item) }
        case .restricted:
            Text("Restricted by macOS").foregroundStyle(.secondary)
        case .notDetermined where !askedForKeys:
            Button("Allow") {
                if item == .accessibility {
                    askedForKeys = true
                    Permissions.askKeys()
                } else {
                    waiting = true
                    AVCaptureDevice.requestAccess(for: item == .camera ? .video : .audio) { _ in
                        DispatchQueue.main.async {
                            waiting = false
                            refresh()
                        }
                    }
                }
            }
            .disabled(waiting)
            .accessibilityLabel("Allow \(item.rawValue)")
        default:
            Button("Open System Settings") { Permissions.openPrivacySettings(item) }
                .accessibilityLabel("Open \(item.rawValue) in System Settings")
        }
    }
}
