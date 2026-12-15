import Foundation
import Testing
@testable import Underlay

@Test func silenceAndSlowStartupNeverMeanReady() {
    let now = Date()
    var monitor = FirstBoot.Monitor(now: now)
    #expect(monitor.observe(nil, at: now) == nil)
    #expect(monitor.observe("unknown", at: now + 60) == .unreachable)
    #expect(monitor.observe("installing", at: now + 61) == .installing)
    #expect(monitor.observe("installing", at: now + 3600) == .installing)
    #expect(monitor.observe("starting", at: now + 3601) == .starting)
    #expect(monitor.observe("starting", at: now + 3700) == .delayed)
    #expect(monitor.observe("ready", at: now + 3703) == .ready)
}

@Test func failureAndRecovery() {
    let now = Date()
    var monitor = FirstBoot.Monitor(now: now)
    for state in [FirstBoot.account, .failed, .interrupted, .unreachable] {
        #expect(monitor.observe(state.rawValue, at: now)?.needsAttention == true)
    }
    #expect(monitor.observe("installing", at: now)?.needsAttention == false)
}

@Test func accountMatchesProtocolLimits() {
    var draft = LibraryModel.Draft()
    draft.name = "demo"
    for password in ["", "a\0b", "two\nlines", String(repeating: "é", count: 513)] {
        draft.password = password
        draft.again = password
        #expect(draft.problem != nil)
    }
    draft.password = String(repeating: "é", count: 512)
    draft.again = draft.password
    #expect(draft.problem == nil)
}

// Run the actual shell probe against a temporary file tree. Simulate
// systemd without making any requests to a running guest.
@Test func serviceAndLoginAreSeparate() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    func probe(_ service: String, login: Bool = false, desktop: Desktop = .plasma,
               automatic: Bool = false, uid: Int = 1000, session: String = "user", plasmaLogin: Bool = false) throws -> String {
        let args = FirstBoot.probe(desktop: desktop, automatic: automatic)
        let script = args[5].replacingOccurrences(of: "/var/lib/underlay/", with: "./")
            .replacingOccurrences(of: "/run/underlay/", with: "./")
            .replacingOccurrences(of: "/etc/underlay/", with: "./")
            .replacingOccurrences(of: "/run/user/", with: "./users/")
            .replacingOccurrences(of: "/proc/", with: "./proc/")
            .replacingOccurrences(of: "-S \"$socket\"", with: "-f \"$socket\"")
        let p = Process()
        p.currentDirectoryURL = dir
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        let mock = "systemctl() { if [ \"$1\" = show ]; then echo \(service); elif [ \"$1\" = is-enabled ]; then return \(plasmaLogin ? 0 : 1); else return \(login ? 0 : 1); fi; }\n"
        let commands = """
        loginctl() { if [ "$1" = show-seat ]; then echo c1; elif [ "$4" = Class ]; then echo \(session); else echo \(uid); fi; }
        stat() { case "$3" in */comm) echo 0 ;; *) echo \(uid) ;; esac; }
        getconf() { echo 100; }

        """
        p.arguments = ["-c", mock + commands + script] + Array(args.suffix(3))
        let out = Pipe()
        p.standardOutput = out
        try p.run()
        p.waitUntilExit()
        #expect(p.terminationStatus == 0)
        return String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
    func write(_ file: String, _ text: String) throws {
        try text.write(to: dir.appendingPathComponent(file), atomically: true, encoding: .utf8)
    }
    #expect(try probe("inactive") == "booting")
    try write("setup-stage", "account")
    #expect(try probe("activating") == "account")
    try write("user-created", "")
    try write("pending-desktop", "plasma demo")
    #expect(try probe("failed") == "interrupted")
    #expect(try probe("active", login: true) == "installing")
    try FileManager.default.removeItem(at: dir.appendingPathComponent("pending-desktop"))
    #expect(try probe("failed", login: true) == "failed")
    #expect(try probe("active", login: true) == "failed")
    #expect(try probe("active", login: true, desktop: .none) == "ready")
    try write("session", "startplasma-wayland")
    #expect(try probe("active") == "starting")
    #expect(try probe("active", login: true) == "ready")

    for path in ["users/1000", "users/42", "proc/net", "proc/10", "proc/20"] {
        try FileManager.default.createDirectory(at: dir.appendingPathComponent(path), withIntermediateDirectories: true)
    }
    func process(_ pid: Int, _ name: String, state: String = "S", uid: Int = 1000) throws {
        try write("proc/\(pid)/comm", name + "\n")
        try write("proc/\(pid)/status", "Name:\t\(name)\nUid:\t1000\t\(uid)\t\(uid)\t\(uid)\n")
        try write("proc/\(pid)/stat", "\(pid) (\(name)) \(state) " + String(repeating: "0 ", count: 18) + "9000\n")
    }
    try write("proc/uptime", "92.50 100.00\n")
    try write("users/1000/wayland-0", "")
    try write("users/42/wayland-0", "")
    try process(10, "kwin_wayland")
    try process(20, "plasmashell")
    try write("proc/net/unix", "a: 02 00 00000000 0001 03 9 ./users/1000/wayland-0\n")
    #expect(try probe("active", automatic: true) == "starting")  // No listener.
    try write("proc/net/unix", "a: 02 00 00010000 0001 01 9 ./users/1000/wayland-0\n")
    #expect(try probe("active", automatic: true) == "graphical 2500")
    #expect(try probe("active", automatic: true, session: "greeter") == "starting")
    #expect(try probe("active", session: "greeter", plasmaLogin: true) == "starting")
    try process(20, "plasma-login-gr")
    #expect(try probe("active", session: "greeter", plasmaLogin: true) == "graphical 2500")
    try process(20, "plasmashell", state: "Z")
    #expect(try probe("active", automatic: true) == "starting")
    try process(10, "Hyprland")
    #expect(try probe("active", desktop: .hyprland, automatic: true) == "graphical 2500")
    try process(10, "gnome-shell", uid: 42)
    #expect(try probe("active", desktop: .gnome) == "starting")  // Different effective UID.
    #expect(try probe("active", desktop: .gnome, uid: 42, session: "greeter") == "starting")  // Other user's socket.
    try write("proc/net/unix", "a: 02 00 00010000 0001 01 9 ./users/42/wayland-0\n")
    #expect(try probe("active", desktop: .gnome, uid: 42, session: "greeter") == "graphical 2500")
    #expect(try probe("active", desktop: .gnome, automatic: true, uid: 42, session: "greeter") == "starting")
}

