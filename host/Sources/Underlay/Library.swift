// The library owns machine selection and the active guest. Preferences
// share the detail pane and leave the inspected machine in place.
// An explicit handoff is required before starting another machine.
import AppKit
import SwiftUI
import Combine

/// The questions the app asks in an alert.
enum Ask {
    static func prepare(_ alert: NSAlert) {
        alert.layout()
        alert.window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        alert.window.level = .modalPanel
        if let field = alert.accessoryView as? NSSecureTextField {
            alert.window.initialFirstResponder = field
        }
    }

    @discardableResult
    static func run(_ alert: NSAlert) -> NSApplication.ModalResponse {
        guard let app = NSApp.delegate as? App else { return alert.runModal() }
        app.beginDialog()
        defer { app.endDialog() }
        NSApp.activate(ignoringOtherApps: true)
        prepare(alert)
        return alert.runModal()
    }

    static func text(_ title: String, _ text: String, field: String? = nil, button: String, destructive: Bool = false) -> String? {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.addButton(withTitle: button).hasDestructiveAction = destructive
        alert.addButton(withTitle: "Cancel")
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        if let field {
            input.stringValue = field
            alert.accessoryView = input
            alert.window.initialFirstResponder = input
        }
        guard run(alert) == .alertFirstButtonReturn else { return nil }
        return input.stringValue
    }

    static func failed(_ what: String, _ error: Error) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = what
        alert.informativeText = error.localizedDescription
        run(alert)
    }
}

final class LibraryModel: ObservableObject {
    enum Tab: Int, CaseIterable {
        case overview, sharing, resources, displays, snapshots, storage

        var title: String { ["Overview", "Sharing", "Configure", "Displays", "Snapshots", "Storage"][rawValue] }
    }

    enum Pane { case machine, settings }
    enum Run { case off, starting, running, suspended, stopping }

    /// What the sheet for a new Linux has in it.
    struct Draft {
        var distro = Distro.arch
        var image: URL?
        var desktop = Desktop.plasma
        var name = FirstAccount.nameProblem(NSUserName()) == nil ? NSUserName() : ""
        var password = ""
        var again = ""
        var autologin = true
        var encrypt = false
        var hardware: Hardware?

        struct Hardware {
            var cpus = max(2, ProcessInfo.processInfo.activeProcessorCount - 2)
            var memoryGB = max(2, Int(ProcessInfo.processInfo.physicalMemory >> 31))
            var diskGB = Machine.defaultDiskGB
        }

        func acceptsDiskKey(_ key: DiskCreation?) -> Bool {
            if image != nil { return key == nil }
            return encrypt == (key != nil)
        }

        /// Why the account will not do; "" when it is only unfinished.
        var problem: String? {
            if image != nil { return nil }
            if let why = FirstAccount.nameProblem(name) { return why }
            if password.isEmpty { return "" }
            if password.utf8.count > 1024 { return "Use a shorter password (up to 1,024 bytes)." }
            if password.contains("\0") { return "The password contains an unsupported character." }
            if password.contains(where: \.isNewline) { return "Remove the line break from the password." }
            if password != again { return again.isEmpty ? "" : "The passwords don’t match." }
            return nil
        }
    }

    /// A Linux being made: its disk first, then its own first start.
    struct Setup {
        enum Phase: Equatable { case disk, cancelling, firstBoot, failed(String) }

        var machine: String
        var source: String
        var desktop: Desktop
        var imported: Bool
        var phase = Phase.disk
        var progress = 0.0
        var status = "Getting ready"
        var automatic = true
        var boot = FirstBoot.booting
        var installLog: String?

        // Retrying keeps the machine id. Bind the callbacks to this one
        // write, too, until the worker returns (including after cancel).
        private(set) var writer: UUID?

        mutating func beginWrite() -> UUID? {
            guard writer == nil else { return nil }
            switch phase {
            case .disk, .failed: break
            case .firstBoot, .cancelling: return nil
            }
            let id = UUID()
            writer = id
            phase = .disk
            progress = 0
            status = "Preparing the disk"
            return id
        }

        mutating func finishWrite(_ id: UUID) -> Bool {
            guard writer == id else { return false }
            writer = nil
            return true
        }
    }

    // Only missing shortcut access warrants a warning. A user may
    // intentionally leave the camera and microphone off.
    var readAccess: () -> RequiredAccess? = RequiredAccess.current
    @Published private(set) var missingAccess: RequiredAccess?

    var needsShortcutAccess: Bool { missingAccess?.keys == false }

    func refreshAccess() {
        let now = readAccess()
        if let now { preferences.setAccess(now) }
        let missing = now.flatMap { $0.granted ? nil : $0 }
        if missingAccess != missing { missingAccess = missing }
    }

    @Published var machines: [Machine] = []
    /// The machine being dragged to a new place in the list.
    @Published var dragging: String?
    @Published var selected: String?
    @Published var pane = Pane.machine
    @Published var sidebarVisible = false
    var toggleSidebar: () -> Void = {}
    @Published var tab = Tab.overview
    enum SettingsTab: CaseIterable {
        case general, integrations, displays, shortcuts
        var title: String {
            switch self {
            case .general: "General"
            case .integrations: "Integrations"
            case .displays: "Display Defaults"
            case .shortcuts: "Shortcuts"
            }
        }

    }
    @Published var settingsTab = SettingsTab.general
    /// The machine this run of the app has a guest for, and how it is.
    @Published var guest: String?
    @Published var run = Run.off
    @Published var draft = Draft()
    enum Provisioning { case distribution, configuration }
    @Published private(set) var provisioning: Provisioning?
    var asking: Bool { provisioning != nil }
    @Published var setup: Setup?
    @Published var previews: [String: NSImage] = [:]
    @Published private(set) var practice: ShortcutPractice?

