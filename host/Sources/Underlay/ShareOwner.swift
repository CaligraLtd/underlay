// Discovers the guest's primary regular account UID:GID (including systemd-homed
// accounts in 60001..60513) over the exec socket and stores it on Machine so
// underlayd passes `--share-owner UID:GID` for virtio-fs shared folders.
import Foundation

enum ShareOwner {
    private static var probing = false

    /// Parses a "UID:GID" line returned by the guest probe.
    static func parse(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2,
              let uid = UInt32(parts[0]),
              let gid = UInt32(parts[1]),
              uid >= 1000, uid <= 60513, gid > 0 else { return nil }
        return "\(uid):\(gid)"
    }

    /// Queries the running guest for its first regular user UID:GID and persists
    /// it on the current Machine when it differs from the stored value.
    static func probe(execSocket: URL) {
        guard !probing else { return }
        let machineId = Machines.current.id
        probing = true

        let p = Process()
        p.executableURL = Bundled.command
        p.arguments = [
            "-u", "root", "--", "sh", "-c",
            "getent passwd | awk -F: '$3 >= 1000 && $3 <= 60513 && $1 != \"nobody\" && $1 != \"nfsnobody\" { print $3 \":\" $4; exit }'",
        ]
        p.environment = ProcessInfo.processInfo.environment.merging(["UNDERLAY_EXEC": execSocket.path]) { $1 }
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        p.terminationHandler = { proc in
            let text = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            let found = proc.terminationStatus == 0 ? parse(text) : nil
            DispatchQueue.main.async {
                probing = false
                guard let found, Machines.current.id == machineId else { return }
                if Machines.current.shareOwner != found {
                    NSLog("Underlay: recorded guest share owner %@", found)
                    Machines.update { $0.shareOwner = found }
                }
            }
        }
        do {
            try p.run()
        } catch {
            probing = false
        }
    }
}
