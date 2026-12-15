// The app builds a reusable base disk in a temporary VM. Arch comes from
// its signed tarball, other distributions from their cloud images. All
// builders report the kernel arguments in machine.conf. Keep those beside
// the cached base, including on APFS where a new disk is just a clone.
import Foundation

enum ImageBuild {
    private static var dir: URL { Bundled.contents.appendingPathComponent("Resources/builder") }
    private static var kernel: URL { dir.appendingPathComponent("Image.lzfse") }
    private static var initrd: URL { dir.appendingPathComponent("builder.img") }
    private static var script: URL { dir.appendingPathComponent("build-image.sh") }

    private static var importer: URL { dir.appendingPathComponent("import-image.sh") }
    private static var keys: URL { dir.appendingPathComponent("keys") }

    static var unlock: URL { dir.appendingPathComponent("unlock.img") }

    static func base(_ distro: Distro) -> URL {
        Bundled.support.appendingPathComponent("base-\(distro.rawValue).img")
    }

    /// What the builder found on the disk: which system,
    /// and what the kernel has to be told to start it.
    struct Found {
        var distro = ""
        var name = ""
        var arguments = ""

        init?(_ url: URL) {
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
            for line in text.split(separator: "\n") {
                guard let eq = line.firstIndex(of: "=") else { continue }
                let value = String(line[line.index(after: eq)...])
                switch line[..<eq] {
                case "distro": distro = value
                case "name": name = value
                case "arguments": arguments = value
                default: break
                }
            }
            guard !distro.isEmpty, arguments.split(separator: " ").contains(where: { $0.hasPrefix("root=") && $0.count > 5 }) else { return nil }
        }

        func write(to url: URL) throws {
            try "distro=\(distro)\nname=\(name)\narguments=\(arguments)\n".write(to: url, atomically: true, encoding: .utf8)
        }
    }

    /// A base this old is made again when a machine is next made.
    private static let fresh: TimeInterval = 30 * 24 * 3600

    /// The size the builder partitions; a machine's disk is grown to its
    /// own size afterwards and the guest grows into it.
    private static let size: UInt64 = 8 << 30

    private static let lock = NSLock()
    private static var children: [Process] = []

    private static var cancelled = false

    static func begin() {
        lock.lock()
        cancelled = false
        lock.unlock()
    }

    /// Stops a build under way; the app is quitting.
    static func cancel() {
        lock.lock()
        cancelled = true
        let running = children
        lock.unlock()
        for p in running where p.isRunning { p.terminate() }
    }

    /// The installer's console, beside Linux's own.
    static var log: URL { Bundled.consoleLog.deletingLastPathComponent().appendingPathComponent("image-build.log") }

    private static func failure(_ text: String) -> NSError {
        NSError(domain: "Underlay", code: 4, userInfo: [NSLocalizedDescriptionKey: text])
    }

    /// A new disk at `disk`: a copy of the base, which is built first if
    /// there is none or it is old. Blocks until done; `progress` gets how
    /// far (0 to 1) and what is happening.
    @discardableResult
    static func make(_ disk: URL, distro: Distro = .arch, encryption: DiskCreation? = nil, progress: ((Double, String) -> Void)?) throws -> Found {
        let fm = FileManager.default
        try fm.createDirectory(at: Bundled.support, withIntermediateDirectories: true)
        let base = base(distro)
        let conf = base.appendingPathExtension("conf")
        var made = (try? fm.attributesOfItem(atPath: base.path)[.modificationDate]) as? Date
        if Found(conf)?.distro != distro.rawValue { made = nil }
        if made.map({ Date().timeIntervalSince($0) > fresh }) ?? true {
            let partial = base.appendingPathExtension("partial")
            try? fm.removeItem(at: partial)
            do {
                let found = try build(to: partial, distro: distro, source: nil) { fraction, status in
                    progress?(encryption == nil ? fraction : fraction * 0.85, status)
                }
                guard found.distro == distro.rawValue else { throw failure("The installer reported a different distribution.") }
                // A failed refresh must never pair an old root UUID with a new disk.
                made = nil
                if fm.fileExists(atPath: conf.path) { try fm.removeItem(at: conf) }
                if fm.fileExists(atPath: base.path) { try fm.removeItem(at: base) }
                try fm.moveItem(at: partial, to: base)
                try found.write(to: conf)
            } catch {
                try? fm.removeItem(at: partial)
                // An old base still makes a machine, some updates behind.
                guard made != nil else { throw error }
                NSLog("Underlay: no new base image (%@); using the one there is", error.localizedDescription)
            }
        }
        guard var found = Found(conf) else { throw failure("The cached disk is missing its startup information.") }
        if let encryption {
            progress?(0.86, "Creating the encrypted disk")
            try provision(disk, base: base, creation: encryption, bytes: Bundled.diskBytes,
                          helper: Bundled.underlayd, kernel: Bundled.kernel, builder: initrd,
                          console: log, progress: progress)
            found.arguments = encryptedArguments(found.arguments, volume: encryption.volume)
        } else {
            progress?(1, "Copying the system")
            try fm.copyItem(at: base, to: disk)
        }
        return found
    }