    func stagePractice() {
        guard staged else { return }
        practice = ShortcutPractice(replay: false)
    }

    func replayShortcut() {
        guard !asking, setup == nil else { return }
        practice = ShortcutPractice(replay: true)
    }

    func finishPractice(_ session: ShortcutPractice, success: Bool, defaults: UserDefaults = .standard) {
        guard practice === session, session.replay || success else { return }
        if success {
            guard session.state.released else { return }
            if !staged { defaults.set(true, forKey: ShortcutPractice.preference) }
        }
        session.end()
        practice = nil
    }

    @Published var snapshots: [DiskSnapshot] = []
    let preferences = AppPreferences()
    /// Settings wired to this process and its guest.
    @Published private(set) var settings: SettingsModel?
    /// The active editor stays wired to the guest. Inspecting a different
    /// machine never redirects that guest's controls or restart action.
    @Published private var otherSettings: SettingsModel?
    var editor: SettingsModel? { selected == current ? settings : otherSettings }
    /// The machine this process boots.
    private(set) var current: String?

    func neighbor(of id: String, offset: Int) -> String? {
        guard let index = machines.firstIndex(where: { $0.id == id }),
              machines.indices.contains(index + offset) else { return nil }
        return machines[index + offset].id
    }

    func shift(_ id: String, offset: Int) {
        guard let neighbor = neighbor(of: id, offset: offset),
              let index = machines.firstIndex(where: { $0.id == neighbor }) else { return }
        move(id, to: index)
        dropped()
    }
    let offered = Distro.offered
    /// Pictures of the window are being taken: nothing is read from disk.
    var staged = false
    private var afterCancellation: (() -> Void)?
    private var account: FirstAccount?
    private var diskCreation: DiskCreation?

    /// Start the current machine with the screen, or behind the library
    /// for a first start; go to the running one; and the rest.
    var onStart: () -> Void = {}
    var onStartBehind: (FirstAccount?) -> Void = { _ in }
    var onGo: () -> Void = {}
    var onStop: () -> Void = {}
    var onSuspend: () -> Void = {}
    var onRestart: () -> Void = {}
    /// Power the guest off, if one runs, and open the app again on this
    /// machine with these arguments.
    var onReopen: (Machine, [String]) -> Void = { _, _ in }
    var wire: (SettingsModel) -> Void = { _ in }
    /// Ask for the guest's screen as it is now, into `previews`.
    var onPicture: () -> Void = {}
    /// The guest of this run, as the app has it.
    var state: () -> (guest: String?, run: Run) = { (nil, .off) }

    /// For pictures of the window: what it shows, with nothing behind it.
    func stage(_ machines: [Machine], selected: String?, guest: String? = nil, run: Run = .off, setup: Setup? = nil) {
        staged = true
        readAccess = { nil }
        refreshAccess()
        practice = nil
        sidebarVisible = machines.count > 1
        self.machines = machines
        self.selected = selected
        self.guest = guest
        self.run = run
        self.setup = setup
        current = selected
        pane = .machine
        provisioning = nil
        settings = chosen.map { SettingsModel(target: $0) }
    }

    var chosen: Machine? { machines.first { $0.id == selected } }
    var editable: Bool { selected != nil && editor?.target.id == selected && setup == nil }
    var running: Machine? { run == .off ? nil : machines.first { $0.id == guest } }

    func load() {
        guard !staged else { return }
        refreshAccess()
        Machines.prune(keeping: setup?.machine)
        reload()
        if let guest, current == nil {
            // Opened over a running guest: its machine is the current one.
            current = guest
            makeSettings()
        }
        let wanted = guest ?? UserDefaults.standard.string(forKey: "machine")
        select(machines.first { $0.id == wanted }?.id ?? machines.first?.id)
    }

    func reload() {
        guard !staged else { return }
        let all = Machines.all.filter { $0.installed || $0.id == setup?.machine }
        // Not under a drag: the list then is in the order being made.
        if all != machines, dragging == nil { machines = all }
        for m in all where previews[m.id] == nil {
            if let image = NSImage(contentsOf: m.preview) { previews[m.id] = image }
        }
        if let s = selected, !all.contains(where: { $0.id == s }) { select(all.first?.id) }
    }

    /// A machine dragged in the list goes to `to`; the others close up.
    func move(_ id: String, to: Int) {
        guard let from = machines.firstIndex(where: { $0.id == id }) else { return }
        let to = max(0, min(machines.count - 1, to))
        guard to != from else { return }
        withAnimation(.easeOut(duration: 0.15)) {
            machines.move(fromOffsets: IndexSet(integer: from), toOffset: to > from ? to + 1 : to)
        }
    }

    /// The drag is over: the list's order is the one kept.
    func dropped() {
        dragging = nil
        guard !staged else { return }
        Machines.order = machines.map(\.id)
    }

    func select(_ id: String?) {
        if selected != id { tab = .overview }
        selected = id
        pane = .machine
        guard let id, !staged else { return }
        if guest == nil, setup == nil || setup?.machine == id, current != id {
            Machines.use(id)
            current = id
            makeSettings()
        }
        otherSettings = id != current ? chosen.map { SettingsModel(target: $0) } : nil
        if !editable { tab = .overview }
        snapshots = chosen?.snapshots ?? []
    }

    /// Settings never retarget the machine being inspected. Only an
    /// explicit action from a guest window should select the running VM.
    func showSettings(_ section: SettingsTab? = nil) {
        guard !asking, practice == nil else { return }
        if let section { settingsTab = section }
        else if settingsTab == .shortcuts { settingsTab = .general }
        preferences.refreshCommand()
        pane = .settings
    }

