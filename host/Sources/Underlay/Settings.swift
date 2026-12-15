// The settings' pages, which the library shows (Library.swift): a
// machine's own (processors, memory, disk; what the Mac shares with it)
// under that machine, and the app's (displays, what Linux follows the Mac
// in, the keys and permissions, the logs) under Settings.
import AppKit
import AVFoundation
import Hypervisor
import SwiftUI

/// What the guest was started with, to say when a change waits for a restart.
struct MachineSettings: Equatable {
    var cpus = Bundled.cpus
    var memoryMiB = Bundled.memoryMiB
    var diskBytes = Bundled.diskBytes
    var nested = Machines.current.startNested
    var bridgeInterface = Machines.current.bridgeInterface
    var shares = Machines.current.shares
    var forwardPorts = Config.forwardPorts
    var openOnMac = Config.openOnMac
    var appIDs = MacApps.ids
}

final class SettingsModel: ObservableObject {
    private let d = UserDefaults.standard

    // Edits are always addressed to this machine, even if a different
    // guest is running or selection changes while a sheet is open.
    private(set) var target: Machine
    private var restoring = false
    static let canNest: Bool = {
        var supported = false
        return hv_vm_config_get_el2_supported(&supported) == HV_SUCCESS && supported
    }()
    @Published var bridges = LAN.available
    @Published var bridgeInterface: String? { didSet { edit { $0.bridgeInterface = bridgeInterface } } }
    @Published var nested: Bool { didSet { edit { $0.nested = nested } } }
    @Published var cpus: Double { didSet { edit { $0.cpus = Int(cpus) } } }
    @Published var memoryGB: Double { didSet { edit { $0.memoryMiB = Int(memoryGB) * 1024 } } }
    @Published var diskGB: Int { didSet { edit { $0.diskGiB = diskGB } } }
    var liveShares: LiveShares?
    @Published var shares: [SharedFolder] {
        didSet {
            guard !restoring else { return }
            edit { $0.shares = shares }
            if target.shares == shares { liveShares?.update(shares) }
        }
    }
    @Published var clipToLinux: Bool { didSet { Config.clipboardToLinux = clipToLinux } }
    @Published var clipToMac: Bool { didSet { Config.clipboardToMac = clipToMac } }
    @Published var forwardPorts: Bool { didSet { Config.forwardPorts = forwardPorts } }
    @Published var openOnMac: Bool { didSet { Config.openOnMac = openOnMac } }
    @Published var macApps = MacApps.all
    @Published var touchID = Touch.enabled { didSet { if touchID != Touch.enabled { Touch.enabled = touchID } } }
    @Published var noticesOnMac = Notices.enabled { didSet { Notices.enabled = noticesOnMac } }
    @Published var mediaInLinux = Media.enabled { didSet { if mediaInLinux != Media.enabled { Media.enabled = mediaInLinux } } }
    @Published var commandInstalled = Bundled.commandInstalled
    @Published var commandFailure: String?
    @Published var followTimeZone: Bool { didSet { d.set(followTimeZone, forKey: "followTimeZone"); onPrefs() } }
    @Published var followScrolling: Bool { didSet { d.set(followScrolling, forKey: "followScrolling"); onPrefs() } }
    @Published var guestSleepsMac: Bool { didSet { d.set(guestSleepsMac, forKey: "guestSleepsMac") } }
    @Published var edgeBar: Bool { didSet { d.set(edgeBar, forKey: "edgeBar") } }
    @Published var hud: Bool { didSet { d.set(hud, forKey: "hud"); onHUD() } }
    @Published var startAtLogin: Bool { didSet { if startAtLogin != Config.startAtLogin { Config.startAtLogin = startAtLogin } } }

