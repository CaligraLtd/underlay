// The library: the app's one window. Every Linux the app keeps is in its
// sidebar; the one chosen shows as it was left, with one button to start
// it or go to it, and its own settings in tabs beside that. A new Linux
// is asked for in one sheet and set up here, where it can be watched,
// while the Mac stays the user's. With no Linux yet the window asks which.
// The app's own settings are a page of the same window.
//
// One guest runs in a run of the app. Until it does, the machine chosen
// here is the current one (Machines.use), so its tabs change its own
// settings; once one runs, the others can be looked at and started, which
// powers the running one off and opens the app again on them.
import AppKit
import SwiftUI
import Combine

/// The questions the app asks in an alert.
enum Ask {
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
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        return input.stringValue
    }

    static func failed(_ what: String, _ error: Error) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = what
        alert.informativeText = error.localizedDescription
        alert.runModal()
    }
}

final class LibraryModel: ObservableObject {
    enum Tab: Int, CaseIterable {
        case overview, sharing, resources, displays, snapshots

        var title: String { ["Overview", "Sharing", "Resources", "Displays", "Snapshots"][rawValue] }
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
            if password.contains(where: \.isNewline) { return "The password can't contain a line break." }
            if password != again { return again.isEmpty ? "" : "The passwords don't match." }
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

    // A missing grant blocks provisioning, never access to an existing disk.
    var readAccess: () -> RequiredAccess? = RequiredAccess.current
    @Published private(set) var missingAccess: RequiredAccess?

    func refreshAccess() {
        let missing = readAccess().flatMap { $0.granted ? nil : $0 }
        if missingAccess != missing { missingAccess = missing }
    }

    private func canCreate() -> Bool {
        refreshAccess()
        guard missingAccess != nil else { return true }
        if !asking, !machines.isEmpty { showSettings(.permissions) }
        return false
    }