    func showMachine(_ destination: Tab? = nil, fromGuest: Bool = false) {
        guard !asking, practice == nil else { return }
        if fromGuest, let guest { select(guest) }
        if let destination, editable { tab = destination }
        pane = .machine
    }

    private func makeSettings() {
        let s = SettingsModel()
        wire(s)
        settings = s
    }

    /// Once a second while the window shows.
    func refresh() {
        guard !staged else { return }
        refreshAccess()
        // A drag let go of outside the list says nothing: it is over once
        // no button is held.
        if dragging != nil, NSEvent.pressedMouseButtons == 0 { dropped() }
        let now = state()
        if now.guest != guest { guest = now.guest }
        if now.run != run { run = now.run }
        reload()
        preferences.refresh()
        settings?.refresh()
        otherSettings?.refresh()
        refreshPreview()
    }

    func refreshPreview() {
        guard run == .running || run == .starting, let guest, selected == guest,
              pane == .machine, !asking else { return }
        if let setup {
            guard setup.machine == guest, setup.phase == .firstBoot else { return }
        } else if tab != .overview { return }
        onPicture()
    }

    // MARK: Starting and stopping

    func start() {
        guard let m = chosen, setup == nil else { return }
        if guest == m.id, run != .off { return onGo() }
        if let r = running {
            guard Ask.text("Start \(m.name)?", "Save your work in \(r.name) first. Only one machine can run at a time.", button: "Power Off and Start") != nil else { return }
            return onReopen(m, ["--start"])
        }
        if guest != nil { return onReopen(m, ["--start"]) }
        guest = m.id
        run = .starting
        if let automatic = m.pendingAutologin, let desktop = m.desktop.flatMap(Desktop.init(name:)) {
            setup = Setup(machine: m.id, source: m.kind?.source ?? m.name, desktop: desktop,
                          imported: false, phase: .firstBoot, automatic: automatic)
            onStartBehind(nil)
        } else {
            onStart()
        }
    }

    func powerOff() {
        run = .stopping
        onStop()
    }

    // MARK: A new Linux

    var canOpenPicker: Bool {
        practice == nil && !asking && setup == nil && (!machines.isEmpty || pane == .settings)
    }

    func cancelNew() {
        provisioning = nil
        draft = Draft()
    }

    func backToDistributions() {
        guard provisioning == .configuration, draft.image == nil else { return }
        provisioning = .distribution
    }

    func new(_ distro: Distro? = nil, image: URL? = nil) {
        guard provisioning != .configuration else { return }
        guard setup == nil else { return }
        pane = .machine
        refreshAccess()
        // Browsing distributions must leave a running machine alone. Only
        // hand off the chosen source, before collecting any credentials.
        guard distro != nil || image != nil else {
            provisioning = .distribution
            return
        }
        if let guest, let active = machines.first(where: { $0.id == guest }) {
            if running != nil {
                guard Ask.text("Power off \(active.name)?", "Save your work before setting up another machine. Only one machine can run at a time.",
                               button: "Power Off and Continue") != nil else { return }
            }
            if let image { onReopen(active, ["--new-image", image.path]) }
            else if let distro { onReopen(active, ["--new-distro", distro.rawValue]) }
            return
        }
        var d = image == nil && provisioning == .distribution ? draft : Draft()
        let next = distro ?? offered.first ?? .arch
        if d.distro != next || !next.desktops.contains(d.desktop) { d.desktop = next.desktops[0] }
        d.distro = next
        d.image = image
        draft = d
        provisioning = .configuration
    }