    @Published var keysAllowed = Permissions.keys
    @Published var microphone = AVCaptureDevice.authorizationStatus(for: .audio)
    @Published var camera = AVCaptureDevice.authorizationStatus(for: .video)
    @Published var diskUsed: UInt64
    /// What the running guest has; nil when none runs.
    @Published var booted: MachineSettings?
    /// The displays connected now; whose each is, is kept by Screens.
    @Published var displays: [ConnectedDisplay]
    /// As the app's settings have them, for every machine without its own.
    @Published var defaultDisplays = Screens.connected(defaults: true)
    /// The machine has displays of its own.
    @Published var ownDisplays: Bool
    @Published var newDisplayOwner = Screens.newOwner { didSet { Screens.newOwner = newDisplayOwner } }
    var onDisplays: () -> Void = {}

    /// A display to the other system: for this machine, or for all of
    /// them (`defaults`), which this one follows unless it has its own.
    func give(_ display: String, to owner: Owner, defaults: Bool) {
        if defaults {
            Screens.setDefaultOwner(owner, of: display)
        } else {
            guard ownDisplays else { return }
            edit { $0.displays?[display] = owner.rawValue }
        }
        changedDisplays()
    }

    /// The machine takes displays of its own, starting from how they are
    /// now, or goes back to the app's.
    func setOwnDisplays(_ on: Bool) {
        guard on != ownDisplays else { return }
        edit { m in
            m.displays = on ? Dictionary(uniqueKeysWithValues: displays.map { ($0.id, $0.owner.rawValue) }) : nil
        }
        ownDisplays = target.displays != nil
        changedDisplays()
    }

    private func changedDisplays() {
        displays = Screens.connected(machine: target)
        defaultDisplays = Screens.connected(defaults: true)
        onDisplays()
    }

    /// A cable in or out while the page shows.
    func refreshDisplays() {
        func same(_ a: [ConnectedDisplay], _ b: [ConnectedDisplay]) -> Bool {
            a.map(\.id) == b.map(\.id) && a.map(\.owner) == b.map(\.owner) && a.map(\.screen.frame) == b.map(\.screen.frame)
        }
        let now = Screens.connected(machine: booted != nil && target.id == Machines.current.id ? Machines.current : target)
        if !same(now, displays) { displays = now }
        let all = Screens.connected(defaults: true)
        if !same(all, defaultDisplays) { defaultDisplays = all }
    }

    let minDiskGB: Int
    let maxCPUs = ProcessInfo.processInfo.activeProcessorCount
    let maxMemoryGB = Int(ProcessInfo.processInfo.physicalMemory >> 30)

    var onPrefs: () -> Void = {}
    var onHUD: () -> Void = {}
    var onRestart: () -> Void = {}
    var onLogs: () -> Void = {}

    private func edit(_ change: (inout Machine) -> Void) {
        guard !restoring else { return }
        do {
            target = try Machines.edit(target.id, change)
        } catch {
            restoring = true
            cpus = Double(target.effectiveCPUs)
            memoryGB = Double(max(1, target.effectiveMemoryMiB / 1024))
            diskGB = max(target.effectiveDiskGB, minDiskGB)
            bridgeInterface = target.bridgeInterface
            nested = target.startNested
            shares = target.shares
            restoring = false
            DispatchQueue.main.async { Ask.failed("Couldn’t save machine settings", error) }
        }
    }

