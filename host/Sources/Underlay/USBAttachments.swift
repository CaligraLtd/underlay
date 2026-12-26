// The menu uses the same foreground helper as Sharing.
import AppKit
import Foundation

final class USBAttachments {
    static let shared = USBAttachments()
    private(set) var busy = false

    struct Boot: Equatable {
        let socket: String
        let pid: pid_t

        static var current: Boot? {
            guard let socket = Bundled.usbSocket?.path, let process = Bundled.usbProcess,
                  process.isRunning, FileManager.default.fileExists(atPath: socket) else { return nil }
            return Boot(socket: socket, pid: process.processIdentifier)
        }
    }

    // Inspect the actual helper, not a sudo/launchctl wrapper. The helper
    // gives up root after capture, so a tick (and a possible detach) only
    // appears once it belongs to this Mac account. No root signal is needed.
    static func attached(in boot: Boot) async -> [String: Set<pid_t>] {
        await Task.detached { scan(boot) }.value
    }

    private static func scan(_ boot: Boot) -> [String: Set<pid_t>] {
        let helper = Bundled.usbHelper
        let executable = helper.resolvingSymlinksInPath().path
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/ps")
        task.arguments = ["-ww", "-U", String(getuid()), "-o", "uid=,pid=,command="]
        let out = Pipe()
        task.standardOutput = out
        task.standardError = FileHandle.nullDevice
        guard (try? task.run()) != nil else { return [:] }
        let bytes = out.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard task.terminationStatus == 0 else { return [:] }

        var devices: [String: Set<pid_t>] = [:]
        for line in String(decoding: bytes, as: UTF8.self).split(separator: "\n") {
            guard let (id, pid) = Self.attachment(line, uid: getuid(), helper: helper.path, boot: boot) else { continue }
            var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
            guard proc_pidpath(pid, &path, UInt32(path.count)) > 0,
                  String(cString: path) == executable else { continue }
            devices[id, default: []].insert(pid)
        }
        return devices
    }

    static func attachment(_ line: Substring, uid: uid_t, helper: String, boot: Boot) -> (String, pid_t)? {
        let columns = line.split(maxSplits: 2, whereSeparator: \.isWhitespace)
        let prefix = "\(helper) attach --socket \(boot.socket) --pid \(boot.pid) "
        guard columns.count == 3, uid != 0, uid_t(columns[0]) == uid,
              let pid = pid_t(columns[1]), pid > 0, columns[2].hasPrefix(prefix) else { return nil }
        let id = String(columns[2].dropFirst(prefix.count))
        guard let choice = USBChoice("\(id) USB device"[...]), choice.id == id else { return nil }
        return (id, pid)
    }

    @MainActor func copyCommand(_ device: USBChoice, in boot: Boot, app: App) async {
        guard !busy, Boot.current == boot, !app.stopping, !app.restarting else { return }
        busy = true
        defer { busy = false }
        let ask = NSAlert()
        ask.messageText = "Share \(device.name) with Linux?"
        ask.informativeText = "Unmount any Mac volumes first. Review and run the command in Terminal to give Linux exclusive access. Linux can write to this device."
        ask.addButton(withTitle: "Copy Attach Command")
        ask.addButton(withTitle: "Cancel")
        guard Ask.run(ask) == .alertFirstButtonReturn else { return }
        let clipboard = NSPasteboard.general
        let version = clipboard.changeCount
        let choices = try? await Task.detached { try USBChoice.scan() }.value
        guard Boot.current == boot, !app.stopping, !app.restarting else { return }
        guard let choices, let current = device.current(in: choices) else {
            return report("The device is unavailable. Reopen USB Devices and select it again.")
        }
        guard version == clipboard.changeCount else {
            return report("The clipboard changed. Copy the command again.")
        }
        let command = current.command(helper: Bundled.usbHelper, socket: URL(fileURLWithPath: boot.socket), pid: boot.pid)
        clipboard.clearContents()
        if !clipboard.setString(command, forType: .string) { report("Couldn’t copy the attach command.") }
    }

    @MainActor func detach(_ id: String? = nil, in boot: Boot, app: App) async {
        guard !app.stopping, !app.restarting, !busy, Boot.current == boot else { return }
        busy = true
        defer { busy = false }
        let targets = await Self.attached(in: boot).filter { id == nil || $0.key == id }
        guard Boot.current == boot, !targets.isEmpty else { return }
        let ask = NSAlert()
        ask.alertStyle = .warning
        ask.messageText = targets.count == 1 ? "Take Back USB Device?" : "Take Back \(targets.count) USB Devices?"
        ask.informativeText = "Eject any mounted volumes in Linux first. Taking a device back is like unplugging it, not unmounting it."
        ask.addButton(withTitle: "Take Back")
        ask.addButton(withTitle: "Cancel")
        guard Ask.run(ask) == .alertFirstButtonReturn, Boot.current == boot else { return }
        let current = await Self.attached(in: boot)
        guard Boot.current == boot else { return }
        var failed = false
        for (id, pids) in targets {
            for pid in pids.intersection(current[id] ?? []) {
                if kill(pid, SIGTERM) != 0, errno != ESRCH { failed = true }
            }
        }
        if failed { report("Couldn’t take back one or more USB devices.") }
    }

    @MainActor private func report(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "USB Devices"
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        Ask.run(alert)
    }
}
