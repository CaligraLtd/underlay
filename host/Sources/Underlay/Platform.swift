// The identity of a platform is the SHA-256 of its signed bundle manifest.
// Boot from an independent copy so replacing the app cannot change a running
// machine's kernel, unlock image or read-only guest kit.
import CryptoKit
import Darwin
import Foundation

struct PlatformFailure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

struct BootPlatform {
    struct Manifest: Codable {
        let schema: Int
        let architecture, release, agent, kernel: String
        let files: [String: String]
    }

    static let files: Set<String> = [
        "builder/Image.lzfse", "builder/builder.img", "builder/unlock.img", "kit/SHA256SUMS",
        "kit/install", "kit/version", "kit/release", "kit/root.tar.gz", "kit/modules.tar.gz"
    ]
    let directory: URL
    let id: String
    let manifest: Manifest
    var image: URL { directory.appendingPathComponent("Image") }
    var kit: URL { directory.appendingPathComponent("kit") }
    var unlock: URL { directory.appendingPathComponent("builder/unlock.img") }

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func valid(_ id: String) -> Bool {
        id.utf8.count == 64 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func checked(_ dir: URL, id: String) throws -> BootPlatform {
        let data = try Data(contentsOf: dir.appendingPathComponent("platform.json"))
        let m = try JSONDecoder().decode(Manifest.self, from: data)
        guard digest(data) == id, m.schema == 1, m.architecture == "arm64", valid(m.agent),
              Set(m.files.keys) == files else { throw PlatformFailure("Unsupported or damaged Linux platform.") }
        for (path, expected) in m.files.merging(["Image": m.kernel], uniquingKeysWith: { $1 }) {
            let file = dir.appendingPathComponent(path)
            guard try digest(Data(contentsOf: file, options: .mappedIfSafe)) == expected else {
                throw PlatformFailure("The Linux platform failed verification at \(path).")
            }
        }
        let release = try String(contentsOf: dir.appendingPathComponent("kit/release"), encoding: .utf8)
        guard release.trimmingCharacters(in: .newlines) == m.release else {
            throw PlatformFailure("The Linux kernel and modules do not match.")
        }
        return BootPlatform(directory: dir, id: id, manifest: m)
    }

    static func load(cache: URL, selected: String?, resources: URL) throws -> BootPlatform {
        let fm = FileManager.default
        let manifest = resources.appendingPathComponent("platform.json")
        let current = try? digest(Data(contentsOf: manifest))
        guard let id = selected ?? current, valid(id) else { throw PlatformFailure("Missing Linux platform manifest.") }
        let dir = cache.appendingPathComponent(id)
        if fm.fileExists(atPath: dir.path) { return try checked(dir, id: id) }
        guard id == current else { throw PlatformFailure("The saved Linux platform is missing.") }
        let stage = cache.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: stage, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stage) }
        for path in files.union(["platform.json"]) {
            let target = stage.appendingPathComponent(path)
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.copyItem(at: resources.appendingPathComponent(path), to: target)
        }
        try ImagePack.unpack(stage.appendingPathComponent("builder/Image.lzfse"), to: stage.appendingPathComponent("Image"))
        let verified = try checked(stage, id: id)
        try fm.moveItem(at: stage, to: dir)
        return BootPlatform(directory: dir, id: id, manifest: verified.manifest)
    }
}

struct PlatformState: Codable {
    var active: String?
    var previous: String?
    var pinned: String?
    var failed: String?
    var pending: String?
    var trialInode: UInt64?
    var recheck: Bool?

    static func read(_ folder: URL) throws -> Self {
        let file = folder.appendingPathComponent("platform-state.json")
        guard FileManager.default.fileExists(atPath: file.path) else { return Self() }
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: file))
    }

    func save(_ folder: URL) throws {
        try JSONEncoder().encode(self).write(to: folder.appendingPathComponent("platform-state.json"), options: .atomic)
    }

    mutating func accept() {
        if active != pending { previous = active }
        active = pending
        pending = nil
        trialInode = nil
        failed = nil
        recheck = nil
    }
}

// Until health checks pass, only the candidate inode is writable by the VM.
// rename(2) publishes that same open inode. The journal distinguishes a
// crash on either side of the rename without guessing from timestamps.
final class PlatformBoot {
    let platform: BootPlatform
    let folder: URL
    private var original: FileHandle?
    private(set) var state: PlatformState
    var trial: Bool { state.pending != nil }
    var disk: URL { folder.appendingPathComponent(trial ? "platform-trial.img" : "disk.img") }
    private static let fm = FileManager.default

    private static func lock(_ disk: URL) throws -> FileHandle {
        let file = try FileHandle(forReadingFrom: disk)
        guard flock(file.fileDescriptor, LOCK_EX | LOCK_NB) == 0 else {
            throw PlatformFailure("This machine is in use. Power it off before updating Linux.")
        }
        return file
    }

    private static func inode(_ url: URL) throws -> UInt64 {
        let attrs = try fm.attributesOfItem(atPath: url.path)
        guard let number = attrs[.systemFileNumber] as? NSNumber else { throw CocoaError(.fileReadUnknown) }
        return number.uint64Value
    }