@Test func setupRepliesAreBoundToOneRequestAndNeedAPicture() {
    var probe = FirstBoot.Request()
    probe.receive([FirstBoot.Request().id, "ready"])
    probe.receive([probe.id, "unexpected"])
    #expect(probe.reply == nil)
    probe.receive([probe.id, "ready"])
    let now = Date()
    var monitor = FirstBoot.Monitor(now: now)
    #expect(monitor.observe(probe.reply, at: now, hasPicture: false) == .starting)
    #expect(monitor.observe(probe.reply, at: now + 91, hasPicture: false) == .delayed)
    #expect(monitor.observe(probe.reply, at: now + 92, hasPicture: true) == .ready)
}

@Test func interruptedProbeCannotCompleteAnotherSession() {
    var probe = FirstBoot.Request(connection: 7)
    probe.receive([probe.id, "ready"], on: 8)
    #expect(probe.reply == nil)
    probe.receive([probe.id, "starting"], on: 7)
    probe.receive([probe.id, "ready"], on: 7)
    #expect(probe.reply == "starting")
}

@Test func handoffNeedsAFrameFromTheCurrentCompositor() {
    #expect(FirstBoot.needsSession(.gnome, automatic: false))
    #expect(!FirstBoot.needsSession(.plasma, automatic: false))
    #expect(!FirstBoot.needsSession(.none, automatic: true))
    #expect(FirstBoot.needsSession(.hyprland, automatic: true))

    let probe: UInt64 = 20_000_000_000
    let desktop: UInt64 = 18_000_000_000
    func verify(_ answer: String?, _ frame: UInt64?) -> String? {
        FirstBoot.verified(answer, graphical: true, sent: probe, picture: frame)
    }
    #expect(verify("ready", desktop) == "starting")
    #expect(verify("graphical 3000", nil) == "starting")
    #expect(verify("graphical 3000", 10_000_000_000) == "starting") // Installer console.
    #expect(verify("graphical 3000", desktop) == "ready") // Static wallpaper.
    #expect(verify("graphical 500", desktop) == "starting") // Compositor restarted.
    #expect(verify("graphical 500", probe + 1) == "ready") // A frame arrived during the probe.
    #expect(verify("graphical -1", probe) == "starting")
    #expect(verify("interrupted", desktop) == "interrupted")
    #expect(verify(nil, desktop) == nil)
    #expect(FirstBoot.verified("ready", graphical: false, sent: probe, picture: desktop) == "ready")
}

@Test func packageMessagesArePlainAndBounded() {
    #expect(FirstBoot.logExcerpt(nil) == nil)
    #expect(FirstBoot.logExcerpt("\u{1b}[?25l  \r\n") == nil)
    #expect(FirstBoot.logExcerpt("progress\r\u{1b}[7mfailed\u{1b}[0m\u{7}\n") == "progress\nfailed")
    let log = FirstBoot.logExcerpt((1...20).map(String.init).joined(separator: "\n"))
    #expect(log?.split(separator: "\n").first == "9")
    #expect(log?.hasSuffix("20") == true)
}

@Test func consoleRecoveryOnlyReceivesKnownChoicesDuringSetup() {
    var m = Machine(id: "test", name: "test")
    m.distro = "debian"
    m.desktop = "gnome"
    #expect(FirstBoot.choices(m).isEmpty)
    m.pendingAutologin = false
    #expect(FirstBoot.choices(m) == " underlay.setup=gnome-0")
    m.desktop = "gnome init=/bin/sh"
    #expect(FirstBoot.choices(m).isEmpty)
    m.desktop = "hyprland"
    #expect(FirstBoot.choices(m).isEmpty)
    m.distro = "arch"
    m.pendingAutologin = true
    #expect(FirstBoot.choices(m) == " underlay.setup=hyprland-1")
}
