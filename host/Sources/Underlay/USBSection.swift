import SwiftUI

struct USBChoice: Identifiable {
    let id: String
    let name: String

    // Only the canonical device ID reaches the shell. Neither the name
    // provided by the device nor any part of it belongs in the command.
    init?(_ line: Substring) {
        let fields = line.split(separator: " ", maxSplits: 1)
        guard fields.count == 2,
              fields[0].wholeMatch(of: #/[0-9a-f]{4}:[0-9a-f]{4}@[0-9a-f]{8}-[0-9a-f]{16}/#) != nil else { return nil }
        id = String(fields[0])
        name = String(fields[1]).trimmingCharacters(in: .whitespaces)
    }

    func command(helper: URL, socket: URL, pid: pid_t) -> String {
        func quote(_ path: String) -> String {
            "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }
        return "sudo " + quote(helper.path) + " attach --socket " + quote(socket.path) + " --pid \(pid) " + id
    }

    static func scan() throws -> [USBChoice] {
        let process = Process()
        process.executableURL = Bundled.usbHelper
        process.arguments = ["list"]
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let bytes = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw CocoaError(.fileReadUnknown) }
        return String(decoding: bytes, as: UTF8.self).split(separator: "\n").compactMap(USBChoice.init)
    }
}

struct USBSection: View {
    let socket: URL?
    @State private var choices: [USBChoice]?
    @State private var scanning = false
    @State private var failure: String?
    @State private var copied: String?

    var body: some View {
        Section {
            if let socket {
                if let failure {
                    Text(failure).foregroundStyle(.secondary)
                } else if let choices, choices.isEmpty {
                    Text("No external USB devices found.").foregroundStyle(.secondary)
                }
                ForEach(choices ?? []) { device in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(device.name).lineLimit(1)
                            Text(device.id).font(.callout.monospaced()).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(copied == device.id ? "Copied" : "Copy Attach Command") {
                            guard socket == Bundled.usbSocket, let process = Bundled.usbProcess, process.isRunning else {
                                failure = "The machine stopped. Start it again before sharing a device."
                                return
                            }
                            NSPasteboard.general.clearContents()
                            if NSPasteboard.general.setString(device.command(helper: Bundled.usbHelper, socket: socket, pid: process.processIdentifier), forType: .string) {
                                copied = device.id
                            }
                        }
                    }
                }
                Button(scanning ? "Looking for Devices…" : choices == nil ? "Find USB Devices" : "Refresh Devices") {
                    scanning = true
                    copied = nil
                    failure = nil
                    Task {
                        defer { scanning = false }
                        do {
                            let devices = try await Task.detached { try USBChoice.scan() }.value
                            if socket == Bundled.usbSocket { choices = devices }
                        } catch {
                            choices = nil
                            failure = "Couldn’t list USB devices. " + error.localizedDescription
                        }
                    }
                }.disabled(scanning)
            } else {
                Text("Start this machine to share a USB device.").foregroundStyle(.secondary)
            }
        } header: {
            Text("USB devices (experimental)")
        } footer: {
            if socket != nil {
                Text("Eject mounted volumes first. Run the copied command in Mac Terminal with administrator access. Linux gets exclusive control until you press Control-C in Terminal. Cameras and USB audio aren’t supported.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .onChange(of: socket) {
            choices = nil
            copied = nil
            failure = nil
        }
    }
}