    @Published var machines: [Machine] = []
    /// The machine being dragged to a new place in the list.
    @Published var dragging: String?
    @Published var selected: String?
    @Published var pane = Pane.machine
    @Published var tab = Tab.overview
    enum SettingsTab: Int, CaseIterable {
        case general, permissions, integrations, displays, shortcuts
        var title: String {
            switch self {
            case .general: "General"
            case .permissions: "Permissions"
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
    @Published var asking = false
    @Published var setup: Setup?
    @Published var previews: [String: NSImage] = [:]
    @Published var tip = false
    @Published var snapshots: [DiskSnapshot] = []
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
        self.machines = machines
        self.selected = selected
        self.guest = guest
        self.run = run
        self.setup = setup
        current = selected
        pane = .machine
        asking = false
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
        guard !asking else { return }
        if settings == nil {
            if let id = guest ?? selected ?? machines.first?.id {
                if guest == nil { Machines.use(id) }
                current = id
                makeSettings()
            } else {
                // Machines.current creates a machine in an empty library.
                // Keep the preferences editor in memory until first setup.
                let prefs = SettingsModel(target: Machine(id: UUID().uuidString, name: "Underlay"))
                wire(prefs)
                settings = prefs
            }
        }
        if let section { settingsTab = section }
        pane = .settings
    }

    func showMachine(_ destination: Tab? = nil, fromGuest: Bool = false) {
        guard !asking else { return }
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
            guard Ask.text("Start \(m.name)?", "Only one machine runs at a time. \(r.name) will be powered off first.", button: "Power Off and Start") != nil else { return }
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

    func new(_ distro: Distro? = nil, image: URL? = nil) {
        guard setup == nil, canCreate() else { return }
        if let r = running {
            guard Ask.text("Create another machine?", "Only one machine runs at a time. \(r.name) will be powered off first.", button: "Power Off") != nil else { return }
            return onReopen(r, ["--new"])
        }
        if guest != nil, let m = machines.first(where: { $0.id == guest }) { return onReopen(m, ["--new"]) }
        var d = Draft()
        d.distro = distro ?? offered.first ?? .arch
        d.image = image
        d.desktop = d.distro.desktops[0]
        draft = d
        asking = true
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
        guard setup == nil, guest == nil, draft.problem == nil, draft.acceptsDiskKey(encryption), canCreate() else { return }
        let d = draft
        diskCreation = d.image == nil ? encryption : nil
        let m = Machines.create(name: d.image == nil ? d.distro.short : "Linux")
        Machines.use(m.id)
        current = m.id
        Machines.update {
            if let resources {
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
        asking = false
        setup = Setup(machine: m.id, source: d.image == nil ? d.distro.source : "the disk image",
                      desktop: d.image == nil ? d.desktop : .none, imported: d.image != nil)
        reload()
        selected = m.id
        pane = .machine
        tab = .overview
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
                        tip = false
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
        setup = nil
        tip = true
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
        guard let m = chosen, let name = Ask.text("Rename \(m.name)", "Changes the name in Underlay only. The hostname inside Linux stays the same.",
                                                  field: m.name, button: "Rename") else { return }
        Machines.rename(m.id, to: name)
        Machines.renamed()
        reload()
    }

    func duplicate() {
        guard let m = chosen, canCreate() else { return }
        do { _ = try Machines.duplicate(m.id) } catch { Ask.failed("Couldn't duplicate \(m.name)", error) }
        reload()
    }

    func delete() {
        guard let m = chosen, guest != m.id, setup?.machine != m.id else { return }
        guard Ask.text("Delete \(m.name)?", "This deletes its disk (\(Config.gigabytes(m.diskUsedBytes))), its snapshots and everything in them. You can't undo this.",
                       button: "Delete", destructive: true) != nil else { return }
        do { try Machines.delete(m.id) } catch { Ask.failed("Couldn't delete \(m.name)", error); return }
        if current == m.id { current = nil; settings = nil }
        previews[m.id] = nil
        reload()
        select(machines.first?.id)
    }

    func takeSnapshot() {
        guard let m = chosen, let name = Ask.text("Take a snapshot of \(m.name)", "Saves the disk as it is now. Uses space only for what changes afterwards.",
                                                  field: "Snapshot", button: "Take Snapshot") else { return }
        do { try m.takeSnapshot(named: name) } catch { Ask.failed("Couldn't take the snapshot", error) }
        snapshots = m.snapshots
    }

    func restore(_ s: DiskSnapshot) {
        guard let m = chosen, Ask.text("Restore \(s.name)?", "\(m.name) returns to how it was when this snapshot was taken. Changes since then are lost unless you take a snapshot first.",
                                       button: "Restore", destructive: true) != nil else { return }
        do { try m.restore(s) } catch { Ask.failed("Couldn't restore \(m.name)", error) }
    }

    func delete(_ s: DiskSnapshot) {
        guard let m = chosen, Ask.text("Delete the snapshot \(s.name)?", "The machine's current disk isn't affected.", button: "Delete",
                                       destructive: true) != nil else { return }
        m.delete(s)
        snapshots = m.snapshots
    }
}

// MARK: The window

private enum Layout {
    static let size = NSSize(width: 1040, height: 680)
    static let sidebar: CGFloat = 232
}

final class LibraryWindow: NSObject, NSWindowDelegate {
    let model = LibraryModel()
    let window: NSWindow
    var onClose: () -> Void = {}

    override init() {
        window = NSWindow(contentRect: NSRect(origin: .zero, size: Layout.size),
                          styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView], backing: .buffered, defer: false)
        super.init()
        window.title = "Underlay"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = Theme.inkNS
        // Keep the title bar reachable even on a short display.
        let host = NSHostingController(rootView: LibraryView(model: model, window: window))
        host.sizingOptions = []
        window.contentViewController = host
        window.setContentSize(Layout.size)
        window.contentMaxSize = Layout.size
        // Wherever it was left, it comes to the Space that is in front.
        window.collectionBehavior = [.moveToActiveSpace]
        window.delegate = self
        if !window.setFrameUsingName("Library", force: true) { window.center() }
        fitToScreen()
        window.setFrameAutosaveName("Library")
    }

    var isVisible: Bool { window.isVisible }

    func show() {
        model.refresh()
        if window.isMiniaturized { window.deminiaturize(nil) }
        fitToScreen()
        window.makeKeyAndOrderFront(nil)
    }

    private func fitToScreen() {
        guard let screen = window.screen ?? NSScreen.main else { return }
        if !screen.visibleFrame.intersects(window.frame) { window.center() }
        let ideal = NSRect(origin: window.frame.origin, size: Layout.size)
        let next = WindowPlacement.fit(ideal, in: screen.visibleFrame)
        if next != window.frame { window.setFrame(next, display: false) }
    }

    func windowDidChangeScreen(_ notification: Notification) { fitToScreen() }
    func windowWillClose(_ notification: Notification) { onClose() }
}

private struct LibraryView: View {
    @ObservedObject var model: LibraryModel
    let window: NSWindow
    private let tick = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        GeometryReader { area in
            let width = max(model.machines.isEmpty && model.pane == .machine ? 760 : 960, area.size.width)
            let height = max(model.machines.isEmpty ? 568 : 628, area.size.height)
            ScrollView([.horizontal, .vertical]) {
                contents.frame(width: width, height: height, alignment: .top)
            }
        }
        .background(Theme.ink)
        .tint(Theme.accent)
        .preferredColorScheme(.dark)
        .ignoresSafeArea()
        .onReceive(tick) { _ in if window.isVisible, !window.isMiniaturized { model.refresh() } }
    }

    private var contents: some View {
        ZStack {
            Group {
                if model.machines.isEmpty {
                    if model.pane == .settings, let settings = model.settings {
                        AppSettings(model: model, settings: settings)
                    } else if let missing = model.missingAccess {
                        AccessSetup(model: model, access: missing)
                    } else {
                        Welcome(model: model, window: window)
                    }
                } else {
                    HStack(spacing: 0) {
                        Sidebar(model: model)
                        Rectangle().fill(Theme.line).frame(width: 1)
                        Group {
                            if model.pane == .settings, let s = model.settings {
                                AppSettings(model: model, settings: s)
                            } else if let s = model.setup, s.machine == model.selected {
                                SetupPage(model: model, setup: s)
                            } else if let m = model.chosen {
                                MachinePage(model: model, machine: m)
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    }
                }
            }
            .disabled(model.asking)
            .accessibilityHidden(model.asking)
            if model.asking {
                Color(hex: 0x08090B).opacity(0.6).onTapGesture {}
                if let missing = model.missingAccess {
                    AccessSetup(model: model, access: missing)
                } else {
                    NewLinux(model: model)
                }
            }
        }

    }
}

private struct Sidebar: View {
    @ObservedObject var model: LibraryModel

    private func link(_ title: String, _ symbol: String, on: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol).font(.system(size: 12, weight: .medium)).frame(width: 16)
                Text(title).font(.system(size: 13, weight: .medium))
                Spacer(minLength: 0)
            }
            .foregroundStyle(on ? Theme.text : Theme.text2)
            .padding(.horizontal, 9).frame(height: 32)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(on ? Theme.raised : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    var body: some View {
        VStack(spacing: 0) {
            // However many machines, the list scrolls in the sidebar's
            // full height, under the window's buttons, and fades at its
            // edges rather than ending on a cut row. The window keeps its
            // size: a taller sidebar would push every page's top away.
            ScrollViewReader { scroller in
                ScrollView(.vertical) {
                    MachineRows(model: model)
                        .padding(.horizontal, 10).padding(.top, 50).padding(.bottom, 12)
                }
                .scrollIndicators(.never)
                .mask(VStack(spacing: 0) {
                    LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom).frame(height: 44)
                    Color.black
                    LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom).frame(height: 18)
                })
                .onChange(of: model.selected) { _, id in
                    guard let id else { return }
                    withAnimation(.easeOut(duration: 0.2)) { scroller.scrollTo(id) }
                }
            }
            VStack(alignment: .leading, spacing: 3) {
                if model.missingAccess != nil {
                    link("Review Permissions", "exclamationmark.triangle") { model.showSettings(.permissions) }
                }
                link("New Machine", "plus") { model.new() }.disabled(model.setup != nil)
                link("Settings", "gearshape", on: model.pane == .settings) { model.showSettings() }
            }
            .padding(.horizontal, 10).padding(.top, 6).padding(.bottom, 10)
        }
        .frame(width: Layout.sidebar)
        .frame(maxHeight: .infinity)
        .background(Theme.side)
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
            return setup.needsAttention ? ("Check setup", .off) : ("Setting up", .busy)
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
    @State private var pitch: CGFloat = 43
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

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(model.machines) { m in
                let on = model.pane == .machine && model.selected == m.id
                let (word, tone) = state(m)
                // Not a Button: a button keeps the mouse to itself, and a
                // row is also dragged to a new place.
                Group {
                    HStack(spacing: 10) {
                        DistroMark(distro: m.distro, size: 28)
                        VStack(alignment: .leading, spacing: 0) {
                            Text(m.name).font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.text).lineLimit(1)
                            Text(word).font(.system(size: 11.5)).foregroundStyle(Theme.text2)
                        }
                        Spacer(minLength: 0)
                        if tone != .off { Circle().fill(tone == .on ? Theme.green : Theme.accent).frame(width: 7, height: 7) }
                    }
                    .padding(.horizontal, 8).padding(.vertical, 5)
                    .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(on ? Theme.raised : .clear))
                    .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(on ? Theme.edge : .clear, lineWidth: 1))
                    .contentShape(Rectangle())
                }
                .onTapGesture { model.select(m.id) }
                .gesture(reorder(m.id))
                .focusable()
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
                .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
                .accessibilityAction { model.select(m.id) }
                .id(m.id)
                .background(GeometryReader { g in
                    Color.clear.onAppear { if m.id == model.machines.first?.id { pitch = g.size.height + 3 } }
                })
                .offset(y: model.dragging == m.id ? lift : 0)
                .scaleEffect(model.dragging == m.id ? 1.02 : 1)
                .shadow(color: .black.opacity(model.dragging == m.id ? 0.35 : 0), radius: 8, y: 3)
                .zIndex(model.dragging == m.id ? 1 : 0)
                .contextMenu {
                    Button("Rename…") { model.select(m.id); model.rename() }
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([m.disk]) }
                }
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
    var rename: (() -> Void)?
    @ViewBuilder var actions: Actions