    func chooseImage(in window: NSWindow?) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Use"
        panel.message = "Choose a raw or qcow2 disk image of an arm64 Linux system. Underlay makes a copy and leaves the original unchanged."
        let use = { [weak self] (r: NSApplication.ModalResponse) in
            guard r == .OK, let url = panel.url else { return }
            self?.new(image: url)
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: use) } else { use(panel.runModal()) }
    }

    func create(encryption: DiskCreation? = nil, resources: (cpus: Int, memoryMiB: Int)? = nil) {
        guard practice == nil, provisioning != .distribution, setup == nil, guest == nil, draft.problem == nil, draft.acceptsDiskKey(encryption) else { return }
        refreshAccess()
        let d = draft
        diskCreation = d.image == nil ? encryption : nil
        let m = Machines.create(name: d.image == nil ? d.distro.short : "Linux")
        Machines.use(m.id)
        current = m.id
        Machines.update {
            if let hardware = d.hardware {
                $0.cpus = hardware.cpus
                $0.memoryMiB = hardware.memoryGB * 1024
                $0.diskGiB = hardware.diskGB
            } else if let resources {
                $0.cpus = resources.cpus
                $0.memoryMiB = resources.memoryMiB
            }
            $0.distro = d.image == nil ? d.distro.rawValue : nil
            $0.desktop = d.image == nil ? "\(d.desktop)" : nil
            $0.importing = d.image?.path
            $0.pendingAutologin = d.image == nil ? d.autologin : nil
        }
        // A disk image of the user's has its own account.
        makeSettings()
        account = d.image != nil ? nil : FirstAccount(name: d.name, password: d.password, autologin: d.autologin,
                                                      desktop: d.desktop, host: Machines.current.hostName, distro: d.distro)
        draft = Draft()
        provisioning = nil
        setup = Setup(machine: m.id, source: d.image == nil ? d.distro.source : "the disk image",
                      desktop: d.image == nil ? d.desktop : .none, imported: d.image != nil)
        reload()
        selected = m.id
        tab = .overview
        pane = .machine
        prepare()
    }

    func prepare() {
        guard var s = setup, current == s.machine, guest == nil, let write = s.beginWrite() else { return }
        setup = s
        ImageBuild.begin()
        let encryption = diskCreation
        var shown = ""
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            do {
                try Bundled.prepareDisk(encryption: encryption) { fraction, status in
                    // A report per megabyte; the window needs one per change.
                    let text = "\(Int(fraction * 100)) \(status)"
                    guard text != shown else { return }
                    shown = text
                    DispatchQueue.main.async { [self] in
                        guard setup?.writer == write, setup?.phase == .disk else { return }
                        setup?.progress = fraction
                        setup?.status = status
                    }
                }
                DispatchQueue.main.async { [self] in
                    guard setup?.finishWrite(write) == true else { return }
                    guard setup?.phase == .disk else { return discardCancelled() }
                    reload()
                    makeSettings()
                    guest = setup?.machine
                    run = .starting
                    if let encryption { DiskLock.shared.created(encryption) }
                    diskCreation = nil
                    let first = account
                    account = nil
                    if setup?.imported == true {
                        // It asks for its account on its own console.
                        setup = nil
                    } else {
                        setup?.phase = .firstBoot
                        setup?.automatic = first?.autologin ?? true
                    }
                    onStartBehind(first)
                }
            } catch {
                DispatchQueue.main.async { [self] in
                    guard setup?.finishWrite(write) == true else { return }
                    guard setup?.phase == .disk else { return discardCancelled() }
                    setup?.phase = .failed(error.localizedDescription)
                }
            }
        }
    }

    /// The guest's first start has set itself up.
    func setupDone(machine: String) {
        guard setup?.phase == .firstBoot, setup?.machine == machine, guest == machine,
              current == machine, run != .stopping else { return }
        // The driver reported at boot predates the package install.
        Machines.update {
            $0.pendingAutologin = nil
            if setup?.desktop != Desktop.none { $0.mesa = nil }
        }
        Bridge.post("mesa-refresh", [])
        // Desktop installation can add polkit and screen locker PAM files
        // after the agent first asks for the Mac's preferences.
        Touch.shared.resend()
        setup = nil
        reload()
        NSApp.requestUserAttention(.informationalRequest)
    }

    /// Closing the library while copying must not exit mid-write. A disk
    /// that has already booted belongs to the user and is never discarded.
    func cancelWriteBeforeQuit(_ done: @escaping () -> Void) -> Bool {
        guard setup?.writer != nil else { return false }
        afterCancellation = done
        cancelSetup()
        return true
    }

    func cancelSetup() {
        guard let s = setup, s.phase != .firstBoot, s.phase != .cancelling else { return }
        account = nil
        diskCreation = nil
        setup?.phase = .cancelling
        if s.phase == .disk {
            ImageBuild.cancel()
        } else {
            discardCancelled()
        }
    }

    // The builder uses Machines.current throughout. Keep it selected until
    // the worker has stopped writing, even if a copy was already in flight.
    private func discardCancelled() {
        guard let s = setup, s.phase == .cancelling, s.writer == nil else { return }
        setup = nil
        current = nil
        settings = nil
        Machines.discard(s.machine)
        reload()
        select(machines.first?.id)
        let done = afterCancellation
        afterCancellation = nil
        done?()
    }

    // MARK: Looking after one

    func rename() {
        guard let m = chosen, let name = Ask.text("Rename \(m.name)", "The Linux hostname will stay the same.",
                                                  field: m.name, button: "Rename") else { return }
        Machines.rename(m.id, to: name)
        Machines.renamed()
        reload()
    }

    func duplicate() {
        guard let m = chosen else { return }
        refreshAccess()
        do { _ = try Machines.duplicate(m.id) } catch { Ask.failed("Couldn’t duplicate \(m.name)", error) }
        reload()
    }

    func delete() {
        guard let m = chosen, guest != m.id, setup?.machine != m.id else { return }
        let own = m.attachedDisks.filter { m.ownFile($0.url) != nil }.count
        let kept = m.attachedDisks.count - own
        var text = "This permanently deletes the disk (\(Config.gigabytes(m.diskUsedBytes))) and all snapshots."
        if own > 0 { text += own == 1 ? " The additional disk made for it is deleted too." : " The \(own) additional disks made for it are deleted too." }
        if kept > 0 { text += kept == 1 ? " The disk image attached from elsewhere is kept." : " The \(kept) disk images attached from elsewhere are kept." }
        guard Ask.text("Delete \(m.name)?", text, button: "Delete", destructive: true) != nil else { return }
        do { try Machines.delete(m.id) } catch { Ask.failed("Couldn’t delete \(m.name)", error); return }
        if current == m.id { current = nil; settings = nil }
        previews[m.id] = nil
        reload()
        select(machines.first?.id)
    }

    func takeSnapshot() {
        guard let m = chosen, let name = Ask.text("Take a snapshot of \(m.name)", "Name this copy of the disk.",
                                                  field: "Snapshot", button: "Take Snapshot") else { return }
        do { try m.takeSnapshot(named: name) } catch { Ask.failed("Couldn’t take the snapshot", error) }
        snapshots = m.snapshots
    }

    func restore(_ s: DiskSnapshot) {
        guard let m = chosen, Ask.text("Restore \(s.name)?", "This replaces the disk for \(m.name). Changes to the system disk since this snapshot will be lost. Additional disks stay current.",
                                       button: "Restore", destructive: true) != nil else { return }
        do { try m.restore(s) } catch { Ask.failed("Couldn’t restore \(m.name)", error) }
    }

    func delete(_ s: DiskSnapshot) {
        guard let m = chosen, Ask.text("Delete the snapshot \(s.name)?", "The current disk for \(m.name) will stay unchanged.", button: "Delete",
                                       destructive: true) != nil else { return }
        m.delete(s)
        snapshots = m.snapshots
    }
}

// MARK: The window

private enum Layout {
    static let size = NSSize(width: 680, height: 580)
    static let sidebar: CGFloat = 222
    static let minimum = NSSize(width: 660, height: 550)
    static func minimumWidth(sidebarVisible: Bool) -> CGFloat {
        sidebarVisible ? 870 : minimum.width
    }
}

