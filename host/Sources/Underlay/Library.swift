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

        /// Why the account will not do; "" when it is only unfinished.
        var problem: String? {
            if image != nil { return nil }
            if let why = FirstAccount.nameProblem(name) { return why }
            if password.isEmpty { return "" }
            if password.contains(where: \.isNewline) { return "The password can't contain a line break." }
            if password != again { return again.isEmpty ? "" : "The passwords don't match." }
            return nil
        }
    }

    /// A Linux being made: its disk first, then its own first start.
    struct Setup {
        enum Phase: Equatable { case disk, firstBoot, failed(String) }

        var machine: String
        var source: String
        var desktop: Desktop
        var imported: Bool
        var phase = Phase.disk
        var progress = 0.0
        var status = "Getting ready"
        var firstBootAt = Date()
    }

    @Published var machines: [Machine] = []
    /// The machine being dragged to a new place in the list.
    @Published var dragging: String?
    @Published var selected: String?
    @Published var pane = Pane.machine
    @Published var tab = Tab.overview
    @Published var settingsTab = 0
    /// The machine this run of the app has a guest for, and how it is.
    @Published var guest: String?
    @Published var run = Run.off
    @Published var draft = Draft()
    @Published var asking = false
    @Published var setup: Setup?
    @Published var previews: [String: NSImage] = [:]
    @Published var tip = false
    @Published var keysAllowed = Permissions.keys
    @Published var snapshots: [DiskSnapshot] = []
    /// The current machine's settings; none until there is a machine.
    @Published private(set) var settings: SettingsModel?
    /// The machine the tabs change: the current one.
    private(set) var current: String?
    let offered = Distro.offered
    /// Pictures of the window are being taken: nothing is read from disk.
    var staged = false
    private var account: FirstAccount?
    private var cancelled = false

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
        self.machines = machines
        self.selected = selected
        self.guest = guest
        self.run = run
        self.setup = setup
        current = selected
        pane = .machine
        asking = false
        if settings == nil, selected != nil { settings = SettingsModel() }
    }

    var chosen: Machine? { machines.first { $0.id == selected } }
    var editable: Bool { selected != nil && selected == current && setup == nil }
    var running: Machine? { run == .off ? nil : machines.first { $0.id == guest } }

    func load() {
        guard !staged else { return }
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
        if !editable { tab = .overview }
        snapshots = chosen?.snapshots ?? []
    }

    /// The app's settings page, whatever the window was showing.
    func showSettings() {
        asking = false
        if settings == nil, !staged, let id = guest ?? selected ?? machines.first?.id {
            if guest == nil { Machines.use(id) }
            current = id
            makeSettings()
        }
        if settings != nil { pane = .settings }
    }

    private func makeSettings() {
        let s = SettingsModel()
        wire(s)
        settings = s
    }

    /// Once a second while the window shows.
    func refresh() {
        guard !staged else { return }
        // A drag let go of outside the list says nothing: it is over once
        // no button is held.
        if dragging != nil, NSEvent.pressedMouseButtons == 0 { dropped() }
        let keys = Permissions.keys
        if keys != keysAllowed { keysAllowed = keys }
        let now = state()
        if now.guest != guest { guest = now.guest }
        if now.run != run { run = now.run }
        reload()
        settings?.refresh()
        // The running one is shown live.
        if run == .running || run == .starting, guest != nil, selected == guest, pane == .machine { onPicture() }
    }

    // MARK: Starting and stopping

    func start() {
        guard let m = chosen else { return }
        if guest == m.id, run != .off { return onGo() }
        if let r = running {
            guard Ask.text("Start \(m.name)?", "Only one machine runs at a time. \(r.name) will be powered off first.", button: "Power Off and Start") != nil else { return }
            return onReopen(m, ["--start"])
        }
        if guest != nil { return onReopen(m, ["--start"]) }
        guest = m.id
        run = .starting
        onStart()
    }

    func powerOff() {
        run = .stopping
        onStop()
    }

    // MARK: A new Linux

    func new(_ distro: Distro? = nil, image: URL? = nil) {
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

    func create() {
        guard draft.problem == nil else { return }
        let d = draft
        let m = Machines.create(name: d.image == nil ? d.distro.short : "Linux")
        Machines.use(m.id)
        current = m.id
        Machines.update {
            $0.distro = d.image == nil ? d.distro.rawValue : nil
            $0.desktop = d.image == nil ? "\(d.desktop)" : nil
            $0.importing = d.image?.path
        }
        // A disk image of the user's has its own account.
        makeSettings()
        account = d.image != nil ? nil : FirstAccount(name: d.name, password: d.password, autologin: d.autologin,
                                                      desktop: d.desktop, host: Machines.current.hostName, distro: d.distro)
        UserDefaults.standard.set(true, forKey: "askedAccessibility")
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
        guard var s = setup else { return }
        s.phase = .disk
        setup = s
        cancelled = false
        var shown = ""
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            do {
                try Bundled.prepareDisk { fraction, status in
                    // A report per megabyte; the window needs one per change.
                    let text = "\(Int(fraction * 100)) \(status)"
                    guard text != shown else { return }
                    shown = text
                    DispatchQueue.main.async { [self] in
                        setup?.progress = fraction
                        setup?.status = status
                    }
                }
                DispatchQueue.main.async { [self] in
                    guard !cancelled, setup != nil else { return }
                    reload()
                    makeSettings()
                    guest = setup?.machine
                    run = .starting
                    let first = account
                    account = nil
                    if setup?.imported == true {
                        // It asks for its account on its own console.
                        setup = nil
                        tip = true
                    } else {
                        setup?.phase = .firstBoot
                        setup?.firstBootAt = Date()
                    }
                    onStartBehind(first)
                }
            } catch {
                DispatchQueue.main.async { [self] in
                    guard !cancelled else { return }
                    setup?.phase = .failed(error.localizedDescription)
                }
            }
        }
    }

    /// The guest's first start has set itself up.
    func setupDone() {
        guard setup != nil else { return }
        setup = nil
        tip = true
        reload()
        NSApp.requestUserAttention(.informationalRequest)
    }

    func cancelSetup() {
        guard let s = setup, s.phase != .firstBoot else { return }
        cancelled = true
        account = nil
        ImageBuild.cancel()
        setup = nil
        current = nil
        settings = nil
        Machines.discard(s.machine)
        reload()
        select(machines.first?.id)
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
        guard let m = chosen else { return }
        do { _ = try Machines.duplicate(m.id) } catch { Ask.failed("Couldn't duplicate \(m.name)", error) }
        reload()
    }

    func delete() {
        guard let m = chosen, guest != m.id else { return }
        guard Ask.text("Delete \(m.name)?", "This deletes its disk (\(Config.gigabytes(m.diskUsedBytes))), its snapshots and everything in them. You can't undo this.",
                       button: "Delete", destructive: true) != nil else { return }
        if current == m.id { current = nil; settings = nil }
        Machines.discard(m.id)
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
        // The window keeps its size; the view fills it, title bar included.
        let host = NSHostingController(rootView: LibraryView(model: model, window: window))
        host.sizingOptions = []
        window.contentViewController = host
        window.setContentSize(Layout.size)
        window.contentMinSize = Layout.size
        window.contentMaxSize = Layout.size
        // Wherever it was left, it comes to the Space that is in front.
        window.collectionBehavior = [.moveToActiveSpace]
        window.delegate = self
        window.center()
    }

    var isVisible: Bool { window.isVisible }

    func show() {
        model.refresh()
        if window.isMiniaturized { window.deminiaturize(nil) }
        // On a screen that is still there.
        if !NSScreen.screens.contains(where: { $0.visibleFrame.intersects(window.frame) }) { window.center() }
        window.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) { onClose() }
}