    var body: some View {
        HStack(spacing: 14) {
            DistroMark(distro: distro, size: 44)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 10) {
                    Text(name).font(.system(size: 21, weight: .bold)).foregroundStyle(Theme.text).lineLimit(1)
                    if let rename {
                        Button(action: rename) { Image(systemName: "pencil").font(.system(size: 12, weight: .semibold)) }
                            .buttonStyle(.plain).foregroundStyle(Theme.text3).help("Rename").accessibilityLabel("Rename")
                            .padding(.leading, -4)
                    }
                    if let badge { Badge(text: badge.0, tone: badge.1) }
                }
                Text(line).font(.system(size: 13)).foregroundStyle(Theme.text2).lineLimit(1)
            }
            Spacer(minLength: 12)
            HStack(spacing: 8) { actions }
        }
    }
}

private struct TabBar: View {
    let titles: [String]
    @Binding var selection: Int

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 22) {
                ForEach(Array(titles.enumerated()), id: \.offset) { i, title in
                    Button { selection = i } label: {
                        Text(title).font(.system(size: 13, weight: i == selection ? .semibold : .medium))
                            .foregroundStyle(i == selection ? Theme.text : Theme.text2)
                            .padding(.bottom, 10)
                            .overlay(alignment: .bottom) { Rectangle().fill(i == selection ? Theme.accent : .clear).frame(height: 2) }
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(i == selection ? .isSelected : [])
                }
                Spacer(minLength: 0)
            }
            Rectangle().fill(Theme.line).frame(height: 1)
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

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            PageHead(distro: machine.distro, name: machine.name, line: machine.summary.replacingOccurrences(of: ", ", with: " with "),
                     badge: badge, rename: { model.rename() }) {
                Menu {
                    Button("Rename…") { model.rename() }
                    Button("Duplicate") { model.duplicate() }.disabled(mine)
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([machine.disk]) }
                    Divider()
                    Button("Delete…", role: .destructive) { model.delete() }.disabled(mine)
                } label: {
                    Image(systemName: "ellipsis")
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).frame(width: 32, height: 32)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.raised))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Theme.edge, lineWidth: 1))
                .accessibilityLabel("More")
                if mine {
                    Button { model.powerOff() } label: { Label("Power Off", systemImage: "power") }
                        .ubutton(.secondary).disabled(model.run == .stopping)
                    Button { model.onGo() } label: { Label("Go to Linux", systemImage: "arrow.right.to.line") }
                        .ubutton(.primary).keyboardShortcut(.defaultAction).disabled(model.run == .stopping)
                } else {
                    Button { model.start() } label: { Label(machine.pendingAutologin == nil ? "Start" : "Resume Setup", systemImage: "play.fill") }
                        .ubutton(.primary).keyboardShortcut(.defaultAction).disabled(model.setup != nil)
                }
            }
            if model.editable, let editor = model.editor {
                TabBar(titles: LibraryModel.Tab.allCases.map(\.title),
                       selection: Binding(get: { model.tab.rawValue }, set: { model.tab = LibraryModel.Tab(rawValue: $0) ?? .overview }))
                RestartNote(model: editor, machineName: machine.name)
            } else {
                Rectangle().fill(Theme.line).frame(height: 1)
            }
            switch model.editable ? model.tab : .overview {
            case .overview: Overview(model: model, machine: machine, mine: mine)
            case .sharing: model.editor.map { SharingTab(model: $0).padding(.horizontal, -40).padding(.top, -18) }
            case .resources: model.editor.map { MachineTab(model: $0).padding(.horizontal, -40).padding(.top, -18) }
            case .displays: model.editor.map { DisplaysTab(model: $0, openDefaults: { model.showSettings(.displays) }).padding(.horizontal, -40).padding(.top, -18) }
            case .snapshots: SnapshotsPage(model: model, machine: machine, mine: mine)
            }
        }
        .padding(.horizontal, 32).padding(.top, 26).padding(.bottom, 24)
    }
}