final class LibraryWindow: NSObject, NSWindowDelegate {
    let model = LibraryModel()
    let window: NSWindow
    var onClose: () -> Void = {}
    private var firstShow = true

    override init() {
        window = NSWindow(contentRect: NSRect(origin: .zero, size: Layout.size),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        super.init()
        window.title = "Underlay"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.backgroundColor = Theme.inkNS
        // Keep the title bar reachable even on a short display.
        let host = NSHostingController(rootView: LibraryView(model: model, window: window))
        host.sizingOptions = []
        window.contentViewController = host
        window.setContentSize(Layout.size)
        window.contentMinSize = Layout.minimum
        // Wherever it was left, it comes to the Space that is in front.
        window.collectionBehavior = [.moveToActiveSpace]
        window.delegate = self
        if !window.setFrameUsingName("Library", force: true) { window.center() }
        fitToScreen()
        window.setFrameAutosaveName("Library")
        model.toggleSidebar = { [weak self] in
            guard let self else { return }
            self.setSidebar(!self.model.sidebarVisible)
        }
    }

    private func setSidebar(_ visible: Bool) {
        guard model.sidebarVisible != visible else { return }
        var frame = window.frame
        model.sidebarVisible = visible
        updateMinimum()
        let change = visible ? Layout.sidebar : -Layout.sidebar
        frame.size.width = max(Layout.minimum.width, frame.width + change)
        frame.origin.x -= change / 2
        if let screen = window.screen { frame = WindowPlacement.fit(frame, in: screen.visibleFrame) }
        window.setFrame(frame, display: true)
    }

    var isVisible: Bool { window.isVisible }
    var hasSheet: Bool { window.attachedSheet != nil }

    func show() {
        model.refresh()
        if firstShow {
            firstShow = false
            if model.machines.count > 1 && !model.sidebarVisible {
                if window.frame.width >= Layout.minimum.width + Layout.sidebar { model.sidebarVisible = true }
                else { setSidebar(true) }
            }
        }
        if window.isMiniaturized { window.deminiaturize(nil) }
        fitToScreen()
        window.makeKeyAndOrderFront(nil)
    }

    private func updateMinimum() {
        guard let visible = (window.screen ?? NSScreen.main)?.visibleFrame else { return }
        let minimum = Layout.minimumWidth(sidebarVisible: model.sidebarVisible)
        window.contentMinSize = NSSize(width: min(minimum, visible.width), height: min(Layout.minimum.height, visible.height))
    }

    private func fitToScreen() {
        guard let screen = window.screen ?? NSScreen.main else { return }
        if !screen.visibleFrame.intersects(window.frame) { window.center() }
        let visible = screen.visibleFrame
        updateMinimum()
        let next = WindowPlacement.fit(window.frame, in: visible)
        if next != window.frame { window.setFrame(next, display: false) }
    }

    func windowDidChangeScreen(_ notification: Notification) { fitToScreen() }
    func windowWillClose(_ notification: Notification) {
        if let practice = model.practice, practice.replay { model.finishPractice(practice, success: false) }
        onClose()
    }
}

private struct LibraryView: View {
    @ObservedObject var model: LibraryModel
    let window: NSWindow
    private let tick = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        GeometryReader { area in
            let width = max(Layout.minimumWidth(sidebarVisible: model.sidebarVisible), area.size.width)
            let height = max(Layout.minimum.height, area.size.height)
            AppScrollView([.horizontal, .vertical]) {
                contents.frame(width: width, height: height, alignment: .top)
            }
        }
        .background(Theme.ink)
        .tint(Theme.accent)
        .ignoresSafeArea()
        .onChange(of: model.machines.count) { old, new in
            if !model.staged, (old > 1) != (new > 1), model.sidebarVisible != (new > 1) { model.toggleSidebar() }
        }
        .onReceive(tick) { _ in if window.isVisible, !window.isMiniaturized { model.refresh() } }
    }

    @ViewBuilder private var contents: some View {
        if let practice = model.practice {
            ShortcutPracticePage(practice: practice, window: window) { success in
                model.finishPractice(practice, success: success)
            }
        } else {
            library
        }
    }

    private var library: some View {
        ZStack {
            Group {
                if model.machines.isEmpty && model.pane == .machine {
                    Welcome(model: model, window: window)
                } else {
                    HStack(spacing: 0) {
                        if model.sidebarVisible && !model.machines.isEmpty {
                            Sidebar(model: model)
                            Divider()
                        }
                        if model.pane == .settings {
                            AppSettings(model: model, settings: model.preferences)
                        } else if let setup = model.setup, setup.machine == model.selected {
                            SetupPage(model: model, setup: setup).id(setup.machine)
                                .padding(.top, model.sidebarVisible ? 0 : 20)
                        } else if let machine = model.chosen {
                            MachinePage(model: model, machine: machine)
                        }
                    }
                }
            }
            .disabled(model.asking)
            .accessibilityHidden(model.asking)
            if model.asking {
                Color(hex: 0x08090B).opacity(0.6).onTapGesture {}
                if model.provisioning == .distribution {
                    Welcome(model: model, window: window).background(Theme.ink)
                } else {
                    NewLinux(model: model)
                }
            }
        }

    }
}

private struct SettingsButton: View {
    @ObservedObject var model: LibraryModel

