// The app's own interface driven without a hand, for testing an install
// from a script. Off unless UNDERLAY_UI names a FIFO; each line written to
// it is one act:
//
//   onboard NAME PASSWORD [plasma|hyprland|gnome] [arch|fedora|ubuntu|debian|/a/disk.img] [auto|manual] [CPUS MIB]
//                           make a new Linux, as the library's sheet does
//   cancel | retry | quit   cancel or retry a disk build, or quit the app
//   start                   the library's Start, for the machine chosen
//   library | settings | linux | mac | windowed | fullscreen | suspend | restart | stop | keys | edge
//   type CODE...            tap Linux key codes in the guest (e.g. 28 for Enter)
//   copy WORD | pasted WORD  test the private pasteboard in background mode
//   share ro|rw|off|retry   exercise a single UNDERLAY_TEST_SHARE fixture
//   installer               render the background test library during desktop installation
//   notice                  local test banner while macOS is in front
//   state                   how the guest and its set-up are, in the log
//   blink [fix]             the guest's windows away for three seconds
//   shot FILE               a picture of the main screen (screencapture)
//   snap DIR                each screen's newest frame and the guest's cursor, as PNGs
//
// UNDERLAY_ACCOUNT="NAME PASSWORD [DESKTOP]" beside it is the account a
// new disk's first boot makes, for a run that has no library.
import AppKit

final class Remote {
    init?(app: App) {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["UNDERLAY_UI"] else { return nil }
        if let a = env["UNDERLAY_ACCOUNT"]?.split(separator: " ").map(String.init), a.count >= 2 {
            app.firstAccount = FirstAccount(name: a[0], password: a[1], autologin: true,
                                            desktop: a.count > 2 ? Desktop(name: a[2]) ?? .none : .none,
                                            host: a.count > 3 ? a[3] : "")
        }
        Thread.detachNewThread { [weak app] in
            while true {
                // Opening blocks until a writer comes; reading ends when it goes.
                guard let f = FileHandle(forReadingAtPath: path) else { sleep(1); continue }
                let text = String(data: f.readDataToEndOfFile(), encoding: .utf8) ?? ""
                for line in text.split(separator: "\n") {
                    let w = line.split(separator: " ").map(String.init)
                    DispatchQueue.main.async { [weak app] in app.map { Remote.act(w, $0) } }
                }
            }
        }
    }