    init(target: Machine = Machines.current) {
        self.target = target
        ownDisplays = target.displays != nil
        displays = Screens.connected(machine: target)
        diskUsed = target.diskUsedBytes
        let flag = { (key: String, value: Bool) in UserDefaults.standard.object(forKey: key) as? Bool ?? value }
        cpus = Double(target.effectiveCPUs)
        memoryGB = Double(max(1, target.effectiveMemoryMiB / 1024))
        let disk = target.effectiveDiskGB
        let size = (try? FileManager.default.attributesOfItem(atPath: target.disk.path)[.size] as? NSNumber)?.intValue ?? 0
        // The disk only grows: never offer less than it is.
        minDiskGB = max(16, (size + (1 << 30) - 1) >> 30)
        diskGB = max(disk, minDiskGB)
        bridgeInterface = target.bridgeInterface
        nested = target.startNested
        shares = target.shares
        clipToLinux = Config.clipboardToLinux
        clipToMac = Config.clipboardToMac
        forwardPorts = Config.forwardPorts
        openOnMac = Config.openOnMac
        followTimeZone = flag("followTimeZone", true)
        followScrolling = flag("followScrolling", true)
        guestSleepsMac = SleepWatch.guestSleepsMac
        hud = d.bool(forKey: "hud")
        edgeBar = flag("edgeBar", true)
        startAtLogin = Config.startAtLogin
    }

    var machine: MachineSettings {
        MachineSettings(cpus: Int(cpus), memoryMiB: Int(memoryGB) * 1024, diskBytes: UInt64(diskGB) << 30,
                        nested: nested, bridgeInterface: bridgeInterface, shares: shares, forwardPorts: forwardPorts,
                        openOnMac: openOnMac, appIDs: MacApps.ids)
    }

    var pendingSections: [String] {
        guard let running = booted else { return [] }
        let next = machine
        var sections = [String]()
        if running.cpus != next.cpus || running.memoryMiB != next.memoryMiB || running.diskBytes != next.diskBytes
            || running.nested != next.nested || running.bridgeInterface != next.bridgeInterface {
            sections.append(LibraryModel.Tab.resources.title)
        }
        if running.shares != next.shares, liveShares?.pending == nil {
            sections.append(LibraryModel.Tab.sharing.title)
        }
        if running.forwardPorts != next.forwardPorts || running.openOnMac != next.openOnMac || running.appIDs != next.appIDs {
            sections.append(LibraryModel.SettingsTab.integrations.title)
        }
        return sections
    }

    var needsRestart: Bool { !pendingSections.isEmpty }

    /// Once a second while the window shows. Only what changed is set:
    /// setting a published value redraws the window whether or not it
    /// differs.
    func refresh() {
        refreshDisplays()
        let currentBridges = LAN.available
        if bridges != currentBridges { bridges = currentBridges }
        refreshPermissions()
        let used = target.diskUsedBytes
        if used != diskUsed { diskUsed = used }
        let h = d.bool(forKey: "hud")
        if h != hud { hud = h }
    }

    func refreshPermissions() {
        let keys = Permissions.keys
        if keys != keysAllowed { keysAllowed = keys }
        let mic = AVCaptureDevice.authorizationStatus(for: .audio)
        if mic != microphone { microphone = mic }
        let video = AVCaptureDevice.authorizationStatus(for: .video)
        if video != camera { camera = video }
    }

    func addApp(in window: NSWindow?) {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = true
        panel.prompt = "Add"
        panel.message = "Choose applications Linux may open or bring to the front."
        let add = { [weak self] (r: NSApplication.ModalResponse) in
            guard r == .OK, let self else { return }
            panel.urls.forEach(MacApps.add)
            self.macApps = MacApps.all
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: add) } else { add(panel.runModal()) }
    }

    func addFolder(in window: NSWindow?) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Share"
        panel.message = "Choose folders for Linux to see under /mnt/mac."
        let add = { [weak self] (r: NSApplication.ModalResponse) in
            guard r == .OK, let self else { return }
            self.shares = SharedFolder.adding(panel.urls, to: self.shares)
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: add) } else { add(panel.runModal()) }
    }
}

struct RestartNote: View {
    @ObservedObject var model: SettingsModel
    let machineName: String

