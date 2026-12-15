import AVFoundation
import SwiftUI

/// A grant allows Underlay to use a device. Sharing the camera still
/// requires a separate action in the running machine.
struct RequiredAccess: Equatable {
    let keys: Bool
    let microphone: AVAuthorizationStatus
    let camera: AVAuthorizationStatus

    static func current() -> Self {
        Self(keys: Permissions.keys, microphone: AVCaptureDevice.authorizationStatus(for: .audio),
             camera: AVCaptureDevice.authorizationStatus(for: .video))
    }

    var granted: Bool { keys && microphone == .authorized && camera == .authorized }

    func status(_ item: Permissions.Privacy) -> AVAuthorizationStatus {
        switch item {
        case .accessibility: keys ? .authorized : .notDetermined
        case .microphone: microphone
        case .camera: camera
        }
    }
}

private struct AccessAction: View {
    let item: Permissions.Privacy
    let status: AVAuthorizationStatus
    var manage = true
    let refresh: () -> Void
    @State private var waiting = false
    @State private var askedForKeys = false

    var body: some View {
        switch status {
        case .authorized:
            Text("Allowed").foregroundStyle(.secondary)
            if manage { Button("Manage…") { Permissions.openPrivacySettings(item) } }
        case .restricted:
            Text("Restricted by macOS").foregroundStyle(.secondary)
        case .notDetermined where !askedForKeys:
            Button("Allow…") {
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
            Button("Open System Settings…") { Permissions.openPrivacySettings(item) }
                .accessibilityLabel("Open \(item.rawValue) in System Settings")
        }
    }
}

extension Permissions.Privacy {
    var detail: String {
        switch self {
        case .accessibility: "Send system shortcuts such as ⌘Tab and ⌘Space to Linux."
        case .microphone: "Linux apps in any machine can use the microphone."
        case .camera: "Share the camera from the running machine’s Sharing tab."
        }
    }
}

struct AccessSetup: View {
    @ObservedObject var model: LibraryModel
    let access: RequiredAccess

    var body: some View {
        VStack(spacing: 18) {
            Mark(size: 64)
            Text("Set up macOS access").accessibilityAddTraits(.isHeader)
                .font(.system(size: 28, weight: .bold)).foregroundStyle(Theme.text)
            Text("Allow all three permissions before creating or importing a machine.")
                .font(.system(size: 14)).foregroundStyle(Theme.text2)
            Card {
                ForEach(Permissions.Privacy.allCases, id: \.self) { item in
                    CardRow(title: item.rawValue, note: item.detail, first: item == .accessibility) {
                        AccessAction(item: item, status: access.status(item), manage: false) {
                            model.refreshAccess()
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }
            if model.asking {
                Button("Cancel Setup") { model.asking = false; model.draft = LibraryModel.Draft() }
                    .ubutton(.secondary).keyboardShortcut(.cancelAction)
            }
        }
        .frame(width: 586)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.ink)
    }
}

struct PermissionRow: View {
    @ObservedObject var model: AppPreferences
    let item: Permissions.Privacy

    var body: some View {
        LabeledContent {
            AccessAction(item: item, status: model.access.status(item), refresh: model.refreshPermissions)
        } label: {
            Text(item.rawValue)
            Text(item.detail)
        }
    }
}

struct PermissionsTab: View {
    @ObservedObject var model: AppPreferences
    let machineName: String?
    let openSharing: () -> Void

    var body: some View {
        Form {
            Section {
                ForEach(Permissions.Privacy.allCases, id: \.self) { item in
                    PermissionRow(model: model, item: item)
                }
            } header: {
                Text("macOS permissions")
            } footer: {
                if !model.access.granted {
                    Text("All three permissions are required to create or import a machine.")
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