private struct Overview: View {
    @ObservedObject var model: LibraryModel
    let machine: Machine
    let mine: Bool

    private func stat(_ title: String, _ value: String, _ rest: String = "") -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Rectangle().fill(Theme.line).frame(height: 1).padding(.bottom, 10)
            Text(title).font(.system(size: 11.5)).foregroundStyle(Theme.text2)
            Text("\(Text(value).fontWeight(.semibold).foregroundStyle(Theme.text))\(rest)")
                .font(.system(size: 14)).foregroundStyle(Theme.text2).lineLimit(1).truncationMode(.middle)
        }
        .padding(.bottom, 12)
    }

    private var shared: String {
        var parts = (model.editor?.shares ?? machine.shares).prefix(2).map { ($0.path as NSString).lastPathComponent }
        let count = model.editor?.shares.count ?? machine.shares.count
        if count > 2 { parts.append("\(count - 2) more") }
        return parts.isEmpty ? "None" : parts.joined(separator: ", ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            if model.tip, mine {
                Card {
                    HStack(spacing: 14) {
                        Text("\(Text(machine.name).fontWeight(.semibold).foregroundStyle(Theme.text)) is ready. To switch back to the Mac, press")
                            .font(.system(size: 13)).foregroundStyle(Theme.text2)
                        Keys.home
                        Spacer(minLength: 0)
                        Button("OK") { model.tip = false }.ubutton(.quiet, .small)
                    }
                    .padding(.horizontal, 16).padding(.vertical, 10)
                }
            }
            if let mesa = machine.oldMesa {
                Card {
                    HStack(alignment: .top, spacing: 14) {
                        Image(systemName: "exclamationmark.triangle").font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(Theme.text2)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(mesa == "none" ? "Vulkan driver missing."
                                 : "Linux needs a newer graphics driver.")
                                .font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.text)
                            Text(mesa == "none"
                                 ? "Install Mesa's Vulkan drivers in Linux, version \(Machine.oldestMesa.map(String.init).joined(separator: ".")) or later to enable accelerated graphics."
                                 : "This machine has Mesa \(mesa), and Underlay needs \(Machine.oldestMesa.map(String.init).joined(separator: ".")) or newer. Some desktops draw nothing and some apps draw wrongly until Mesa is updated in Linux. On Debian 13, a newer Mesa is in trixie-backports.")
                                .font(.system(size: 13)).foregroundStyle(Theme.text2).fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 16).padding(.vertical, 10)
                }
            }
            HStack(alignment: .top, spacing: 28) {
                VStack(alignment: .leading, spacing: 9) {
                    ScreenPreview(image: model.previews[machine.id], distro: machine.distro, dimmed: !mine)
                        .frame(width: 440, height: 275)
                    Note(mine ? "Linux is running." : model.previews[machine.id] == nil ? "No preview available." : "Last session")
                }
                VStack(alignment: .leading, spacing: 0) {
                    if let s = model.editor, model.editable {
                        stat("Processors", "\(Int(s.cpus))", " of \(s.maxCPUs)")
                        stat("Memory", "\(Int(s.memoryGB)) GB", " of \(s.maxMemoryGB) GB")
                        stat("Disk", Config.gigabytes(machine.diskUsedBytes), " used of \(s.diskGB) GB")
                        stat("Shared folders", shared)
                        Button { model.showMachine(.sharing) } label: {
                            Label("Sharing", systemImage: "folder")
                        }.ubutton(.secondary, .small)
                    } else {
                        stat("Disk", Config.gigabytes(machine.diskUsedBytes), " on the Mac")
                        if let r = model.running {
                            Note("Only one machine runs at a time. Starting \(machine.name) powers off \(r.name).")
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Spacer(minLength: 0)
        }
    }
}

private struct SnapshotsPage: View {
    @ObservedObject var model: LibraryModel
    let machine: Machine
    let mine: Bool
    private static let date: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "EEEE d MMMM, HH:mm"
        return f
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Snapshots").font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.text)
                    Note(mine ? "Power off \(machine.name) to take or restore a snapshot." : "Save the current disk state for later recovery.")
                }
                Spacer()
                Button { model.takeSnapshot() } label: { Label("Take Snapshot", systemImage: "camera") }
                    .ubutton(.secondary).disabled(mine)
            }
            if model.snapshots.isEmpty {
                Card { Note("No snapshots.").padding(16) }
            } else {
                ScrollView {
                    Card {
                        ForEach(Array(model.snapshots.enumerated()), id: \.element.id) { i, s in
                            CardRow(symbol: "camera", title: s.name, note: Self.date.string(from: s.date), first: i == 0) {
                                Button("Restore") { model.restore(s) }.ubutton(.secondary, .small).disabled(mine)
                                Button("Delete") { model.delete(s) }.ubutton(.quiet, .small)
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
    @ObservedObject var settings: SettingsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 14) {
                Mark(size: 44)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Settings").font(.system(size: 21, weight: .bold)).foregroundStyle(Theme.text)
                    Text("All machines").font(.system(size: 13)).foregroundStyle(Theme.text2)
                }
                Spacer()
                Button { model.showMachine() } label: {
                    Label(model.chosen?.name ?? "Library", systemImage: "chevron.left")
                        .lineLimit(1).truncationMode(.tail)
                }
                .ubutton(.secondary, .small).frame(maxWidth: 250, alignment: .trailing)
                .keyboardShortcut(.cancelAction)
            }
            TabBar(titles: LibraryModel.SettingsTab.allCases.map(\.title), selection: Binding(
                get: { model.settingsTab.rawValue },
                set: { model.settingsTab = LibraryModel.SettingsTab(rawValue: $0) ?? .general }
            ))
            if let running = model.running, running.id == settings.target.id {
                RestartNote(model: settings, machineName: running.name)
            }
            Group {
                switch model.settingsTab {
                case .general: GeneralTab(model: settings)
                case .permissions:
                    PermissionsTab(model: settings, machineName: model.editable ? model.chosen?.name : nil) {
                        model.showMachine(.sharing)
                    }
                case .integrations: IntegrationsTab(model: settings)
                case .displays: DisplaysTab(model: settings)
                case .shortcuts: KeysTab(model: settings)
                }
            }
            .padding(.horizontal, -40).padding(.top, -18)
        }
        .padding(.horizontal, 32).padding(.top, 26).padding(.bottom, 24)
    }
}
