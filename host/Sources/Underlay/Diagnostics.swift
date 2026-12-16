import SwiftUI
import UniformTypeIdentifiers

/// The report is assembled from known fields. In particular, never attach
/// the console, machine.json, a log line or the guest's free-form strings.
struct Diagnostics: Identifiable {
    let id = UUID()
    let text: String

    static func guest(_ machine: Machine) -> String {
        let desktop = machine.desktop.flatMap(Desktop.init(name:))?.title ?? "Unknown"
        let mesa = machine.mesa ?? ""
        let parts = mesa.split(separator: ".", omittingEmptySubsequences: false)
        let version = (2...4).contains(parts.count) && parts.allSatisfy {
            (1...4).contains($0.utf8.count) && $0.utf8.allSatisfy { (48...57).contains($0) }
        } ? mesa : (mesa == "none" ? "Unavailable" : "Unknown")
        return """
        Distribution  \(machine.kind?.title ?? "Other")
        Desktop       \(desktop)
        Guest Mesa    \(version)
        """
    }

    /// The VM helper replaces its log at launch. Only count known messages
    /// in a bounded tail, including when a crash has already closed the VM.
    static func failures(in log: URL) -> [String] {
        let limit: UInt64 = 512 * 1024
        guard let file = try? FileHandle(forReadingFrom: log) else { return ["VM log unavailable"] }
        defer { try? file.close() }
        do {
            let size = try file.seekToEnd()
            try file.seek(toOffset: size > limit ? size - limit : 0)
            let data = try file.read(upToCount: Int(limit)) ?? Data()
            let signatures = [
                ("Pipeline compilation", "render pipeline compilation failed at first use"),
                ("Metal copy", "Metal copy failed"),
                ("Vulkan device lost", "VK_ERROR_DEVICE_LOST"),
                ("GPU memory exhausted", "VK_ERROR_OUT_OF_DEVICE_MEMORY"),
                ("Host memory exhausted", "VK_ERROR_OUT_OF_HOST_MEMORY"),
                ("Unsupported display format", "RGBA scanouts unsupported"),
                ("Display disconnected", "no longer sending frames"),
                ("Memory reclamation unavailable", "memory reclamation unavailable"),
            ]
            let matches: [String] = signatures.compactMap { label, signature in
                let needle = Data(signature.utf8)
                var start = data.startIndex, count = 0
                while let hit = data.range(of: needle, in: start..<data.endIndex) {
                    count += 1
                    start = hit.upperBound
                }
                return count == 0 ? nil : "\(label)  \(count)"
            }
            return matches.isEmpty ? ["No matching entries"] : matches
        } catch {
            return ["VM log unavailable"]
        }
    }

    static func display(_ mode: ScreenMode, _ meter: Stutter.Meter, dropped: UInt32) -> [String] {
        var lines = ["Display \(meter.scanout + 1)  \(mode.width) × \(mode.height) at \(mode.hz) Hz",
                     "Surface drops  \(dropped)"]
        let counts = meter.counts
        lines.append("Hitches  \(counts.shader) shader, \(counts.host) host, \(counts.guest) guest")
        let frames = meter.frames
        guard !frames.isEmpty else { return lines }
        func p95(_ key: KeyPath<Stutter.Frame, UInt64>) -> String {
            let values = frames.map { $0[keyPath: key] }.sorted()
            return String(format: "%.2f", Double(values[(values.count * 95 - 1) / 100]) / 1e6)
        }
        lines.append("Last \(frames.count) frames, p95 in ms")
        lines.append("Transport \(p95(\.transport))   Layer \(p95(\.apply))   Vsync wait \(p95(\.wait))")
        return lines
    }
}