    /// Only the filesystem and security module from the source matter.
    /// The new volume has no cloud image partitions or btrfs subvolumes.
    static func encryptedArguments(_ source: String, volume: String) -> String {
        let security = source.split(separator: " ").filter { $0.hasPrefix("lsm=") }
        return (["root=/dev/mapper/root", "rootfstype=ext4",
                 "cryptdevice=UUID=\(volume):root:allow-discards"] + security.map(String.init)).joined(separator: " ")
    }

    /// The installer sees a blank disk and a read-only copy of the clean
    /// base. No networking, personal shares or installer credentials on disk.
    static func provision(_ disk: URL, base: URL, creation: DiskCreation, bytes: UInt64,
                          helper: URL, kernel: URL, builder: URL, console: URL,
                          progress: ((Double, String) -> Void)?) throws {
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("underlay-\(getpid())-\(UUID().uuidString.prefix(8))")
        try fm.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: work) }
        try fm.copyItem(at: base, to: work.appendingPathComponent("source.img"))
        try fm.createDirectory(at: console.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: console, options: .atomic)
        try Data().write(to: disk, options: .withoutOverwriting)
        var finished = false
        defer { if !finished { try? fm.removeItem(at: disk) } }
        let output = try FileHandle(forWritingTo: disk)
        try output.truncate(atOffset: bytes)
        try output.close()

        let vm = Process()
        vm.executableURL = helper
        vm.arguments = ["--kernel", kernel.path, "--initrd", builder.path, "--disk", disk.path,
                        "--cmdline", "console=hvc0 quiet underlay_encrypt=\(creation.volume)",
                        "--create-volume", creation.volume, "--console", console.path,
                        "--share-ro", "image=\(work.path)", "--cpus", "4", "--memory", "4096"]
        let pipe = Pipe()
        // At most 1,088 bytes. Send before launch so early termination
        // cannot break a write or leave the installer waiting for EOF.
        try pipe.fileHandleForWriting.write(contentsOf: creation.key + creation.passphrase)
        try pipe.fileHandleForWriting.close()
        vm.standardInput = pipe
        vm.standardOutput = FileHandle.nullDevice
        vm.standardError = FileHandle.nullDevice
        try vm.run()
        lock.lock()
        children = [vm]
        let stop = cancelled
        lock.unlock()
        defer {
            lock.lock()
            children = []
            lock.unlock()
        }
        let deadline = Date().addingTimeInterval(600)
        var copying = false
        while vm.isRunning {
            if stop || Date() > deadline {
                vm.terminate()
                vm.waitUntilExit()
                throw failure("The disk installer stopped before encryption finished.")
            }
            if !copying, let text = try? String(contentsOf: console, encoding: .utf8),
               text.contains("underlay-encrypt: Copying") {
                copying = true
                progress?(0.95, "Copying Linux to the encrypted disk")
            }
            usleep(250_000)
        }
        let log = String(decoding: try Data(contentsOf: console), as: UTF8.self)
        let input = try FileHandle(forReadingFrom: disk)
        defer { try? input.close() }
        let header = try input.read(upToCount: 208) ?? Data()
        guard vm.terminationStatus == 0, log.contains("underlay-encrypt: done"),
              header.prefix(8) == Data([76, 85, 75, 83, 186, 190, 0, 2]),
              header.dropFirst(168).prefix(36).elementsEqual(creation.volume.utf8) else {
            throw failure("Couldn’t create the encrypted disk. Check the installer log and try again.")
        }
        finished = true
    }

    /// A new disk at `disk` from a disk image of the user's, raw or
    /// qcow2: written to the disk as it is, and Underlay's side installed
    /// into the system found on it.
    static func adopt(_ source: URL, as disk: URL, progress: ((Double, String) -> Void)?) throws -> Found {
        try build(to: disk, distro: nil, source: source, progress: progress)
    }

    /// How large a disk an image needs: a qcow2 image says in its header
    /// (the size, big-endian, at byte 24), a raw one is its own length.
    private static func virtualSize(_ image: URL) -> UInt64 {
        let length = ((try? FileManager.default.attributesOfItem(atPath: image.path)[.size]) as? NSNumber)?.uint64Value ?? 0
        guard let h = try? FileHandle(forReadingFrom: image), let head = try? h.read(upToCount: 32), head.count == 32,
              head.prefix(4) == Data([0x51, 0x46, 0x49, 0xfb])
        else { return length }
        return head[24..<32].reduce(0) { $0 << 8 | UInt64($1) }
    }

    /// `distro` nil is a disk image of the user's, at `source`.
    private static func build(to dst: URL, distro: Distro?, source: URL?,
                              progress: ((Double, String) -> Void)?) throws -> Found {
        let fm = FileManager.default
        // Named as Bundled.sweepStale expects, so a build the app did not
        // outlive is cleaned up with its gvproxy.
        let work = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("underlay-\(getpid())-build")
        try? fm.removeItem(at: work)
        let share = work.appendingPathComponent("share")
        try fm.createDirectory(at: share, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: work) }

        progress?(0, "Getting ready")
        try fm.copyItem(at: script, to: share.appendingPathComponent("build-image.sh"))
        try fm.copyItem(at: importer, to: share.appendingPathComponent("import-image.sh"))
        try fm.copyItem(at: keys, to: share.appendingPathComponent("keys"))
        try fm.copyItem(at: Bundled.kit, to: share.appendingPathComponent("kit"))
        var size = size
        var conf = "DISTRO=\(distro?.rawValue ?? "disk")\n"
        if let source {
            try fm.copyItem(at: source, to: share.appendingPathComponent("source.img"))
            conf += "SOURCE=source.img\n"
            size = max(size, virtualSize(source))
        }
        try conf.write(to: share.appendingPathComponent("image.conf"), atomically: true, encoding: .utf8)
        let image = work.appendingPathComponent("Image")
        try ImagePack.unpack(kernel, to: image)

        let sock = work.appendingPathComponent("net.sock")
        let gvproxy = Process()
        gvproxy.executableURL = Bundled.gvproxy
        gvproxy.arguments = ["-listen-vfkit", "unixgram://\(sock.path)", "-ssh-port", "-1",
                             "-pid-file", work.appendingPathComponent("gvproxy.pid").path]
        gvproxy.standardOutput = FileHandle.nullDevice
        gvproxy.standardError = FileHandle.nullDevice
        try gvproxy.run()
        defer { gvproxy.terminate() }
        for _ in 0..<100 where !fm.fileExists(atPath: sock.path) {
            guard gvproxy.isRunning else { break }
            usleep(20_000)
        }
        guard gvproxy.isRunning, fm.fileExists(atPath: sock.path) else { throw failure("The installer's network could not be started.") }

        fm.createFile(atPath: dst.path, contents: nil)
        let h = try FileHandle(forWritingTo: dst)
        try h.truncate(atOffset: size)
        try h.close()

        // Kept after the build: it says why one failed.
        let console = log
        try fm.createDirectory(at: console.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fm.removeItem(at: console)
        let vm = Process()
        vm.executableURL = Bundled.underlayd
        vm.arguments = ["--kernel", image.path, "--initrd", initrd.path, "--cmdline", "console=hvc0 quiet",
                        "--disk", dst.path, "--net", sock.path, "--share", "image=\(share.path)",
                        "--console", console.path, "--cpus", String(min(4, Bundled.cpus)), "--memory", "4096",
                        "--icd", Bundled.icd.path]
        vm.standardOutput = FileHandle.nullDevice
        // What underlayd says for itself, for when it stops before the
        // installer has a console to write to.
        let errors = work.appendingPathComponent("underlayd.err")
        fm.createFile(atPath: errors.path, contents: nil)
        vm.standardError = (try? FileHandle(forWritingTo: errors)) ?? FileHandle.nullDevice
        try vm.run()
        lock.lock()
        children = [vm, gvproxy]
        let stop = cancelled
        lock.unlock()
        if stop { vm.terminate() }
        defer {
            lock.lock()
            children = []
            lock.unlock()
        }

        var last = ""
        let title = distro?.source ?? "the disk image"
        var state = (fraction: 0.0, text: "Starting the installer")
        func read() -> [String] {
            guard let text = try? String(contentsOf: console, encoding: .utf8) else {
                // The console is not all UTF-8 (pacman's bars).
                guard let data = try? Data(contentsOf: console) else { return [] }
                return String(decoding: data, as: UTF8.self).components(separatedBy: "\n")
            }
            return text.components(separatedBy: "\n")
        }
        func said(_ lines: [String]) -> [String] {
            lines.compactMap { line in
                line.range(of: "underlay-image: ").map { String(line[$0.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines) }
            }
        }
        while vm.isRunning {
            usleep(300_000)
            guard let line = said(read()).last, line != last else { continue }
            last = line
            if let s = stage(line, title, arch: distro == .arch) { state = s }
            progress?(state.fraction, state.text)
        }
        let lines = said(read())
        guard lines.contains("done") else {
            if let why = lines.last(where: { $0.hasPrefix("FAILED: ") }) {
                throw failure(String(why.dropFirst("FAILED: ".count)))
            }
            // underlayd's own words go into the log beside the console's,
            // so the file named is there and says why.
            let own = (try? String(contentsOf: errors, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let how = vm.terminationReason == .uncaughtSignal
                ? "underlayd was stopped by signal \(vm.terminationStatus)"
                : "underlayd left with status \(vm.terminationStatus)"
            let note = "\n--- \(how)\n\(own)\n"
            if let h = try? FileHandle(forWritingTo: console) {
                h.seekToEndOfFile()
                h.write(Data(note.utf8))
                try? h.close()
            } else {
                try? Data(note.utf8).write(to: console)
            }
            let last = own.components(separatedBy: "\n").last { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            throw failure("The installer stopped unexpectedly (\(last ?? how)).")
        }
        guard let found = Found(share.appendingPathComponent("machine.conf")) else {
            throw failure("The installer didn't report how the system starts.")
        }
        return found
    }

    /// Where the builder is, from what it last said on the console.
    /// `title` is what is being downloaded.
    private static func stage(_ line: String, _ title: String, arch: Bool) -> (Double, String)? {
        if line.hasPrefix("partitioning") { return (0.01, "Preparing the disk") }
        if line.hasPrefix("downloading") { return (0.02, "Downloading \(title)") }
        if line.hasPrefix("downloaded ") {
            // "downloaded 123 of 456 MiB"
            let n = line.split(separator: " ").compactMap { Double($0) }
            guard n.count == 2 else { return (0.02, "Downloading \(title)") }
            // No size from the mirror: the megabytes alone, against what
            // the download has weighed of late.
            guard n[1] > 0 else {
                return (0.02 + 0.48 * min(1, n[0] / 850), "Downloading \(title), \(Int(n[0])) MB")
            }
            return (0.02 + 0.48 * min(1, n[0] / n[1]), "Downloading \(title), \(Int(n[0])) of \(Int(n[1])) MB")
        }
        if line.hasPrefix("extracting") { return (0.52, "Unpacking \(title)") }
        if line.hasPrefix("updating") { return (0.62, "Updating the system") }
        if line.hasPrefix("installing") { return (0.86, "Installing Underlay's tools") }
        // What is not Arch: the image is checked and written whole.
        if line.hasPrefix("verifying") { return (0.52, "Checking the download") }
        if line.hasPrefix("writing") { return (0.56, "Writing the disk") }
        if line.hasPrefix("labelling") { return (0.92, "Finishing") }
        if line.hasPrefix("system") { return arch ? (0.96, "Finishing") : (0.8, "Setting up the system") }
        if line == "done" { return (0.99, "Finishing") }
        return nil
    }
}
