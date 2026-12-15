import SwiftUI

/// A single lifetime for preferences shared by every machine, including
/// the empty library. Opening Settings never selects or creates a disk.
final class AppPreferences: ObservableObject {
    private let d = UserDefaults.standard
    var onPrefs: () -> Void = {}
    var onHUD: () -> Void = {}
    var onLogs: () -> Void = {}
    var onDisplays: () -> Void = {}

    @Published var clipToLinux: Bool { didSet { Config.clipboardToLinux = clipToLinux } }
    @Published var clipToMac: Bool { didSet { Config.clipboardToMac = clipToMac } }
    @Published var forwardPorts: Bool { didSet { Config.forwardPorts = forwardPorts } }
    @Published var openOnMac: Bool { didSet { Config.openOnMac = openOnMac } }
    @Published var macApps = MacApps.all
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

    @Published private(set) var access = RequiredAccess.current()
    /// As the app's settings have them, for every machine without its own.
    @Published var defaultDisplays = Screens.connected(defaults: true)
    @Published var newDisplayOwner = Screens.newOwner { didSet { Screens.newOwner = newDisplayOwner } }

    init() {
        let flag = { (key: String, value: Bool) in UserDefaults.standard.object(forKey: key) as? Bool ?? value }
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

    func give(_ display: String, to owner: Owner) {
        Screens.setDefaultOwner(owner, of: display)
        defaultDisplays = Screens.connected(defaults: true)
        onDisplays()
    }

    func refresh() {
        let all = Screens.connected(defaults: true)
        if !ConnectedDisplay.same(all, defaultDisplays) { defaultDisplays = all }
        let h = d.bool(forKey: "hud")
        if h != hud { hud = h }
    }

    func refreshPermissions() {
        setAccess(.current())
    }

    func setAccess(_ now: RequiredAccess) {
        if now != access { access = now }
    }

    func addApp(in window: NSWindow?) {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = true
        panel.prompt = "Add"
        panel.message = "Choose Mac apps to show in the Linux launcher."
        let add = { [weak self] (r: NSApplication.ModalResponse) in
            guard r == .OK, let self else { return }
            panel.urls.forEach(MacApps.add)
            self.macApps = MacApps.all
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: add) } else { add(panel.runModal()) }
    }
}

extension ConnectedDisplay {
    static func same(_ a: [ConnectedDisplay], _ b: [ConnectedDisplay]) -> Bool {
        a.map(\.id) == b.map(\.id) && a.map(\.owner) == b.map(\.owner) && a.map(\.screen.frame) == b.map(\.screen.frame)
    }
}

/// These preferences are shared across machines.
struct IntegrationsTab: View {
    @ObservedObject var model: AppPreferences

    var body: some View {
        SettingsPage {
            SettingsGroup("Clipboard") {
                Toggle("Mac to Linux", isOn: $model.clipToLinux)
                Toggle("Linux to Mac", isOn: $model.clipToMac)
            }
            SettingsGroup("Network") {
                Toggle(isOn: $model.forwardPorts) {
                    Text("Forward Linux ports to localhost")
                    Text("Applies to ports 1024 and above on the shared network.")
                }
            }
            SettingsGroup("Mac apps") {
                Toggle("Open Linux links and shared files on the Mac", isOn: $model.openOnMac)
                if model.openOnMac {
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
                    LabeledContent("Show Mac apps in the Linux launcher") {
                        Button("Add App…") { model.addApp(in: NSApp.keyWindow) }
                    }
                }
            }
            SettingsGroup("Notifications and media") {
                Toggle("Show Linux notifications on the Mac", isOn: $model.noticesOnMac)
                Toggle(isOn: $model.mediaInLinux) {
                    Text("Control Music and Spotify from Linux")
                    Text("Share the track title, artist and album with Linux.")
                }
            }

        }
    }
}

struct GeneralTab: View {
    @ObservedObject var model: AppPreferences

    var body: some View {
        SettingsPage {
            SettingsGroup("On this Mac") {
                Toggle("Open Underlay at login", isOn: $model.startAtLogin)
                Toggle("Show the toolbar in full screen", isOn: $model.edgeBar)
            }
            SettingsGroup("All machines") {
                Toggle("Use the Mac’s time zone", isOn: $model.followTimeZone)
                Toggle("Match the Mac’s scroll direction", isOn: $model.followScrolling)
                Toggle("Put the Mac to sleep when Linux suspends", isOn: $model.guestSleepsMac)
            }
            if Bundled.isBundle {
                SettingsGroup("Terminal") {
                    HStack {
                        VStack(alignment: .leading) {
                            Text("Linux shell command")
                            Text(model.commandFailure ?? (model.commandInstalled
                                ? "Installed at \(Bundled.commandLink.path)."
                                : "Installs at \(Bundled.commandLink.path)"))
                                .font(.callout).foregroundStyle(model.commandFailure == nil ? Color.secondary : Color.red)
                        }
                        Spacer()
                        Button(model.commandInstalled ? "Reinstall" : "Install") {
                            model.commandFailure = Bundled.installCommand()
                            model.commandInstalled = Bundled.commandInstalled
                        }
                    }
                }
            }
            SettingsGroup("Diagnostics") {
                Toggle("Show frame statistics", isOn: $model.hud)
                LabeledContent("Logs") {
                    Button("Show in Finder") { model.onLogs() }
                }
            }
        }
    }
}

/// Keep the in-guest overlay and the library's shortcut reference in sync.
enum GuestShortcut: String {
    case switchSystem = "H", settings = ",", display = "D", statistics = "F"
    case suspend = "S", restart = "R", power = "Q"

    static let navigation: [Self] = [.switchSystem, .settings, .display, .statistics]
    static let machine: [Self] = [.suspend, .restart, .power]

    var title: String {
        switch self {
        case .switchSystem: "Switch between Linux and macOS"
        case .settings: "Open Settings"
        case .display: "Switch the display under the pointer"
        case .statistics: "Toggle Frame Statistics"
        case .suspend: "Suspend"
        case .restart: "Restart"
        case .power: "Power Off"
        }
    }

    var keys: Keys { Keys(keys: ["⌃", "⌥", "⌘", rawValue]) }
}

struct KeysTab: View {
    let practice: (() -> Void)?

    private func group(_ title: String, _ shortcuts: [GuestShortcut], practice: (() -> Void)? = nil) -> some View {
        SettingsGroup(title, link: practice == nil ? nil : "Practice Switching", action: practice) {
            ForEach(shortcuts, id: \.self) { shortcut in
                LabeledContent {
                    shortcut.keys
                } label: {
                    Text(shortcut.title)
                    if shortcut == .display { Text("Requires multiple displays in full screen.") }
                }
            }
        }
    }

    var body: some View {
        SettingsPage {
            group("Navigation", GuestShortcut.navigation, practice: practice)
            group("Machine", GuestShortcut.machine)
        }
    }
}