extension App {
    func diagnostics() -> Diagnostics {
        let info = ProcessInfo.processInfo
        let os = info.operatingSystemVersion
        let app = Bundle.main
        let version = app.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Development"
        var lines = ["Underlay \(version)", "macOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
                     "Mac  \(info.activeProcessorCount) CPUs, \(info.physicalMemory >> 20) MiB"]
        if let builds = app.object(forInfoDictionaryKey: "UnderlayGraphicsBuilds") as? [String: String] {
            for (name, hash) in builds.sorted(by: { $0.key < $1.key }) { lines.append("\(name)  \(hash)") }
        }
        if vm?.isRunning == true {
            lines += ["", "Current session"]
            if options.bundled { lines.append(Diagnostics.guest(Machines.current)) }
            if let boot = bootedWith {
                lines.append("VM  \(boot.cpus) CPUs, \(boot.memoryMiB) MiB, nested virtualization \(boot.nested ? "on" : "off")")
            }
            let stats = Stutter.compiled
            lines.append("Pipelines  \(stats.compiles) built, \(stats.waits) waits, \(stats.waitNs / 1_000_000) ms waiting")
            for slot in pacers.keys.sorted() {
                guard let pacer = pacers[slot], let mode = modes[slot] else { continue }
                lines += [""] + Diagnostics.display(mode, pacer.meter, dropped: pacer.surfaceDrops)
            }
        } else {
            lines += ["", "No machine running"]
        }
        if options.bundled {
            lines += ["", "Known errors in the latest VM log (last 512 KiB)"]
            lines += Diagnostics.failures(in: Bundled.underlaydLog)
        }
        if !desktopHistory.lines.isEmpty {
            lines += ["", "Recent desktop events"] + desktopHistory.lines
        }
        return Diagnostics(text: lines.joined(separator: "\n") + "\n")
    }
}

struct DiagnosticPreview: View {
    let report: Diagnostics
    @Environment(\.dismiss) private var dismiss
    @State private var exporting = false
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Diagnostic Report").font(.title2.weight(.semibold))
            Text("Review the details before sharing. Underlay sends nothing automatically.")
                .foregroundStyle(.secondary)
            ScrollView {
                Text(report.text).font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(12)
            }
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
            if let failure { Text(failure).foregroundStyle(Theme.red) }
            HStack {
                Spacer()
                Button("Close") { dismiss() }.ubutton(.secondary).keyboardShortcut(.cancelAction)
                Button("Save…") { exporting = true }.ubutton(.primary).keyboardShortcut(.defaultAction)
            }
        }
        .padding(24).frame(width: 560, height: 480)
        .fileExporter(isPresented: $exporting, document: ReportFile(text: report.text),
                      contentType: .plainText, defaultFilename: "Underlay Diagnostics.txt") { result in
            switch result {
            case .success: dismiss()
            case .failure(let error): failure = error.localizedDescription
            }
        }
    }

    struct ReportFile: FileDocument {
        static var readableContentTypes: [UTType] { [.plainText] }
        let text: String
        init(text: String) { self.text = text }
        init(configuration: ReadConfiguration) throws {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
            FileWrapper(regularFileWithContents: Data(text.utf8))
        }
    }
}

/// Only fixed event names and presentation state. No titles, keys, device
/// names, app identities, clipboard data or guest-provided text.
struct DesktopHistory {
    enum Event: String {
        case open, park, suspend, resume, sleep, wake, space, visibility
        case capture, release, retry, fallback, unavailable, escape, notification
    }

    private(set) var lines: [String] = []
    private var start: TimeInterval?
    mutating func record(_ event: Event, windowed: Bool, paused: Bool, visible: Int, total: Int,
                         active: Bool, captured: Bool, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        if start == nil { start = now }
        let elapsed = Int((now - (start ?? now)) * 1000)
        let state = [windowed ? "window" : "full", paused ? "paused" : "awake",
                     active ? "active" : "background", captured ? "captured" : "free"]
        lines.append("+\(elapsed)ms  \(event.rawValue)  \(visible)/\(total) visible  " + state.joined(separator: " "))
        if lines.count > 48 { lines.removeFirst() }
    }
}

extension App {
    func recordDesktop(_ event: DesktopHistory.Event) {
        desktopHistory.record(event, windowed: options.windowed, paused: sleep.paused,
                              visible: windows.values.filter { $0.presentedOnCurrentDesktop }.count,
                              total: windows.count, active: NSApp.isActive, captured: capture.on)
    }
}
