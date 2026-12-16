// Branded launch and remote-image machine creation flows, isolated from
// main.swift and Library.swift to keep upstream rebases minimal.
import AppKit
import SwiftUI

enum BrandFlow {
    /// Handles application launch when `BrandConfig.current.launchesDirectly`
    /// is enabled. Returns true if it took over startup.
    static func onLaunch(app: App) -> Bool {
        let brand = BrandConfig.current
        guard brand.launchesDirectly, !app.options.library, !app.options.newLinux,
              !NSEvent.modifierFlags.contains(.option) else { return false }
        let installed = Machines.all.filter(\.installed)
        if !installed.isEmpty {
            if !Machines.current.installed, let first = installed.first {
                Machines.use(first.id)
            }
            app.startLinux()
            return true
        }
        guard brand.remoteImage != nil else { return false }
        app.showLibrary()
        if let model = app.library?.model, model.missingAccess == nil, model.setup == nil {
            createRemoteMachine(model: model, askName: false)
        }
        return true
    }

    /// Creates a machine backed by `BrandConfig.current.remoteImage`, skipping
    /// the upstream distribution and account sheet.
    static func createRemoteMachine(model: LibraryModel, askName: Bool) {
        guard let remote = BrandConfig.current.remoteImage, model.missingAccess == nil else { return }
        let defaultName = Machines.name(free: BrandConfig.current.resolvedDefaultMachineName,
                                        among: model.machines.map(\.name))
        let chosenName: String
        if askName {
            guard let entered = Ask.text(
                "New \(remote.resolvedDistroTitle)",
                "Creates a new \(remote.resolvedDistroTitle) machine.",
                field: defaultName,
                button: "Create"
            ) else { return }
            let trimmed = entered.trimmingCharacters(in: .whitespacesAndNewlines)
            chosenName = trimmed.isEmpty ? defaultName : trimmed
        } else {
            chosenName = defaultName
        }

        let m = Machines.create(name: chosenName)
        Machines.use(m.id)
        Machines.update {
            $0.distro = remote.resolvedDistroId
            $0.system = remote.resolvedDistroTitle
            $0.desktop = nil
            $0.kernelArguments = nil
            $0.importing = nil
        }
        model.startRemoteSetup(machine: m.id, source: remote.resolvedDistroTitle,
                               skipFirstBoot: remote.skipsFirstBoot)
    }
}

/// Empty-state screen when `remoteImage` is configured (shown if the user
/// cancels first-run setup or deletes all machines).
struct BrandWelcome: View {
    @ObservedObject var model: LibraryModel
    let window: NSWindow

    var body: some View {
        let brand = BrandConfig.current
        let title = brand.remoteImage?.resolvedDistroTitle ?? brand.resolvedDefaultMachineName
        VStack(spacing: 0) {
            Mark(size: 104)
            Text(brand.resolvedAppName)
                .font(.system(size: 30, weight: .bold))
                .foregroundStyle(Theme.text)
                .padding(.top, 16)
            Text("Downloads the latest \(title) image and sets up the machine. Additional machines can be added later.")
                .font(.system(size: 14.5))
                .foregroundStyle(Theme.text2)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 440)
                .padding(.top, 8)
            Button("Set Up \(title)") {
                BrandFlow.createRemoteMachine(model: model, askName: false)
            }
            .ubutton(.primary, .large)
            .keyboardShortcut(.defaultAction)
            .padding(.top, 26)
            HStack(spacing: 24) {
                Button("Import Disk Image…") { model.chooseImage(in: window) }
                Button("Settings") { model.showSettings() }
            }
            .buttonStyle(.plain)
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(Theme.accent)
            .padding(.top, 18)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