    var body: some View {
        let sections = model.pendingSections
        if !sections.isEmpty {
            Card {
                HStack(spacing: 12) {
                    Image(systemName: "arrow.clockwise").foregroundStyle(Theme.accent)
                    Text("Restart \(machineName) to apply changes in \(sections.formatted(.list(type: .and))).")
                        .font(.system(size: 13)).lineLimit(2)
                    Spacer()
                    Button("Restart…") {
                        if Ask.text("Restart \(machineName)?", "Save your work in \(machineName) first.", button: "Restart") != nil {
                            model.onRestart()
                        }
                    }.ubutton(.secondary, .small)
                }.padding(12)
            }
        }
    }
}

struct MachineTab: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        Form {
            Section {
                if model.target.installed {
                    let m = model.target
                    LabeledContent {
                        Text(m.summary)
                    } label: {
                        Text("System")
                    }
                }
                LabeledContent {
                    Slider(value: $model.cpus, in: 1...Double(model.maxCPUs), step: 1).frame(width: 190)
                    Text("\(Int(model.cpus))").monospacedDigit().frame(width: 44, alignment: .trailing)
                } label: {
                    Text("Processors")
                }
                LabeledContent {
                    Slider(value: $model.memoryGB, in: 2...Double(max(4, model.maxMemoryGB - 2)), step: 1).frame(width: 190)
                    Text("\(Int(model.memoryGB)) GB").monospacedDigit().frame(width: 44, alignment: .trailing)
                } label: {
                    Text("Memory")
                    Text("\(model.maxMemoryGB) GB installed on this Mac")
                }
                LabeledContent {
                    Stepper("\(model.diskGB) GB", value: $model.diskGB, in: model.minDiskGB...4096, step: 16)
                } label: {
                    Text("Disk")
                    Text("\(Config.gigabytes(model.diskUsed)) used on the Mac")
                }
                if !model.bridges.isEmpty || model.bridgeInterface != nil {
                    Picker("Network", selection: $model.bridgeInterface) {
                        Text("Shared with the Mac").tag(nil as String?)
                        ForEach(model.bridges.keys.sorted(), id: \.self) { nic in
                            Text("Bridged via \(nic)").tag(Optional(nic))
                        }
                        if let nic = model.bridgeInterface, model.bridges[nic] == nil {
                            Text("\(nic) unavailable").tag(Optional(nic))
                        }
                    }
                    if let nic = model.bridgeInterface {
                        Text(model.bridges[nic] == nil
                             ? "Start the bridge or select the shared network."
                             : "LAN devices can reach Linux directly. Localhost forwarding is disabled.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
                if SettingsModel.canNest || model.nested {
                    Toggle(isOn: $model.nested) {
                        Text("Nested virtualization")
                        Text(SettingsModel.canNest
                             ? "Enable KVM in Linux. May reduce performance."
                             : "Turn this off to start Linux on this Mac.")
                    }
                }
            }
            if let volume = model.target.encryptedVolume {
                DiskAccess(volume: volume).id(volume)
            } else if model.target.desktop != nil {
                Section("Disk encryption") {
                    LabeledContent("Virtual disk", value: "Off")
                }
            }
        }
        .formStyle(.grouped).scrollContentBackground(.hidden)
    }
}

private struct DiskAccess: View {
    let volume: String
    @State private var saved = false
    @State private var confirming = false

    var body: some View {
        Section("Disk encryption") {
            LabeledContent("LUKS2", value: saved ? "Touch ID or passphrase" : "Passphrase")
            if saved {
                Button("Forget Saved Key…") { confirming = true }
                    .confirmationDialog("Forget the key for this disk and its copies?", isPresented: $confirming) {
                        Button("Forget Key", role: .destructive) {
                            do {
                                try DiskLock.forget(volume)
                                saved = false
                            } catch {
                                Ask.failed("Couldn’t remove the saved disk key", error)
                            }
                        }
                    } message: {
                        Text("The disk passphrase will be required at startup.")
                    }
            }
        }
        .onAppear { saved = DiskLock.hasKey(volume) }
    }
}

struct SharingTab: View {
    @StateObject private var mounts = ShareMounts()
    @ObservedObject var model: SettingsModel