    var body: some View {
        let selected = model.pane == .settings && model.settingsTab != .shortcuts
        Button { model.showSettings() } label: {
            Image(systemName: "gearshape")
                .frame(width: 26, height: 26)
                .background(selected ? Theme.accentSoft : .clear, in: Circle())
        }
        .help("Settings (⌘,)").accessibilityLabel("Settings")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct Sidebar: View {
    @ObservedObject var model: LibraryModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Spacer()
                Button(action: model.toggleSidebar) { Image(systemName: "sidebar.left") }
                    .buttonStyle(.borderless).help("Hide Machines").accessibilityLabel("Hide Machines")
            }.frame(height: 34)
            Text("Machines").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary).padding(.leading, 10)
            if model.machines.isEmpty {
                Spacer()
            } else {
                ScrollViewReader { scroller in
                    AppScrollView {
                        MachineRows(model: model).padding(.bottom, 6)
                    }
                    .onChange(of: model.selected) { _, id in
                        guard let id else { return }
                        withAnimation(.easeOut(duration: 0.15)) { scroller.scrollTo(id) }
                    }
                }
            }
            HStack {
                Button { model.new() } label: { Label("New Machine", systemImage: "plus") }
                    .disabled(!model.canOpenPicker)
                Spacer()
                SettingsButton(model: model)
            }.buttonStyle(.borderless).padding(8)
        }
        .padding(12)
        .frame(width: Layout.sidebar, alignment: .topLeading)
        .background(.regularMaterial)
    }
}

struct MachineRows: View {
    @ObservedObject var model: LibraryModel
    @FocusState private var focused: String?

    private func step(from id: String, offset: Int, reorder: Bool) -> KeyPress.Result {
        guard let next = model.neighbor(of: id, offset: offset) else { return .ignored }
        if reorder {
            model.shift(id, offset: offset)
        } else {
            focused = next
            model.select(next)
        }
        return .handled
    }

    private func state(_ m: Machine) -> (String, Badge.Tone) {
        if let setup = model.setup, setup.machine == m.id {
            return setup.needsAttention ? ("Needs attention", .off) : ("Setting up", .busy)
        }
        guard model.guest == m.id else { return ("Off", .off) }
        switch model.run {
        case .off: return ("Off", .off)
        case .starting: return ("Starting", .busy)
        case .running: return ("Running", .on)
        case .suspended: return ("Suspended", .busy)
        case .stopping: return ("Powering off", .busy)
        }
    }

    /// One row and the gap after it, as the first row measures.
    @State private var pitch: CGFloat = 53
    /// Where the dragged row started, and how far it is drawn from the
    /// place the list now gives it, so it stays under the pointer.
    @State private var start = 0
    @State private var lift: CGFloat = 0

    /// Dragging a row up or down the list moves it there.
    private func reorder(_ id: String) -> some Gesture {
        // Measured in the window: the row itself moves under the drag.
        DragGesture(minimumDistance: 6, coordinateSpace: .global)
            .onChanged { v in
                if model.dragging != id {
                    model.dragging = id
                    start = model.machines.firstIndex { $0.id == id } ?? 0
                }
                model.move(id, to: start + Int((v.translation.height / pitch).rounded()))
                let now = model.machines.firstIndex { $0.id == id } ?? start
                lift = v.translation.height - CGFloat(now - start) * pitch
            }
            .onEnded { _ in
                withAnimation(.easeOut(duration: 0.15)) { lift = 0 }
                model.dropped()
            }
    }

    private func label(_ m: Machine, selected: Bool, word: String, tone: Badge.Tone) -> some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        return HStack(spacing: 10) {
            DistroMark(distro: m.distro, size: 32)
            VStack(alignment: .leading, spacing: 3) {
                Text(m.name).font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.text).lineLimit(1)
                Text(word).font(.system(size: 11.5)).foregroundStyle(Theme.text2)
            }
            Spacer(minLength: 0)
            if tone != .off { Circle().fill(tone == .on ? Theme.green : Theme.accent).frame(width: 7, height: 7) }
        }
        .padding(.horizontal, 10).padding(.vertical, 9)
        .background(selected ? Theme.line : .clear, in: shape)
        // Draw focus inside the row so the scroll view can't clip it.
        .overlay {
            if focused == m.id { shape.strokeBorder(Theme.accent, lineWidth: 1.5) }
        }
        .contentShape(Rectangle())
    }

    private func row(_ m: Machine) -> some View {
        let selected = model.pane == .machine && model.selected == m.id
        let (word, tone) = state(m)
        // A button would keep the mouse to itself and prevent dragging.
        return label(m, selected: selected, word: word, tone: tone)
            .onTapGesture { model.select(m.id) }
            .gesture(reorder(m.id))
            .focusable().focusEffectDisabled()
            .focused($focused, equals: m.id)
            .onKeyPress(keys: [.upArrow, .downArrow]) { key in
                step(from: m.id, offset: key.key == .upArrow ? -1 : 1, reorder: key.modifiers.contains(.option))
            }
            .onKeyPress(.space) { model.select(m.id); return .handled }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(m.name)
            .accessibilityValue(word)
            .accessibilityHint("Use arrow keys to select and Option with arrow keys to reorder.")
            .accessibilityAction(named: "Move up") { model.shift(m.id, offset: -1) }
            .accessibilityAction(named: "Move down") { model.shift(m.id, offset: 1) }
            .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction { model.select(m.id) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(model.machines) { m in
                let dragging = model.dragging == m.id
                row(m)
                    .id(m.id)
                    .background(GeometryReader { g in
                        Color.clear.onAppear { if m.id == model.machines.first?.id { pitch = g.size.height + 3 } }
                    })
                    .offset(y: dragging ? lift : 0)
                    .scaleEffect(dragging ? 1.02 : 1)
                    .shadow(color: .black.opacity(dragging ? 0.35 : 0), radius: 8, y: 3)
                    .zIndex(dragging ? 1 : 0)
            }
        }
    }
}

/// A page's top: what it is, how it is, and what can be done.
struct PageHead<Actions: View>: View {
    let distro: String?
    let name: String
    let line: String
    let badge: (String, Badge.Tone)?
    @ViewBuilder var actions: Actions