private struct LibraryView: View {
    @ObservedObject var model: LibraryModel
    let window: NSWindow
    private let tick = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        ZStack {
            if model.machines.isEmpty {
                Welcome(model: model, window: window)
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
            if model.asking {
                Color(hex: 0x08090B).opacity(0.6).onTapGesture {}
                NewLinux(model: model)
            }
        }
        .frame(width: Layout.size.width, height: Layout.size.height, alignment: .top)
        .clipped()
        .background(Theme.ink)
        .tint(Theme.accent)
        .preferredColorScheme(.dark)
        .ignoresSafeArea()
        // Only while it shows: behind Linux it has nothing to keep current,
        // and asking for the guest's picture each second costs frames.
        .onReceive(tick) { _ in if window.isVisible, !window.isMiniaturized { model.refresh() } }
    }
}

private struct Sidebar: View {
    @ObservedObject var model: LibraryModel

    private func state(_ m: Machine) -> (String, Badge.Tone) {
        if model.setup?.machine == m.id { return ("Setting up", .busy) }
        guard model.guest == m.id else { return ("Off", .off) }
        switch model.run {
        case .off: return ("Off", .off)
        case .starting: return ("Starting", .busy)
        case .running: return ("Running", .on)
        case .suspended: return ("Suspended", .busy)
        case .stopping: return ("Powering off", .busy)
        }
    }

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
                    VStack(alignment: .leading, spacing: 3) { machineList }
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
                link("New Machine", "plus") { model.new() }.disabled(model.setup != nil)
                link("Settings", "gearshape", on: model.pane == .settings) { model.pane = .settings }
                    .disabled(model.settings == nil)
            }
            .padding(.horizontal, 10).padding(.top, 6).padding(.bottom, 10)
        }
        .frame(width: Layout.sidebar)
        .frame(maxHeight: .infinity)
        .background(Theme.side)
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

    @ViewBuilder private var machineList: some View {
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
                .accessibilityElement(children: .combine)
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

/// A page's top: what it is, how it is, and what can be done.
private struct PageHead<Actions: View>: View {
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
                    Button { model.start() } label: { Label("Start", systemImage: "play.fill") }
                        .ubutton(.primary).keyboardShortcut(.defaultAction)
                }
            }
            if model.editable {
                TabBar(titles: LibraryModel.Tab.allCases.map(\.title),
                       selection: Binding(get: { model.tab.rawValue }, set: { model.tab = LibraryModel.Tab(rawValue: $0) ?? .overview }))
            } else {
                Rectangle().fill(Theme.line).frame(height: 1)
            }
            switch model.editable ? model.tab : .overview {
            case .overview: Overview(model: model, machine: machine, mine: mine)
            case .sharing: model.settings.map { SharingTab(model: $0).padding(.horizontal, -40).padding(.top, -18) }
            case .resources: model.settings.map { MachineTab(model: $0).padding(.horizontal, -40).padding(.top, -18) }
            case .displays: model.settings.map { DisplaysTab(model: $0, machine: true).padding(.horizontal, -40).padding(.top, -18) }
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
            (Text(value).font(.system(size: 14, weight: .semibold)).foregroundColor(Theme.text)
             + Text(rest).font(.system(size: 14)).foregroundColor(Theme.text2))
        }
        .padding(.bottom, 12)
    }

    private var shared: String {
        var parts = machine.shares.prefix(2).map { ($0.path as NSString).lastPathComponent }
        if machine.shares.count > 2 { parts.append("\(machine.shares.count - 2) more") }
        if Config.clipboardToLinux || Config.clipboardToMac { parts.append(parts.isEmpty ? "The clipboard" : "clipboard") }
        return parts.isEmpty ? "Nothing" : parts.joined(separator: ", ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            if model.tip, mine {
                Card {
                    HStack(spacing: 14) {
                        Image(systemName: "checkmark").font(.system(size: 14, weight: .bold)).foregroundStyle(Theme.accent)
                        (Text("\(machine.name) is ready. ").fontWeight(.semibold).foregroundColor(Theme.text)
                         + Text("Linux uses the whole screen. To switch back to the Mac, press").foregroundColor(Theme.text2))
                            .font(.system(size: 13))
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
                            Text(mesa == "none" ? "Linux has no Vulkan driver for the Mac's GPU."
                                 : "Linux's graphics drivers are too old for the Mac's GPU.")
                                .font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.text)
                            Text(mesa == "none"
                                 ? "Install Mesa's Vulkan drivers in Linux, version \(Machine.oldestMesa.map(String.init).joined(separator: ".")) or newer. Until then, desktops may draw nothing or draw slowly."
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
                    Note(mine ? "Linux keeps running while you use the Mac."
                         : model.previews[machine.id] == nil ? "Not started yet." : "As it looked when it last ran.")
                }
                VStack(alignment: .leading, spacing: 0) {
                    if let s = model.settings, model.editable {
                        stat("Processors", "\(Int(s.cpus))", " of \(s.maxCPUs)")
                        stat("Memory", "\(Int(s.memoryGB)) GB", " of \(s.maxMemoryGB) GB")
                        stat("Disk", Config.gigabytes(machine.diskUsedBytes), " used of \(s.diskGB) GB")
                        stat("Shared with Linux", shared)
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
                    Note(mine ? "Power off \(machine.name) to take or restore a snapshot." : "A snapshot saves the disk as it is, so you can return to it later.")
                }
                Spacer()
                Button { model.takeSnapshot() } label: { Label("Take a snapshot", systemImage: "camera") }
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
                .frame(maxHeight: 290)
            }
            Spacer(minLength: 0)
            Card {
                CardRow(title: "Rename", note: "Changes the name in Underlay only.", first: true) {
                    Button("Rename") { model.rename() }.ubutton(.secondary, .small)
                }
                CardRow(title: "Delete \(machine.name)", note: mine ? "Power it off first." : "Deletes its disk and snapshots from this Mac.") {
                    Button { model.delete() } label: { Label("Delete", systemImage: "trash") }.ubutton(.careful, .small).disabled(mine)
                }
            }
        }
    }
}