    private static func act(_ w: [String], _ app: App) {
        NSLog("Underlay: remote: %@", w.first ?? "")
        switch w.first {
        case "onboard" where w.count >= 3:
            // A new Linux, as the library's sheet makes one.
            guard let model = app.library?.model else { break }
            var d = LibraryModel.Draft()
            if w.count > 4, w[4].hasPrefix("/") { d.image = URL(fileURLWithPath: w[4]) }
            d.distro = (w.count > 4 ? Distro(rawValue: w[4]) : nil) ?? .arch
            d.desktop = w.count > 3 ? Desktop(name: w[3]) ?? .none : .none
            d.name = w[1]
            d.password = w[2]
            d.again = w[2]
            d.hideNotch = model.machines.isEmpty ? Config.hideNotchFirstRun : Config.hideNotch
            d.autologin = w.count < 6 || w[5] != "manual"
            var resources: (Int, Int)?
            if w.count >= 8 {
                guard let cpus = Int(w[6]), let memory = Int(w[7]), cpus > 0, memory >= 1024 else { return }
                resources = (cpus, memory)
            }
            model.draft = d
            model.create(resources: resources)
        case "cancel": app.library?.model.cancelSetup()
        case "retry": app.library?.model.prepare()
        case "quit": NSApp.terminate(nil)
        case "start": app.library?.model.start()
        case "library": app.showLibrary()
        case "settings": app.showLibrary(settings: true)
        case "edge": app.edgeBar == nil ? app.windows.values.first.map { app.showEdgeBar(over: $0) } : app.hideEdgeBar()
        case "type":
            guard let input = app.windows.values.first?.view.input else { return }
            for value in w.dropFirst() {
                guard let code = UInt16(value), (1...255).contains(code) else { break }
                input.key(code, down: true)
                input.key(code, down: false)
            }
        case "copy" where w.count == 2:
            guard let board = app.clipboard.testBoard else { return }
            board.clearContents()
            board.setString(w[1], forType: .string)
            app.sendClipboard()
        case "pasted" where w.count == 2:
            guard let board = app.clipboard.testBoard else { return }
            app.clipboard.leaving()
            NSLog("Underlay: pasteboard matches %d", board.string(forType: .string) == w[1] ? 1 : 0)
        case "share" where w.count == 2:
            // No host paths from the FIFO. The harness must opt into an
            // isolated support directory and supply the fixture at launch.
            let env = ProcessInfo.processInfo.environment
            guard app.options.background, env["UNDERLAY_SUPPORT"] != nil,
                  let path = env["UNDERLAY_TEST_SHARE"], path.hasPrefix("/"),
                  let settings = app.library?.model.settings, let live = settings.liveShares else { break }
            let name = "fixture"
            guard settings.shares.allSatisfy({ $0.path == path && $0.name == name }) else { break }
            switch w[1] {
            case "ro", "rw": settings.shares = [SharedFolder(path: path, name: name, readOnly: w[1] == "ro")]
            case "off": settings.shares = []
            case "retry": live.retry(name)
            default: break
            }
        case "installer":
            // Exercise the same preview path as a visible library timer.
            // Render just this view, without screen recording or a path from the FIFO.
            let env = ProcessInfo.processInfo.environment
            guard app.options.background, env["UNDERLAY_SUPPORT"] != nil,
                  let folder = env["UNDERLAY_SNAPSHOT_DIR"], let library = app.library,
                  let setup = library.model.setup, setup.boot == .installing else { break }
            library.model.refresh()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                guard library.model.setup?.machine == setup.machine, library.model.setup?.boot == .installing,
                      library.model.selected == setup.machine, library.model.pane == .machine,
                      library.model.previews[setup.machine] != nil,
                      let view = library.window.contentView else { return }
                view.layoutSubtreeIfNeeded()
                guard let image = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
                view.cacheDisplay(in: view.bounds, to: image)
                let file = URL(fileURLWithPath: folder).appendingPathComponent("installer.png")
                try? image.representation(using: .png, properties: [:])?.write(to: file, options: .atomic)
            }
        case "notice": Notices.shared.show(["Linux", "Underlay notification test", "Click to return to Linux."])
        case "state":
            let m = app.library?.model
            if let live = m?.settings?.liveShares, ProcessInfo.processInfo.environment["UNDERLAY_TEST_SHARE"] != nil {
                let mode = live.effective.first.map { $0.readOnly ? "ro" : "rw" } ?? "off"
                NSLog("Underlay: share %@ pending %d retry %d", mode, live.pending != nil ? 1 : 0, live.canRetry("fixture") ? 1 : 0)
            }
            let ready = app.guestState.run == .running && m?.guest != nil && m?.setup == nil
            NSLog("Underlay: state: run %@, setup %@, boot %@, ready %d", String(describing: app.guestState.run),
                  String(describing: m?.setup?.phase), m?.setup?.boot.rawValue ?? "-", ready ? 1 : 0)
            NSLog("Underlay: presentation: %@", app.options.windowed ? "windowed" : "fullscreen")
        case "linux": app.goToLinux()
        case "windowed": app.performGuestAction(.exitFullScreen)
        case "fullscreen": app.performGuestAction(.enterFullScreen)
        case "displays":
            for d in Screens.connected() {
                NSLog("Underlay: display %@ (%@) is %@'s, scanout %@", d.name, d.id, d.owner.rawValue,
                      d.slot.map(String.init) ?? "none")
            }
            NSLog("Underlay: app active %d, hidden %d, pointer with the guest %d, windows %d", NSApp.isActive ? 1 : 0,
                  NSApp.isHidden ? 1 : 0, app.capture.on ? 1 : 0, app.windows.count)
        case "owner" where w.count >= 3:
            // A display by a word of its name, given to linux or mac.
            if let d = Screens.connected().first(where: { $0.name.hasSuffix(w[1]) }), let o = Owner(rawValue: w[2]) {
                app.setOwner(o, of: d.id)
            }
        case "flip": app.flipDisplayUnderPointer()
        case "mac": NSApp.hide(nil)
        case "suspend": app.suspendGuest()
        case "restart": app.restartGuest()
        case "stop": app.stop()
        case "blink":
            // The guest's windows away and back, as the settings do it.
            app.windows.values.forEach { $0.orderOut(nil) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                app.windows.values.forEach { $0.orderFront(nil) }
                if w.count > 1 { app.windows.keys.forEach(app.reattachLinks) }
            }
        case "keys": app.escape == nil ? app.showEscape() : app.hideEscape()
        case "snap" where w.count == 2: app.display?.snapshot(to: URL(fileURLWithPath: w[1]))
        case "hud": app.toggleHUD()
        case "focus":
            // Whether keys typed now would reach the guest.
            let key = NSApp.keyWindow as? ScreenWindow
            NSLog("Underlay: focus: app active %d, key window the guest's %d, its view first responder %d",
                  NSApp.isActive ? 1 : 0, key != nil ? 1 : 0, key.map { $0.firstResponder === $0.view } == true ? 1 : 0)
        case "window" where w.count == 2:
            // The guest's window alone, as it is on the Mac's screen: the
            // app's own layers over the guest's picture included.
            guard let win = app.windows.values.first else { break }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            p.arguments = ["-x", "-o", "-l", String(win.windowNumber), w[1]]
            try? p.run()
        case "shot" where w.count == 2:
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            p.arguments = ["-x", "-m", w[1]]
            try? p.run()
        default: break
        }
    }
}