    @ViewBuilder private func changeStatus(_ folder: SharedFolder) -> some View {
        if let live = model.liveShares, let message = live.messages[folder.name] {
            HStack {
                Text(message).font(.callout).foregroundStyle(.secondary)
                if live.canRetry(folder.name) {
                    Button("Retry") { live.retry(folder.name) }
                        .buttonStyle(.borderless).accessibilityLabel("Retry sharing change for \(folder.name)")
                }
            }
        }
    }

    var body: some View {
        Form {
            Section("Camera and microphone") {
                CameraControl(machineID: model.target.id)
                MediaPermission(model: model, type: .audio)
            }
            Section {
                if model.shares.isEmpty {
                    Text("No shared folders").foregroundStyle(.secondary)
                }
                ForEach($model.shares) { $share in
                    HStack {
                        Image(systemName: "folder")
                        VStack(alignment: .leading) {
                            Text((share.path as NSString).abbreviatingWithTildeInPath)
                            Text("/mnt/mac/\(share.name)").font(.callout.monospaced()).foregroundStyle(.secondary)
                            if let text = mounts.description(share, booted: model.booted?.shares),
                               model.liveShares?.messages[share.name] == nil || model.booted?.shares.contains(where: { $0.path == share.path }) == true {
                                Text(text).font(.callout).foregroundStyle(.secondary)
                            }
                            changeStatus(share)
                        }
                        Spacer()
                        Picker("Access to \(share.name)", selection: $share.readOnly) {
                            Text("Read and write").tag(false)
                            Text("Read only").tag(true)
                        }
                        .labelsHidden().frame(width: 140)
                        Button {
                            let path = share.path
                            model.shares.removeAll { $0.path == path }
                        } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless).help("Stop sharing this folder")
                        .accessibilityLabel("Stop sharing \(share.name)")
                    }
                }
                ForEach((model.booted?.shares ?? []) + (model.liveShares?.unconfirmed ?? [])) { old in
                    if !model.shares.contains(where: { $0.path == old.path && $0.name == old.name }) {
                        VStack(alignment: .leading) {
                            Text((old.path as NSString).abbreviatingWithTildeInPath)
                            if model.booted?.shares.contains(old) == true {
                                Text(old.readOnly ? "Linux still has read access." : "Linux still has read and write access.")
                                    .font(.callout).foregroundStyle(.secondary)
                            }
                            changeStatus(old)
                        }
                    }
                }
                HStack {
                    Button("Add Folder…") { model.addFolder(in: NSApp.keyWindow) }
                    if mounts.retrying {
                        ProgressView().controlSize(.small)
                        Text("Mounting…")
                    } else if model.shares == model.booted?.shares, mounts.states.values.contains(.missing) {
                        Button("Retry Missing Mounts") { mounts.request(retry: true) }
                    }
                }
            } header: {
                Text("Shared folders")
            } footer: {
                if !model.shares.isEmpty {
                    Text("Close open files in Linux before changing access.").font(.callout).foregroundStyle(.secondary)
                }
            }
            USBSection(socket: model.booted != nil && model.target.id == Machines.current.id ? Bundled.usbSocket : nil)
        }
        .formStyle(.grouped).scrollContentBackground(.hidden)
        .task(id: [model.target.id] + (model.booted?.shares.map(\.name) ?? [])) {
            await mounts.observe(model.booted?.shares ?? [])
        }
    }
}