// MARK: The first time, and a new Linux

private struct Welcome: View {
    @ObservedObject var model: LibraryModel
    let window: NSWindow

    var body: some View {
        VStack(spacing: 0) {
            Mark(size: 104)
            Text("Choose a distribution").font(.system(size: 30, weight: .bold)).foregroundStyle(Theme.text).padding(.top, 14)
            Text("Underlay downloads it and sets it up. You can add more later.")
                .font(.system(size: 14.5)).foregroundStyle(Theme.text2).padding(.top, 8)
            HStack(spacing: 12) {
                ForEach(model.offered) { d in
                    Button { model.new(d) } label: {
                        VStack(alignment: .leading, spacing: 14) {
                            DistroMark(distro: d.rawValue, size: 44)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(d.title).font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.text)
                                Text(d.release).font(.system(size: 12.5)).foregroundStyle(Theme.text2)
                            }
                        }
                        .padding(18).frame(width: 176, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.surface))
                        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Theme.line, lineWidth: 1))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.top, 30)
            Button("Use a Disk Image…") { model.chooseImage(in: window) }
                .buttonStyle(.plain).font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.accent).padding(.top, 22)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct Field<Content: View>: View {
    let label: String
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.text2)
            content.textFieldStyle(.plain).font(.system(size: 13.5)).foregroundStyle(Theme.text)
                .padding(.horizontal, 11).frame(height: 34)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.ink))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Theme.edge, lineWidth: 1))
        }
    }
}