    var body: some View {
        HStack(spacing: 14) {
            DistroMark(distro: distro, size: 44)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 10) {
                    Text(name).font(.system(size: 21, weight: .bold)).foregroundStyle(Theme.text).lineLimit(1).help(name)
                    if let badge { Badge(text: badge.0, tone: badge.1) }
                }
                Text(line).font(.system(size: 13)).foregroundStyle(Theme.text2).lineLimit(1)
            }
            Spacer(minLength: 12)
            HStack(spacing: 8) { actions }.fixedSize()
        }
    }
}

private struct MachinePage: View {
    @ObservedObject var model: LibraryModel
    let machine: Machine

    private var mine: Bool { model.guest == machine.id && model.run != .off }

    private var badge: (String, Badge.Tone) {
        guard mine else { return ("Off", .off) }
        switch model.run {
        case .starting: return ("Starting", .busy)
        case .suspended: return ("Suspended", .busy)
        case .stopping: return ("Powering off", .busy)
        default: return ("Running", .on)
        }
    }

    private var blocked: Bool { mine ? model.run == .stopping : model.setup != nil }
    private var action: String {
        if mine { return model.run == .suspended ? "Resume Linux" : "Open Linux" }
        return machine.pendingAutologin == nil ? "Start Linux" : "Resume Setup"
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                if !model.sidebarVisible {
                    Button(action: model.toggleSidebar) { Image(systemName: "sidebar.left") }
                        .help("Show Machines").accessibilityLabel("Show Machines")
                    Button { model.new() } label: { Image(systemName: "plus") }
                        .help("New Machine").accessibilityLabel("New Machine").disabled(!model.canOpenPicker)
                    SettingsButton(model: model)
                }
                if model.tab != .overview && model.editable {
                    Button { model.tab = model.tab == .resources || model.tab == .snapshots ? .overview : .resources } label: {
                        Image(systemName: "chevron.left")
                    }.accessibilityLabel("Back").keyboardShortcut(.cancelAction)
                    Text(model.tab.title).font(.headline).fixedSize()
                    Text(machine.name).foregroundStyle(.secondary).lineLimit(1)
                    Spacer()
                } else {
                    if !model.sidebarVisible { Text("Underlay").font(.headline) }
                    Spacer()
                    Button { model.tab = .snapshots } label: { Label("Snapshots", systemImage: "clock.arrow.circlepath") }
                        .disabled(!model.editable)
                    Button { model.tab = .resources } label: { Label("Configure", systemImage: "slider.horizontal.3") }
                        .disabled(!model.editable)
                    Divider().frame(height: 18)
                    actions
                }
            }
            .buttonStyle(.borderless).foregroundStyle(Theme.text)
            .padding(.leading, model.sidebarVisible ? 20 : 88).padding(.trailing, 18).frame(height: 60)
            if model.tab == .overview || !model.editable {
                overview
            } else if let editor = model.editor {
                Divider()
                VStack(spacing: 14) {
                    RestartNote(preferences: model.preferences, model: editor, machineName: machine.name)
                    switch model.tab {
                    case .sharing: SharingTab(preferences: model.preferences, model: editor)
                    case .resources, .storage: MachineTab(model: editor, destination: $model.tab, running: mine)
                    case .displays: DisplaysTab(model: editor, openDefaults: { model.showSettings(.displays) })
                    case .snapshots: SnapshotsPage(model: model, machine: machine, mine: mine)
                    case .overview: EmptyView()
                    }
                }.padding(20)
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private var actions: some View {
        Menu {
            if mine, model.run == .running, model.setup == nil {
                Button("Suspend Linux") { model.onSuspend() }
                Divider()
            }
            if mine {
                Button("Power Off") { model.powerOff() }.disabled(model.run == .stopping)
                Divider()
            }
            Button("Rename") { model.rename() }
            Button("Duplicate") { model.duplicate() }.disabled(mine || model.setup != nil)
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([machine.disk]) }
            Divider()
            Button("Delete", role: .destructive) { model.delete() }.disabled(mine)
        } label: {
            Image(systemName: "ellipsis")
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).frame(width: 32, height: 32)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.raised))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Theme.edge, lineWidth: 1))
        .help("Machine Actions").accessibilityLabel("Machine Actions")
    }

    private var overview: some View {
        VStack(spacing: 12) {
            Button { model.start() } label: {
                ScreenPreview(image: model.previews[machine.id], distro: machine.distro, dimmed: !mine, fit: true)
                    .overlay(alignment: .bottomLeading) {
                        if !mine, model.previews[machine.id] != nil {
                            Text("Last session").font(.caption).padding(8).background(.regularMaterial, in: Capsule()).padding(12)
                        }
                    }
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain).disabled(blocked).accessibilityLabel(action).help(action)
            PageHead(distro: machine.distro, name: machine.name, line: machine.summary, badge: badge) {
                Button { model.start() } label: {
                    Label(action, systemImage: mine && model.run != .suspended ? "arrow.up.right" : "play.fill")
                }.ubutton(.primary, .large).keyboardShortcut(.defaultAction).disabled(blocked)
            }.padding(.horizontal, 6).padding(.vertical, 8)
            if let mesa = machine.oldMesa {
                let version = Machine.oldestMesa.map(String.init).joined(separator: ".")
                Note((mesa == "none" ? "Vulkan driver missing. " : "Update Mesa. ") + "Install Mesa " + version + " or later for accelerated graphics.")
            }
            if !mine, model.setup == nil, let running = model.running {
                HStack {
                    Note("Starting \(machine.name) will shut down \(running.name).")
                    Spacer()
                    Button("Open " + running.name) { model.onGo() }.buttonStyle(.borderless).disabled(model.run == .stopping)
                }
            }
            if model.needsShortcutAccess {
                ShortcutAccess()
            }
        }.padding(.horizontal, 16).padding(.bottom, 14)
    }
}

