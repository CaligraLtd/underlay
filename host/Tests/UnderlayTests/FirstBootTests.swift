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
    func probe(_ service: String, login: Bool = false, desktop: Desktop = .plasma) throws -> String {
        let args = FirstBoot.probe(desktop: desktop, automatic: false)
        let script = args[5].replacingOccurrences(of: "/var/lib/underlay/", with: "./")
            .replacingOccurrences(of: "/run/underlay/", with: "./")
            .replacingOccurrences(of: "/etc/underlay/", with: "./")
        let p = Process()
        p.currentDirectoryURL = dir
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        let mock = "systemctl() { if [ \"$1\" = show ]; then echo \(service); else return \(login ? 0 : 1); fi; }\n"
        p.arguments = ["-c", mock + script] + Array(args.suffix(3))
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