private struct NewLinux: View {
    @ObservedObject var model: LibraryModel
    @FocusState private var focus: Int?

    private func label(_ text: String) -> some View {
        Text(text).font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.text2)
    }

    var body: some View {
        let d = model.draft
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 18) {
                Text("New Machine").font(.system(size: 18, weight: .bold)).foregroundStyle(Theme.text)
                if let image = d.image {
                    VStack(alignment: .leading, spacing: 6) {
                        label("Disk image")
                        Text((image.path as NSString).abbreviatingWithTildeInPath)
                            .font(.system(size: 12.5, design: .monospaced)).foregroundStyle(Theme.text).lineLimit(1).truncationMode(.middle)
                        Note("Underlay makes a copy and leaves the original unchanged. Its accounts and desktop are kept.")
                    }
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        label("Distribution")
                        HStack(spacing: 8) {
                            ForEach(model.offered) { k in
                                Button {
                                    model.draft.distro = k
                                    if !k.desktops.contains(model.draft.desktop) { model.draft.desktop = k.desktops[0] }
                                } label: {
                                    HStack(spacing: 9) {
                                        DistroMark(distro: k.rawValue, size: 26)
                                        VStack(alignment: .leading, spacing: 0) {
                                            Text(k.title).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Theme.text)
                                            Text(k.release).font(.system(size: 11)).foregroundStyle(Theme.text2)
                                        }
                                        Spacer(minLength: 0)
                                    }
                                    .padding(.horizontal, 10).frame(height: 46).frame(maxWidth: .infinity)
                                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(k == d.distro ? Theme.accentSoft : Theme.ink))
                                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .strokeBorder(k == d.distro ? Theme.accent : Theme.line, lineWidth: 1))
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityAddTraits(k == d.distro ? .isSelected : [])
                            }
                        }
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        label("Desktop")
                        HStack(spacing: 2) {
                            ForEach(d.distro.desktops, id: \.self) { k in
                                Button { model.draft.desktop = k } label: {
                                    Text(k == .none ? "No desktop" : k.title)
                                        .font(.system(size: 12.5, weight: k == d.desktop ? .semibold : .medium))
                                        .foregroundStyle(k == d.desktop ? Theme.text : Theme.text2)
                                        .frame(maxWidth: .infinity).frame(height: 28)
                                        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(k == d.desktop ? Theme.edge : .clear))
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityAddTraits(k == d.desktop ? .isSelected : [])
                            }
                        }
                        .padding(2)
                        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Theme.ink))
                        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Theme.line, lineWidth: 1))
                        Note(d.distro.line(for: d.desktop))
                    }
                    HStack(alignment: .top, spacing: 14) {
                        Field(label: "User name") { TextField("", text: $model.draft.name).focused($focus, equals: 0) }
                        Field(label: "Password") { SecureField("", text: $model.draft.password).focused($focus, equals: 1) }
                        Field(label: "Confirm password") { SecureField("", text: $model.draft.again).focused($focus, equals: 2) }
                    }
                    HStack(spacing: 10) {
                        Toggle("", isOn: $model.draft.autologin).toggleStyle(.switch).controlSize(.small).labelsHidden()
                        Text("Log in automatically").font(.system(size: 13)).foregroundStyle(Theme.text)
                        Text("sudo still asks for the password.").font(.system(size: 12.5)).foregroundStyle(Theme.text2)
                        Spacer(minLength: 0)
                        Text(d.problem ?? "").font(.system(size: 12.5)).foregroundStyle(Theme.red)
                    }
                }
            }
            .padding(.horizontal, 26).padding(.top, 22).padding(.bottom, 20)
            Rectangle().fill(Theme.line).frame(height: 1)
            HStack(spacing: 10) {
                Note(d.image != nil ? "This takes a few minutes." : "Downloads \(d.distro.source) and sets it up. This takes a few minutes.")
                Spacer(minLength: 0)
                Button("Cancel") { model.asking = false; model.draft = LibraryModel.Draft() }
                    .ubutton(.secondary).keyboardShortcut(.cancelAction)
                Button("Create Machine") { model.create() }
                    .ubutton(.primary).keyboardShortcut(.defaultAction).disabled(d.problem != nil)
            }
            .padding(.horizontal, 26).padding(.vertical, 14)
            .background(Theme.side)
        }
        .frame(width: 700)
        .background(Theme.surface)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Theme.edge, lineWidth: 1))
        .shadow(color: .black.opacity(0.6), radius: 40, y: 20)
        .onAppear { focus = d.name.isEmpty ? 0 : 1 }
    }
}