/// These preferences are shared across machines.
struct IntegrationsTab: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        Form {
            Section("Clipboard") {
                Toggle("Mac to Linux", isOn: $model.clipToLinux)
                Toggle("Linux to Mac", isOn: $model.clipToMac)
            }
            Section {
                Toggle("Forward Linux ports to localhost", isOn: $model.forwardPorts)
                Toggle("Open Linux links and shared files on the Mac", isOn: $model.openOnMac)
            } header: {
                Text("Network and Finder")
            } footer: {
                Text("Port forwarding requires shared networking and ports 1024 or higher.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if model.openOnMac {
                Section {
                    if model.macApps.isEmpty {
                        Text("No apps selected").foregroundStyle(.secondary)
                    }
                    ForEach(model.macApps) { app in
                        HStack {
                            Image(nsImage: NSWorkspace.shared.icon(forFile: app.url.path)).resizable().frame(width: 22, height: 22)
                            Text(app.name)
                            Spacer()
                            Button {
                                MacApps.remove(app.id)
                                model.macApps = MacApps.all
                            } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless).help("Remove")
                            .accessibilityLabel("Remove \(app.name)")
                        }
                    }
                    Button("Add App…") { model.addApp(in: NSApp.keyWindow) }
                } header: {
                    Text("Mac apps")
                } footer: {
                    Text("Apps appear in Linux at next startup.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            Section {
                Toggle("Show Linux notifications on the Mac", isOn: $model.noticesOnMac)
                Toggle("Control Music and Spotify from Linux", isOn: $model.mediaInLinux)
            } header: {
                Text("Notifications and media")
            }
            if Bundled.isBundle {
                Section {
                    HStack {
                        VStack(alignment: .leading) {
                            Text("Command-line tool")
                            Text(model.commandFailure ?? (model.commandInstalled
                                ? "Installed at \(Bundled.commandLink.path)."
                                : "Installs at \(Bundled.commandLink.path)"))
                                .font(.callout).foregroundStyle(model.commandFailure == nil ? Color.secondary : Color.red)
                        }
                        Spacer()
                        Button(model.commandInstalled ? "Install Again" : "Install") {
                            model.commandFailure = Bundled.installCommand()
                            model.commandInstalled = Bundled.commandInstalled
                        }
                    }
                } header: {
                    Text("Terminal")
                } footer: {
                    Text("Run underlay in Terminal to open a Linux shell.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped).scrollContentBackground(.hidden)
    }
}

struct GeneralTab: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        Form {
            Section("Underlay") {
                Toggle("Open at login", isOn: $model.startAtLogin)
                Toggle("Show toolbar in full screen", isOn: $model.edgeBar)
            }
            Section("Linux") {
                Toggle("Use the Mac’s time zone", isOn: $model.followTimeZone)
                Toggle("Match the Mac’s scroll direction", isOn: $model.followScrolling)
                Toggle("Put the Mac to sleep when Linux suspends", isOn: $model.guestSleepsMac)
            }
            Section("Diagnostics") {
                Toggle("Show frame statistics", isOn: $model.hud)
                LabeledContent("Logs") {
                    Button("Show in Finder") { model.onLogs() }
                }
            }
        }
        .formStyle(.grouped).scrollContentBackground(.hidden)
    }
}

/// Whose each connected display is: for every machine (the app's
/// settings), or for one, which follows those unless it has its own. The
/// arrangement is the one made in System Settings, drawn to scale; a
/// display is given over by a click on it or by its row.
struct DisplaysTab: View {
    @ObservedObject var model: SettingsModel
    /// Only a machine page links back to the app-wide defaults.
    var openDefaults: (() -> Void)? = nil
    private var machine: Bool { openDefaults != nil }

    private var displays: [ConnectedDisplay] { machine ? model.displays : model.defaultDisplays }
    /// The machine's page while the machine follows the app's settings.
    private var following: Bool { machine && !model.ownDisplays }

    private func give(_ d: ConnectedDisplay, to owner: Owner) {
        model.give(d.id, to: owner, defaults: !machine)
    }

    private func arrangement(in size: CGSize) -> some View {
        let frames = displays.map(\.screen.frame)
        let all = frames.reduce(frames.first ?? .zero) { $0.union($1) }
        let k = all.width > 0 && all.height > 0
            ? min((size.width - 24) / all.width, (size.height - 24) / all.height) : 1
        let ox = (size.width - all.width * k) / 2, oy = (size.height - all.height * k) / 2
        return ZStack(alignment: .topLeading) {
            ForEach(displays) { d in
                let f = d.screen.frame
                let linux = d.owner == .linux
                Button {
                    give(d, to: d.owner.other)
                } label: {
                    VStack(spacing: 2) {
                        Text(d.name).font(.system(size: 11, weight: .medium)).lineLimit(1)
                        Text(linux ? "Linux" : "macOS").font(.system(size: 10))
                    }
                    .padding(.horizontal, 4)
                    .frame(width: max(f.width * k - 4, 1), height: max(f.height * k - 4, 1))
                    .foregroundStyle(linux ? Brand.accent : Color.secondary)
                    .background(RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(linux ? Brand.accent.opacity(0.16) : Color.primary.opacity(0.06)))
                    .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(linux ? Brand.accent : Color.primary.opacity(0.3), lineWidth: 1.5))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!choice || following)
                .accessibilityLabel("\(d.name), \(linux ? "Linux" : "macOS")")
                .accessibilityHint("Gives the display to the other system")
                // AppKit's y grows upwards from the main screen's bottom.
                .offset(x: ox + (f.minX - all.minX) * k + 2, y: oy + (all.maxY - f.maxY) * k + 2)
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
    }

    private func owner(_ d: ConnectedDisplay) -> Binding<Owner> {
        Binding(get: { d.owner }, set: { give(d, to: $0) })
    }

    /// With one display, switching systems takes over the same screen.
    private var choice: Bool { displays.count > 1 }

    var body: some View {
        Form {
            if let openDefaults {
                Section {
                    Toggle("Use display defaults", isOn: Binding(get: { !model.ownDisplays },
                                                                  set: { model.setOwnDisplays(!$0) }))
                    Button("Edit Display Defaults", action: openDefaults)
                } footer: {
                    if model.ownDisplays {
                        Text("New displays still use the defaults.").font(.callout).foregroundStyle(.secondary)
                    }
                }
            }
            Section {
                GeometryReader { g in arrangement(in: g.size) }
                    .frame(height: 170)
                    .listRowInsets(EdgeInsets())
                if choice { ForEach(displays) { d in
                    Picker(selection: owner(d)) {
                        Text("Linux").tag(Owner.linux)
                        Text("macOS").tag(Owner.mac)
                    } label: {
                        Text(d.name)
                        let m = Screens.mode(d.screen)
                        Text(verbatim: "\(m.width) × \(m.height)")
                    }
                    .pickerStyle(.segmented)
                    .disabled(following)
                } }
            } footer: {
                Text(choice
                     ? "Arrange displays in macOS System Settings."
                     : "Connect another display to use Linux and macOS side by side.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if !machine { Section {
                Picker("Default for new displays", selection: $model.newDisplayOwner) {
                    Text("Linux").tag(Owner.linux)
                    Text("macOS").tag(Owner.mac)
                }
                if choice { LabeledContent("Switch this display between Linux and macOS") { Chord(key: "D") } }
            } }
        }
        .formStyle(.grouped).scrollContentBackground(.hidden)
    }
}

struct KeysTab: View {
    @ObservedObject var model: SettingsModel

    private func key(_ chord: String, _ what: String) -> some View {
        LabeledContent(what) { Chord(key: chord) }
    }

    var body: some View {
        Form {
            Section {
                key("H", "Switch between Linux and the Mac")
                key(",", "Settings")
                key("S", "Suspend Linux")
                key("R", "Restart Linux")
                key("Q", "Power off Linux")
                key("D", "Switch this display between Linux and macOS")
                key("F", "Show frame statistics")
            } header: {
                Text("Keyboard shortcuts")
            } footer: {
                Text("Hold ⌃⌥⌘ in Linux to show these shortcuts.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped).scrollContentBackground(.hidden)
    }
}