    private static func snapshot(_ source: URL, name: String) throws {
        let dir = source.deletingLastPathComponent().appendingPathComponent("snapshots")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let base = dir.appendingPathComponent(String(Date().timeIntervalSince1970))
        try name.write(to: base.appendingPathExtension("txt"), atomically: true, encoding: .utf8)
        // Do not share an inode with a disk that can still be opened if
        // the app dies before the rename.
        guard clonefile(source.path, base.appendingPathExtension("img").path, 0) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    static func recover(_ folder: URL) throws -> PlatformState {
        var state = try PlatformState.read(folder)
        let candidate = folder.appendingPathComponent("platform-trial.img")
        let disk = folder.appendingPathComponent("disk.img")
        // The app may have exited after clonefile but before writing the journal.
        if state.pending == nil && fm.fileExists(atPath: candidate.path) {
            let handle = try lock(candidate)
            try withExtendedLifetime(handle) {
                try snapshot(candidate, name: "Interrupted platform preparation")
                try fm.removeItem(at: candidate)
            }
        }
        if let pending = state.pending {
            if try inode(disk) == state.trialInode {
                state.accept()
            } else {
                if fm.fileExists(atPath: candidate.path) {
                    let handle = try lock(candidate)
                    try withExtendedLifetime(handle) {
                        try snapshot(candidate, name: "Unfinished Linux update")
                        try fm.removeItem(at: candidate)
                    }
                }
                state.failed = pending
                state.pinned = state.active
                state.pending = nil
                state.trialInode = nil
            }
            try state.save(folder)
        }
        return state
    }

    init(folder: URL, cache: URL, resources: URL) throws {
        self.folder = folder
        let disk = folder.appendingPathComponent("disk.img")
        original = try Self.lock(disk)
        state = try Self.recover(folder)
        let selected = state.pinned
        do {
            platform = try BootPlatform.load(cache: cache, selected: selected, resources: resources)
        } catch {
            guard let active = state.active, selected != active else { throw error }
            platform = try BootPlatform.load(cache: cache, selected: active, resources: resources)
            state.pinned = active
            state.failed = selected ?? "verification"
            try state.save(folder)
        }
        if state.active == platform.id && state.recheck != true {
            original = nil
            return
        }
        let candidate = folder.appendingPathComponent("platform-trial.img")
        // Allow room for the guest to unpack modules and for APFS metadata.
        let space = try folder.resourceValues(forKeys: [.volumeAvailableCapacityKey])
        if let free = space.volumeAvailableCapacity, free < 512 * 1024 * 1024 {
            throw PlatformFailure("Free at least 512 MB on the Mac before updating Linux.")
        }
        guard clonefile(disk.path, candidate.path, 0) == 0 else {
            throw PlatformFailure("Could not clone the disk for a safe update. Check free space and APFS support. The original disk is unchanged.")
        }
        do {
            state.pending = platform.id
            state.trialInode = try Self.inode(candidate)
            try state.save(folder)
        } catch {
            try? Self.fm.removeItem(at: candidate)
            throw error
        }
    }

    func commit() throws {
        guard trial, try Self.inode(disk) == state.trialInode else { throw CocoaError(.fileReadUnknown) }
        let target = folder.appendingPathComponent("disk.img")
        try Self.snapshot(target, name: "Before Linux platform update")
        guard rename(disk.path, target.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        state.accept()
        original = nil
        try state.save(folder)
    }

    func cancel() throws {
        guard trial else { return }
        state = try Self.recover(folder)
        original = nil
    }
}

extension BootPlatform {
    // All interpolated values are checked, fixed-width hexadecimal digests.
    var healthCommand: String {
        """
        set -e
        systemctl is-active --quiet underlay-kit.service
        systemctl is-active --quiet underlay-agent.service
        test -d /sys/class/drm/card0 -o -d /sys/class/drm/card1
        test -f "/usr/lib/modules/$(uname -r)/modules.dep"
        check() { test "$(sha256sum < "$1" | cut -d' ' -f1)" = "$2"; }
        test "$(uname -r | sha256sum | cut -d' ' -f1)" = "\(manifest.files["kit/release"]!)"
        check /etc/underlay/kit-version \(manifest.files["kit/version"]!)
        check /proc/$(systemctl show -p MainPID --value underlay-agent)/exe \(manifest.agent)
        """
    }
}

extension App {
    // Agent connection alone is insufficient. An older agent can come up
    // even after a failed installer. Check the running executable and kit.
    func monitorPlatform(_ boot: PlatformBoot, vm process: Process) {
        var remaining = 120
        platformCheck = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self, weak process] timer in
            guard let self, let process, self.vm === process, process.isRunning,
                  self.platformBoot === boot, boot.trial, !self.stopping, !self.restarting else {
                timer.invalidate()
                return
            }
            if DiskLock.shared.waiting { return }
            remaining -= 1
            if remaining <= 0 {
                timer.invalidate()
                self.requestPowerOff()
                return
            }
            guard self.platformProbe == nil, self.agentUp, let socket = self.execSocket,
                  self.display.latestPicture != nil else { return }
            let probe = Process()
            probe.executableURL = Bundled.command
            probe.arguments = ["-u", "root", "--", "sh", "-c", boot.platform.healthCommand]
            probe.environment = ProcessInfo.processInfo.environment.merging(["UNDERLAY_EXEC": socket.path]) { $1 }
            probe.standardInput = FileHandle.nullDevice
            probe.standardOutput = FileHandle.nullDevice
            probe.standardError = FileHandle.nullDevice
            probe.terminationHandler = { [weak self] result in
                DispatchQueue.main.async {
                    guard let self, self.platformProbe === result else { return }
                    self.platformProbe = nil
                    guard timer.isValid, result.terminationStatus == 0, self.vm === process, process.isRunning,
                          !self.stopping, !self.restarting else { return }
                    timer.invalidate()
                    do { try boot.commit() }
                    catch {
                        NSLog("Underlay: platform commit failed: %@", error.localizedDescription)
                        if boot.trial { self.requestPowerOff() }
                    }
                }
            }
            do {
                try probe.run()
                self.platformProbe = probe
                DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
                    if probe.isRunning { probe.terminate() }
                }
            } catch { NSLog("Underlay: cannot check platform: %@", error.localizedDescription) }
        }
    }
}
