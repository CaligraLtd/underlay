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
    @Published var shares: [SharedFolder] { didSet { edit { $0.shares = shares } } }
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
        let now = Screens.connected(machine: target.id == Machines.current.id ? Machines.current : target)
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

    var needsRestart: Bool { booted.map { $0 != machine } ?? false }

    /// Once a second while the window shows. Only what changed is set:
    /// setting a published value redraws the window whether or not it
    /// differs.
    func refresh() {
        refreshDisplays()
        let currentBridges = LAN.available
        if bridges != currentBridges { bridges = currentBridges }
        let keys = Permissions.keys
        if keys != keysAllowed { keysAllowed = keys }
        let mic = AVCaptureDevice.authorizationStatus(for: .audio)
        if mic != microphone { microphone = mic }
        let used = target.diskUsedBytes
        if used != diskUsed { diskUsed = used }
        let h = d.bool(forKey: "hud")
        if h != hud { hud = h }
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

    var body: some View {
        if model.needsRestart {
            Card {
                HStack(spacing: 12) {
                    Image(systemName: "arrow.clockwise").foregroundStyle(Theme.accent)
                    Text("Restart Linux to apply saved changes.").font(.system(size: 13))
                    Spacer()
                    Button("Restart Linux…") {
                        if Ask.text("Restart Linux?", "Save any open work in Linux first.", button: "Restart") != nil {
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
                        Text(m.direct ? "Runs on Underlay's kernel, which the app keeps current."
                             : "Underlay's kernel and packages come with the app. pacman -Syu installs them.")
                    }
                }
                LabeledContent {
                    Slider(value: $model.cpus, in: 1...Double(model.maxCPUs), step: 1).frame(width: 190)
                    Text("\(Int(model.cpus))").monospacedDigit().frame(width: 44, alignment: .trailing)
                } label: {
                    Text("Processors")
                    Text("Of \(model.maxCPUs) on this Mac")
                }
                LabeledContent {
                    Slider(value: $model.memoryGB, in: 2...Double(max(4, model.maxMemoryGB - 2)), step: 1).frame(width: 190)
                    Text("\(Int(model.memoryGB)) GB").monospacedDigit().frame(width: 44, alignment: .trailing)
                } label: {
                    Text("Memory")
                    Text("Of \(model.maxMemoryGB) GB on this Mac. Linux takes memory only as it needs it.")
                }
                LabeledContent {
                    Stepper("\(model.diskGB) GB", value: $model.diskGB, in: model.minDiskGB...4096, step: 16)
                } label: {
                    Text("Disk")
                    Text("\(Config.gigabytes(model.diskUsed)) used on the Mac. The disk grows as Linux stores data.")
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
                             ? "Switch to the shared network or start the bridge before starting Linux."
                             : "Linux joins the local network directly. Other devices can reach its services. Requires the updated Linux agent. Localhost forwarding is off.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
                if model.target.direct && (SettingsModel.canNest || model.nested) {
                    Toggle(isOn: $model.nested) {
                        Text("Nested virtualization")
                        Text(SettingsModel.canNest
                             ? "Run virtual machines inside Linux with KVM. This can slow down the guest."
                             : "Turn this off to start Linux on this Mac.")
                    }
                }
            }
            // Arch's alone so far: the others start without the
            // initramfs that asks for the key.
            if !model.target.direct {
                if model.target.id == Machines.current.id {
                    EncryptionSection(model: model)
                } else {
                    Section("Encryption") {
                        Text("Start this machine to manage encryption.").foregroundStyle(.secondary)
                    }
                }
            }
        }
        .formStyle(.grouped).scrollContentBackground(.hidden)
    }
}

/// The disk's encryption: what it is, and the way to it.
private struct EncryptionSection: View {
    @ObservedObject var model: SettingsModel
    @ObservedObject var lock = DiskLock.shared
    @State private var asking = false
    @State private var first = ""
    @State private var second = ""

    private var room: Int64 { DiskLock.roomNeeded(diskBytes: Int64(model.diskGB) << 30, usedBytes: Int64(model.diskUsed)) }

    var body: some View {
        Section("Encryption") {
            switch lock.state {
            case .unknown:
                Text("Available while Linux is running.").foregroundStyle(.secondary)
            case .plain:
                LabeledContent {
                    Button("Encrypt…") { asking = true }.disabled(room > DiskLock.roomFree)
                } label: {
                    Text("The disk is not encrypted")
                    Text(room > DiskLock.roomFree
                        ? "Encryption rewrites the whole disk once and needs \(Config.gigabytes(UInt64(room))) free on the Mac while it runs."
                        : "An encrypted disk opens with Touch ID on this Mac, or with its passphrase.")
                }
            case .preparing:
                LabeledContent { ProgressView().controlSize(.small) } label: { Text("Getting Linux ready to encrypt…") }
            case .pending:
                LabeledContent {
                    Button("Restart Linux") { model.onRestart() }
                } label: {
                    Text("The disk will be encrypted at the next start")
                    Text("Takes about a minute per 50 GB. Linux starts when it's done.")
                }
            case .encrypting(let percent):
                LabeledContent {
                    ProgressView(value: Double(percent), total: 100).frame(width: 190)
                } label: {
                    Text("Encrypting, \(percent)%")
                    Text("Linux starts when it's done. If interrupted, encryption continues at the next start.")
                }
            case .encrypted:
                LabeledContent {
                    if lock.hasKey { Button("Forget This Mac's Key") { lock.forgetKey() } }
                } label: {
                    Text("The disk is encrypted")
                    Text(lock.hasKey
                        ? "Opens with Touch ID on this Mac. Without Touch ID, or on another Mac, use the passphrase."
                        : "This Mac has no key for it, so the passphrase is needed at each start.")
                }
            case .failed(let why):
                LabeledContent {
                    Button("Encrypt…") { asking = true }
                } label: {
                    Text("The disk could not be encrypted")
                    Text(why)
                }
            }
        }
        .sheet(isPresented: $asking) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Choose a passphrase for the disk").font(.headline)
                Text("You need it when Touch ID isn't available or on another Mac. It can't be recovered: without it or this Mac's key, the disk's contents are lost.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                SecureField("Passphrase", text: $first)
                SecureField("Again", text: $second)
                HStack {
                    Spacer()
                    Button("Cancel") { asking = false; first = ""; second = "" }.keyboardShortcut(.cancelAction)
                    Button("Encrypt") {
                        lock.encrypt(passphrase: first)
                        asking = false; first = ""; second = ""
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(first.count < 8 || first != second)
                }
            }
            .padding(20).frame(width: 380)
        }
    }
}

struct SharingTab: View {
    @StateObject private var mounts = ShareMounts()
    @ObservedObject var model: SettingsModel

    var body: some View {
        Form {
            Section {
                if model.shares.isEmpty {
                    Text("Choose which folders on this Mac Linux can access.").foregroundStyle(.secondary)
                }
                ForEach($model.shares) { $share in
                    HStack {
                        Image(systemName: "folder")
                        VStack(alignment: .leading) {
                            Text((share.path as NSString).abbreviatingWithTildeInPath)
                            Text("/mnt/mac/\(share.name)").font(.callout.monospaced()).foregroundStyle(.secondary)
                            if let text = mounts.description(share, booted: model.booted?.shares) {
                                Text(text).font(.callout).foregroundStyle(.secondary)
                            }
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
                    }
                }
                ForEach(model.booted?.shares ?? []) { old in
                    if !model.shares.contains(where: { $0.path == old.path && $0.name == old.name }) {
                        VStack(alignment: .leading) {
                            Text((old.path as NSString).abbreviatingWithTildeInPath)
                            Text(old.readOnly ? "Read access ends on restart" : "Read and write access ends on restart")
                                .font(.callout).foregroundStyle(.secondary)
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
                Text("Folders appear under /mnt/mac. Changes take effect at the next start. Until then, Linux keeps its current access.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            CameraSection(machineID: model.target.id)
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
                Toggle("Copy on the Mac, paste in Linux", isOn: $model.clipToLinux)
                Toggle("Copy in Linux, paste on the Mac", isOn: $model.clipToMac)
            }
            Section {
                Toggle("Forward Linux servers to localhost", isOn: $model.forwardPorts)
                Toggle("Let Linux open links and files on the Mac", isOn: $model.openOnMac)
            } header: {
                Text("Network and Finder")
            } footer: {
                Text("Servers on port 1024 and above in Linux are reachable at localhost on this Mac. In Linux, mac-open opens links in your Mac browser and shows shared files in Finder. Takes effect at the next start.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if model.openOnMac {
                Section {
                    if model.macApps.isEmpty {
                        Text("No Mac apps added.").foregroundStyle(.secondary)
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
                        }
                    }
                    Button("Add App…") { model.addApp(in: NSApp.keyWindow) }
                } header: {
                    Text("Mac apps")
                } footer: {
                    Text("Each appears in Linux's app launcher and opens on the Mac. ⌃⌥⌘H switches back. Takes effect at the next start.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            Section {
                Toggle(isOn: $model.noticesOnMac) {
                    Text("Show Linux notifications on the Mac")
                    Text("While you're using the Mac. Click one to switch to Linux.")
                }
                Toggle(isOn: $model.mediaInLinux) {
                    Text("Control Mac music from Linux")
                    Text("Linux's media controls play and pause Spotify and Music. macOS asks for permission once for each app.")
                }
                Toggle(isOn: $model.touchID) {
                    Text("Use Touch ID for sudo, password prompts and the lock screen")
                    Text(Touch.available
                        ? "Covers sudo, system prompts and the lock screen. To type the password instead, dismiss the Touch ID prompt."
                        : "Touch ID isn't set up on this Mac, so Linux asks for its password.")
                }
                .disabled(!Touch.available && !model.touchID)
            } header: {
                Text("Notifications, media and Touch ID")
            }
            if Bundled.isBundle {
                Section {
                    HStack {
                        VStack(alignment: .leading) {
                            Text("The underlay command")
                            Text(model.commandFailure ?? (model.commandInstalled
                                ? "Installed at \(Bundled.commandLink.path)."
                                : "Not installed. Installing creates a link at \(Bundled.commandLink.path)."))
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
                    Text("In Terminal on the Mac, underlay opens a shell in Linux and underlay COMMAND runs one command. Pipes work in both directions.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped).scrollContentBackground(.hidden)
    }
}

struct FollowsTab: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        Form {
            Section {
                Toggle("Open Underlay when I log in", isOn: $model.startAtLogin)
                Toggle(isOn: $model.edgeBar) {
                    Text("Top bar in Linux")
                    Text("Move the pointer to the top edge of the screen to show a bar for switching to the Mac.")
                }
            }
            Section {
                Toggle(isOn: $model.followTimeZone) {
                    Text("Time zone")
                    Text("Linux follows the Mac's time zone.")
                }
                Toggle(isOn: $model.followScrolling) {
                    Text("Scroll direction")
                    Text("Follow the Mac's scroll direction.")
                }
                Toggle(isOn: $model.guestSleepsMac) {
                    Text("Sleep")
                    Text("Suspending Linux also puts the Mac to sleep. When the Mac sleeps, Linux is always suspended.")
                }
            } footer: {
                Text("Battery, displays and trackpad size always follow the Mac.")
                    .font(.callout).foregroundStyle(.secondary)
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
    /// The machine's page, not the app's.
    var machine = false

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
            if machine {
                Section {
                    Toggle("Use the displays in Settings", isOn: Binding(get: { !model.ownDisplays },
                                                                       set: { model.setOwnDisplays(!$0) }))
                } footer: {
                    Text(model.ownDisplays
                         ? "This machine keeps its own choice of displays. Displays it has no choice for follow Settings."
                         : "This machine shows on the displays chosen in Settings, as every machine does by default.")
                        .font(.callout).foregroundStyle(.secondary)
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
                     ? "When Linux and macOS each have a display, the pointer and keyboard move between them at the shared edge. Arrange displays in System Settings."
                     : "Switch between Linux and macOS on this display. Connect another to use both side by side.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if !machine { Section {
                Picker("New displays go to", selection: $model.newDisplayOwner) {
                    Text("Linux").tag(Owner.linux)
                    Text("macOS").tag(Owner.mac)
                }
                if choice { LabeledContent("Hand this display to the other system") { Chord(key: "D") } }
            } footer: {
                Text("For every machine. A machine can keep its own on its Displays tab.")
                    .font(.callout).foregroundStyle(.secondary)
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
                key("D", "Hand this display to the other system")
                key("F", "Show frame statistics")
            } header: {
                Text("Underlay's shortcuts")
            } footer: {
                Text("All other shortcuts go to Linux. Hold ⌃⌥⌘ to see this list.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Section("Permissions") {
                LabeledContent {
                    if model.keysAllowed {
                        Label("Allowed", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    } else {
                        Button("Allow") { Permissions.askKeys() }
                    }
                } label: {
                    Text("System shortcuts")
                    Text("Send ⌘Tab, ⌘Space and Mission Control keys to Linux. macOS lists this under Accessibility.")
                }
                LabeledContent {
                    switch model.microphone {
                    case .authorized:
                        Label("Allowed", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    case .notDetermined:
                        Button("Allow") {
                            AVCaptureDevice.requestAccess(for: .audio) { _ in
                                DispatchQueue.main.async { model.refresh() }
                            }
                        }
                    default:
                        Button("Open System Settings") { Permissions.openMicrophoneSettings() }
                    }
                } label: {
                    Text("Microphone")
                    Text("For Linux apps that record.")
                }
            }
        }
        .formStyle(.grouped).scrollContentBackground(.hidden)
    }
}

struct AdvancedTab: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $model.hud) {
                    Text("Frame statistics")
                    Text("Shows frame rate and dropped frames in a corner of the screen.")
                }
            }
            Section {
                LabeledContent {
                    Button("Show in Finder") { model.onLogs() }
                } label: {
                    Text("Logs")
                    Text("Linux's console and Underlay's own log.")
                }
                LabeledContent {
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([Bundled.disk]) }
                } label: {
                    Text("Disk")
                    Text((Bundled.disk.path as NSString).abbreviatingWithTildeInPath)
                }
            }
        }
        .formStyle(.grouped).scrollContentBackground(.hidden)
    }
}
