// First-boot observations come from the guest. The VM being alive, the
// account existing and the desktop accepting a login are distinct events.
import Foundation

enum FirstBoot: String {
    case booting, account, installing, starting, failed, interrupted, unreachable, delayed, ready

    var needsAttention: Bool {
        switch self {
        case .account, .failed, .interrupted, .unreachable, .delayed: true
        default: false
        }
    }

    // Use fixed arguments, never interpolate account data into shell code.
    // Older images have no setup-stage. Check their actual session too.
    static func probe(desktop: Desktop, automatic: Bool) -> [String] {
        let script = #"""
        state=$(systemctl show -p ActiveState --value underlay-firstboot.service) || exit 1
        stage=$(cat /run/underlay/setup-stage 2>/dev/null)
        pending=/var/lib/underlay/pending-desktop
        if [ "$state" = failed ]; then
            if [ -s "$pending" ]; then echo interrupted; else echo failed; fi
        elif [ "$state" = activating ]; then
            case "$stage" in
                account) echo account ;;
                installing) echo installing ;;
                *) echo booting ;;
            esac
        elif [ "$state" != active ] && [ "$state" != inactive ]; then
            echo booting
        elif [ ! -e /var/lib/underlay/user-created ]; then
            echo booting
        elif [ -s "$pending" ]; then
            echo installing
        elif [ "$1" != none ] && [ ! -s /etc/underlay/session ]; then
            echo failed
        elif [ "$1" = none ] || { [ "$2" = manual ] && [ "$1" != gnome ]; }; then
            if systemctl is-active --quiet getty@tty1.service; then echo ready; else echo starting; fi
        else
            for socket in /run/user/*/wayland-*; do
                [ -S "$socket" ] || continue
                uid=${socket#/run/user/}
                uid=${uid%%/*}
                if [ "$2" = automatic ] && [ "$uid" -lt 1000 ]; then continue; fi
                for file in /proc/[0-9]*/comm; do
                    read -r process 2>/dev/null < "$file" || continue
                    case "$1/$process" in
                        gnome/gnome-shell|plasma/plasmashell|hyprland/Hyprland)
                            [ "$(stat -c %u "$file" 2>/dev/null)" = "$uid" ] || continue
                            echo ready
                            exit 0 ;;
                    esac
                done
            done
            echo starting
        fi
        """#
        return ["-u", "root", "--", "sh", "-c", script, "underlay-setup", "\(desktop)", automatic ? "automatic" : "manual"]
    }

    struct Request {
        let id = UUID().uuidString
        var reply: String?

        mutating func receive(_ fields: [String]) {
            guard fields.count == 2, fields[0] == id, FirstBoot(rawValue: fields[1]) != nil else { return }
            reply = fields[1]
        }
    }

    struct Monitor {
        private var lastAnswer: Date
        private var startingSince: Date?
        init(now: Date) { lastAnswer = now }

        mutating func observe(_ answer: String?, at now: Date, hasPicture: Bool = true) -> FirstBoot? {
            guard let answer, var state = FirstBoot(rawValue: answer) else {
                return now.timeIntervalSince(lastAnswer) >= 60 ? .unreachable : nil
            }
            if state == .ready && !hasPicture { state = .starting }
            lastAnswer = now
            if state == .starting || state == .booting {
                let began = startingSince ?? now
                startingSince = began
                if now.timeIntervalSince(began) >= 90 { return .delayed }
            } else {
                startingSince = nil
            }
            return state
        }
    }
}

// One bounded request at a time. Discard replies from a previous boot.
extension App {
    func watchFirstBoot() {
        firstBootWatch?.invalidate()
        guard let setup = library?.model.setup, setup.phase == .firstBoot else { return }
        let args = FirstBoot.probe(desktop: setup.desktop, automatic: setup.automatic)
        var monitor = FirstBoot.Monitor(now: Date())
        var request: Process?
        var probe: FirstBoot.Request?
        var missed = 0
        Bridge.setupReply = { probe?.receive($0) }
        firstBootWatch = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] timer in
            guard let self, let model = library?.model, model.setup?.phase == .firstBoot else {
                timer.invalidate()
                Bridge.setupReply = nil
                return
            }
            guard request == nil, !restarting, !stopping else { return }
            func observe(_ reply: String?) {
                guard timer.isValid, let state = monitor.observe(reply, at: Date(), hasPicture: self.display.hasPicture) else { return }
                if state == .ready {
                    timer.invalidate()
                    Bridge.setupReply = nil
                    self.firstBootWatch = nil
                    self.firstAccount = nil
                    model.setupDone()
                } else if model.setup?.boot != state {
                    model.setup?.boot = state
                }
                if state == .installing || state == .interrupted || state == .starting {
                    self.firstAccount = nil
                }
            }
            guard agentUp, vm?.isRunning == true else { return observe(nil) }
            // A fresh nonce for every poll rejects replies from a previous
            // request, including a previous boot of this same machine.
            let previous = probe
            let next = FirstBoot.Request()
            probe = next
            Bridge.post("setup-v1", [next.id, String(describing: setup.desktop), setup.automatic ? "automatic" : "manual"])
            if let reply = previous?.reply {
                missed = 0
                return observe(reply)
            }
            if previous != nil { missed += 1 }
            // Older agents ignore this topic. Keep their compatibility
            // probe until a native response arrives.
            guard missed >= 2, let sock = execSocket else { return observe(nil) }
            let p = Process()
            p.executableURL = Bundled.command
            p.arguments = args
            p.environment = ProcessInfo.processInfo.environment.merging(["UNDERLAY_EXEC": sock.path]) { $1 }
            let out = Pipe()
            p.standardOutput = out
            p.standardError = FileHandle.nullDevice
            p.standardInput = FileHandle.nullDevice
            p.terminationHandler = { proc in
                let data = out.fileHandleForReading.readDataToEndOfFile()
                let result = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
                DispatchQueue.main.async {
                    request = nil
                    if !self.restarting, !self.stopping { observe(probe?.reply ?? (proc.terminationStatus == 0 ? result : nil)) }
                }
            }
            do {
                try p.run()
                request = p
                DispatchQueue.main.asyncAfter(deadline: .now() + 10) {
                    if p.isRunning { p.terminate() }
                }
            } catch { observe(nil) }
        }
    }
}
