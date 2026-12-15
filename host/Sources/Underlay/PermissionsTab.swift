import AVFoundation
import SwiftUI

/// The macOS grant belongs to Underlay. A camera session still requires
/// a separate opt-in on the running machine, even after permission is given.
struct MediaPermission: View {
    @ObservedObject var model: SettingsModel
    let type: AVMediaType

    var body: some View {
        let camera = type == .video
        let status = camera ? model.camera : model.microphone
        LabeledContent {
            switch status {
            case .authorized:
                Label("Allowed", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                Button("Manage…") { Permissions.openPrivacySettings(camera ? .camera : .microphone) }
            case .notDetermined:
                Button("Allow…") {
                    AVCaptureDevice.requestAccess(for: type) { _ in
                        DispatchQueue.main.async { model.refreshPermissions() }
                    }
                }
            case .restricted:
                Text("Restricted by macOS").foregroundStyle(.secondary)
            default:
                Button("Open System Settings…") { Permissions.openPrivacySettings(camera ? .camera : .microphone) }
            }
        } label: {
            Text(camera ? "Camera" : "Microphone")
            Text(camera ? "Turn on sharing in the running machine." : "Microphone access applies to all machines.")
        }
    }
}

struct PermissionsTab: View {
    @ObservedObject var model: SettingsModel
    let machineName: String?
    let openSharing: () -> Void

    var body: some View {
        Form {
            Section("macOS permissions") {
                MediaPermission(model: model, type: .video)
                MediaPermission(model: model, type: .audio)
                LabeledContent {
                    if model.keysAllowed {
                        Label("Allowed", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                        Button("Manage…") { Permissions.openPrivacySettings(.accessibility) }
                    } else {
                        Button("Allow…") { Permissions.askKeys() }
                    }
                } label: {
                    Text("Accessibility")
                    Text("Send system shortcuts such as ⌘Tab and ⌘Space to Linux.")
                }
            }
            if let machineName {
                Button(action: openSharing) {
                    Label("Sharing for \(machineName)", systemImage: "folder")
                }
            }
            Section("Authentication") {
                Toggle(isOn: $model.touchID) {
                    Text("Use Touch ID in Linux")
                    Text(Touch.available
                         ? "For sudo, system prompts and the lock screen. Disk unlock is configured separately."
                         : "Set up Touch ID on this Mac first.")
                }
                .disabled(!Touch.available && !model.touchID)
            }
        }
        .formStyle(.grouped).scrollContentBackground(.hidden)
    }
}