struct PlatformChoice: View {
    let machine: Machine
    @State private var state: PlatformState?

    init(machine: Machine) {
        self.machine = machine
        _state = State(initialValue: try? PlatformState.read(machine.folder))
    }

    private func select(_ id: String?) {
        do {
            var next = try PlatformState.read(machine.folder)
            guard next.pending == nil else { throw PlatformFailure("Start the machine to finish recovery first.") }
            next.pinned = id
            next.failed = nil
            try next.save(machine.folder)
            state = next
        } catch { Ask.failed("Couldn’t change the Linux platform", error) }
    }

    var body: some View {
        Group {
            if let state, let active = state.active {
                let mode = state.failed != nil ? "Update failed. Kept the working platform." :
                    (state.pinned.map { "Pinned to \($0.prefix(10))." } ?? "Updates automatically.")
                Card {
                    CardRow(symbol: "cpu", title: "Kernel and guest tools (\(active.prefix(10)))", note: mode, first: true) {
                        Menu("Next boot") {
                            Button("Update automatically") { select(nil) }
                            Button("Pin current platform") { select(active) }
                            if let previous = state.previous {
                                Button("Roll back to \(previous.prefix(10))") {
                                    if Ask.text("Roll back the Linux platform?",
                                                "The previous kernel and tools will boot on a copy of the current disk. Your files stay current. Automatic updates will pause.",
                                                button: "Roll Back") != nil { select(previous) }
                                }
                            }
                        }.fixedSize().disabled(state.pending != nil)
                    }
                }
            }
        }
    }
}

private struct SnapshotsPage: View {
    @ObservedObject var model: LibraryModel
    let machine: Machine
    let mine: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Note(mine ? "Power off \(machine.name) to take or restore a snapshot." : "Snapshots include only the system disk. Additional disks and shared folders stay current.")
                }
                Spacer()
                Button { model.takeSnapshot() } label: { Label("Take Snapshot", systemImage: "plus") }
                    .ubutton(.secondary).disabled(mine)
            }
            if model.snapshots.isEmpty {
                Card {
                    VStack(spacing: 10) {
                        Image(systemName: "clock.arrow.circlepath").font(.system(size: 26)).foregroundStyle(Theme.text3)
                        Text("No snapshots").font(.system(size: 15, weight: .semibold))
                        Note("A snapshot lets you restore this disk after a change.")
                    }
                    .frame(maxWidth: .infinity).padding(.vertical, 40)
                }
            } else {
                AppScrollView {
                    Card {
                        ForEach(Array(model.snapshots.enumerated()), id: \.element.id) { i, s in
                            CardRow(symbol: "clock.arrow.circlepath", title: s.name, note: s.date.formatted(date: .abbreviated, time: .shortened), first: i == 0) {
                                Button("Restore") { model.restore(s) }.ubutton(.secondary, .small).disabled(mine)
                                Menu {
                                    Button("Delete Snapshot", role: .destructive) { model.delete(s) }
                                } label: { Image(systemName: "ellipsis") }
                                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                                .accessibilityLabel("Actions for " + s.name)
                            }
                        }
                    }
                }
            }
            Spacer(minLength: 0)
        }
    }
}

// MARK: The app's own settings

private struct AppSettings: View {
    @ObservedObject var model: LibraryModel
    @ObservedObject var settings: AppPreferences

    private var shortcuts: Bool { model.settingsTab == .shortcuts }
    private var hasSidebar: Bool { model.sidebarVisible && !model.machines.isEmpty }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                if !hasSidebar && !model.machines.isEmpty {
                    Button(action: model.toggleSidebar) { Image(systemName: "sidebar.left") }
                        .help("Show Machines").accessibilityLabel("Show Machines")
                }
                Button { model.showMachine() } label: {
                    Image(systemName: "chevron.left")
                }.keyboardShortcut(.cancelAction).accessibilityLabel("Back")
                Text(shortcuts ? "Keyboard Shortcuts" : "Settings").font(.headline)
                Spacer()
                if !shortcuts {
                    HStack(spacing: 20) {
                        ForEach([LibraryModel.SettingsTab.general, .integrations, .displays], id: \.self) { section in
                            let selected = model.settingsTab == section
                            Button { model.settingsTab = section } label: {
                                Text(section == .displays ? "Displays" : section.title)
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(selected ? Theme.text : Theme.text2)
                                    .fixedSize()
                                    .padding(.horizontal, 2)
                                    .frame(height: 60)
                                    .contentShape(Rectangle())
                                    .overlay(alignment: .bottom) {
                                        if selected {
                                            Capsule().fill(Theme.accent).frame(height: 2)
                                        }
                                    }
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(selected ? .isSelected : [])
                        }
                    }
                }
            }
            .buttonStyle(.borderless).foregroundStyle(Theme.text)
            .padding(.leading, hasSidebar ? 20 : 88).padding(.trailing, 22).frame(height: 60)
            Divider()
            VStack(spacing: 14) {
                if !shortcuts, let running = model.running, let editor = model.settings, running.id == editor.target.id {
                    RestartNote(preferences: model.preferences, model: editor, machineName: running.name)
                }
                Group {
                    switch model.settingsTab {
                    case .general: GeneralTab(model: settings)
                    case .integrations: IntegrationsTab(model: settings)
                    case .displays: DefaultDisplaysTab(model: settings)
                    case .shortcuts: KeysTab(practice: model.setup == nil ? model.replayShortcut : nil)
                    }
                }.id(model.settingsTab)
            }
            .frame(maxWidth: 760, maxHeight: .infinity, alignment: .top)
            .padding(20)
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}