private struct SetupPage: View {
    @ObservedObject var model: LibraryModel
    let setup: LibraryModel.Setup

    /// "Downloading Fedora 45, 212 of 678 MB": what, and how far.
    private var said: (what: String, detail: String) {
        let parts = setup.status.components(separatedBy: ", ")
        return (parts[0], parts.dropFirst().joined(separator: ", "))
    }

    private func bar(_ fraction: Double) -> some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.raised)
                Capsule().fill(Theme.accent)
                    .frame(width: max(8, g.size.width * min(1, max(0, fraction))))
                    .shadow(color: Theme.accent.opacity(0.5), radius: 6)
                    .animation(.easeOut(duration: 0.5), value: fraction)
            }
        }
        .frame(height: 6)
    }

    var body: some View {
        let m = model.machines.first { $0.id == setup.machine }
        let name = m?.name ?? "Linux"
        let first = setup.phase == .firstBoot
        VStack(alignment: .leading, spacing: 20) {
            PageHead(distro: m?.distro, name: name,
                     line: setup.imported ? "From a disk image" : setup.desktop == .none ? setup.source : "\(setup.source) with \(setup.desktop.title)",
                     badge: ("Setting up", .busy)) {
                if first {
                    Button { model.onGo() } label: { Label("Go to Linux", systemImage: "arrow.right.to.line") }
                        .ubutton(.primary).keyboardShortcut(.defaultAction)
                } else {
                    Button("Cancel") { model.cancelSetup() }.ubutton(.secondary)
                }
            }
            Rectangle().fill(Theme.line).frame(height: 1)
            Group {
                if first {
                    // Linux itself, live, as large as the page has room for.
                    VStack(spacing: 14) {
                        ZStack {
                            ScreenPreview(image: model.previews[setup.machine], distro: m?.distro)
                            if model.previews[setup.machine] == nil { ProgressView().controlSize(.small).offset(y: 52) }
                        }
                        .frame(width: 640, height: 416)
                        .shadow(color: .black.opacity(0.45), radius: 24, y: 12)
                        HStack(spacing: 9) {
                            ProgressView().controlSize(.small).scaleEffect(0.75)
                            Text(setup.desktop == .none ? "Finishing up" : "Installing \(setup.desktop.title)")
                                .font(.system(size: 13.5, weight: .semibold)).foregroundStyle(Theme.text)
                            Text("\(name) is running. You can open it now.").font(.system(size: 13.5)).foregroundStyle(Theme.text2)
                        }
                    }
                } else if case .failed(let why) = setup.phase {
                    VStack(spacing: 14) {
                        Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 30)).foregroundStyle(Theme.red)
                        Text("Couldn't set up \(name)").font(.system(size: 20, weight: .bold)).foregroundStyle(Theme.text)
                        Text(why).font(.system(size: 13.5)).foregroundStyle(Theme.text2).multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true).frame(maxWidth: 460)
                        HStack(spacing: 10) {
                            Button("Show Log") { NSWorkspace.shared.activateFileViewerSelecting([ImageBuild.log]) }
                                .ubutton(.secondary, .large)
                            Button("Try Again") { model.prepare() }.ubutton(.primary, .large).keyboardShortcut(.defaultAction)
                        }
                        .padding(.top, 6)
                    }
                } else {
                    VStack(spacing: 0) {
                        DistroMark(distro: m?.distro, size: 76)
                        Text(said.what).font(.system(size: 21, weight: .bold)).foregroundStyle(Theme.text).padding(.top, 22)
                        Text("\(name) starts when setup is complete.")
                            .font(.system(size: 13.5)).foregroundStyle(Theme.text2).padding(.top, 6)
                        bar(setup.progress).frame(width: 440).padding(.top, 28)
                        HStack {
                            Text(said.detail)
                            Spacer()
                            Text("\(Int(setup.progress * 100))%")
                        }
                        .font(.system(size: 12.5, weight: .medium)).foregroundStyle(Theme.text2).monospacedDigit()
                        .frame(width: 440).padding(.top, 10)
                    }
                    .padding(.bottom, 30)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            if !model.keysAllowed {
                Card {
                    HStack(spacing: 12) {
                        Image(systemName: "keyboard").font(.system(size: 14)).foregroundStyle(Theme.accent)
                        (Text("System shortcuts. ").fontWeight(.semibold).foregroundColor(Theme.text)
                         + Text("Allow Underlay to send ⌘Tab, ⌘Space and Mission Control to Linux.").foregroundColor(Theme.text2)).font(.system(size: 13))
                        Spacer(minLength: 0)
                        Button("Allow…") { Permissions.askKeys() }.ubutton(.secondary, .small)
                    }
                    .padding(.horizontal, 16).padding(.vertical, 10)
                }
            }
        }
        .padding(.horizontal, 32).padding(.top, 26).padding(.bottom, 24)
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
                    Text("For all machines").font(.system(size: 13)).foregroundStyle(Theme.text2)
                }
                Spacer()
            }
            TabBar(titles: ["General", "Displays", "Keys", "Advanced"], selection: $model.settingsTab)
            Group {
                switch model.settingsTab {
                case 1: DisplaysTab(model: settings)
                case 2: KeysTab(model: settings)
                case 3: AdvancedTab(model: settings)
                default: FollowsTab(model: settings)
                }
            }
            .padding(.horizontal, -40).padding(.top, -18)
        }
        .padding(.horizontal, 32).padding(.top, 26).padding(.bottom, 24)
    }
}
