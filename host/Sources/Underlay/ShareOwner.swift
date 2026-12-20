// Discovers the guest's primary regular account UID:GID (including systemd-homed
// accounts in 60001..60513) over the exec socket and stores it on Machine so
// underlayd passes `--share-owner UID:GID` for virtio-fs shared folders.
import Foundation

enum ShareOwner {
    static let topic = "share-owner-v1"
    private static var probing = false
    private static var lastProbe: Date = .distantPast
    private static var pending: (execSocket: URL, control: Control, throttle: TimeInterval)?
    private static var scheduled = false

    private static let probeCommand = #"""
        s=$(loginctl show-seat seat0 -p ActiveSession --value 2>/dev/null)
        if [ -n "$s" ]; then
            u=$(loginctl show-session "$s" -p Class -p Remote -p User 2>/dev/null | awk -F= '$1=="Class"{c=$2} $1=="Remote"{r=$2} $1=="User"{u=$2} END{if(r=="no" && c ~ /^user/ && u != "") print u}')
            if [ -n "$u" ]; then
                out=$(getent passwd "$u" | awk -F: '$3 >= 1000 && $3 <= 60513 && $4 > 0 && $4 <= 60513 && $1 != "nobody" && $1 != "nfsnobody" { print $3 ":" $4; exit }')
                if [ -n "$out" ]; then echo "$out"; exit 0; fi
            fi
        fi
        getent passwd | awk -F: '$3 >= 1000 && $3 <= 60513 && $4 > 0 && $4 <= 60513 && $1 != "nobody" && $1 != "nfsnobody" { print $3 ":" $4; exit }'
        """#

    /// Parses a "UID:GID" line returned by the guest probe.
    static func parse(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2,
              let uid = UInt32(parts[0]),
              let gid = UInt32(parts[1]),
              uid >= 1000, uid <= 60513, gid > 0, gid <= 60513 else { return nil }
        return "\(uid):\(gid)"
    }

    /// Persists a discovered guest share owner on the current Machine when it changed.
    static func record(_ found: String) {
        guard Machines.current.shareOwner != found else { return }
        NSLog("Underlay: recorded guest share owner %@", found)
        Machines.update { $0.shareOwner = found }
    }

    /// Queries the running guest for its active desktop user (or first regular
    /// user) UID:GID, persists it on the current Machine, and pushes it live to
    /// underlayd over the trusted control socket. Coalesces overlapping or
    /// throttled triggers into one follow-up probe so edge triggers are not lost.
    static func probe(execSocket: URL, for control: Control, throttle: TimeInterval = 0) {
        DispatchQueue.main.async {
            guard control === Bridge.current else { return }
            let now = Date()
            let wait = throttle > 0 ? throttle - now.timeIntervalSince(lastProbe) : 0
            if probing || wait > 0 {
                let existingThrottle = pending?.control === control ? pending?.throttle : nil
                let nextThrottle = existingThrottle.map { min($0, throttle) } ?? throttle
                pending = (execSocket, control, nextThrottle)
                if !probing, !scheduled, wait > 0 {
                    scheduled = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + wait) {
                        scheduled = false
                        drainPending()
                    }
                }
                return
            }
            pending = nil
            runProbe(execSocket: execSocket, for: control)
        }
    }

    private static func drainPending() {
        guard !probing, let next = pending else { return }
        guard next.control === Bridge.current else { pending = nil; return }
        let wait = next.throttle > 0 ? next.throttle - Date().timeIntervalSince(lastProbe) : 0
        if wait > 0 {
            if !scheduled {
                scheduled = true
                DispatchQueue.main.asyncAfter(deadline: .now() + wait) {
                    scheduled = false
                    drainPending()
                }
            }
            return
        }
        pending = nil
        runProbe(execSocket: next.execSocket, for: next.control)
    }

    private static func runProbe(execSocket: URL, for control: Control) {
        let machineId = Machines.current.id
        probing = true
        lastProbe = Date()

        let p = Process()
        p.executableURL = Bundled.command
        p.arguments = ["-u", "root", "--", "sh", "-c", probeCommand]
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
                if let found, control === Bridge.current, Machines.current.id == machineId {
                    record(found)
                    Bridge.post(topic, [found])
                }
                drainPending()
            }
        }
        do {
            try p.run()
        } catch {
            probing = false
            drainPending()
        }
    }
}
