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

    /// If a quit precedes delivery of the account, the guest asks again
    /// on the console. Only non-secret, enumerated choices cross the kernel
    /// command line. Existing installations and imported disks get none.
    static func choices(_ machine: Machine) -> String {
        guard let automatic = machine.pendingAutologin,
              let desktop = machine.desktop.flatMap(Desktop.init(name:)),
              machine.kind?.desktops.contains(desktop) == true else { return "" }
        return " underlay.setup=\(desktop)-\(automatic ? 1 : 0)"
    }

    // Use fixed arguments, never interpolate account data into shell code.
    // Older images have no setup-stage. Check their actual session too.
    static func probe(desktop: Desktop, automatic: Bool) -> [String] {
        let script = #"""
        state=$(systemctl show -p ActiveState --value underlay-firstboot.service) || exit 1
        stage=$(cat /run/underlay/setup-stage 2>/dev/null || true)
        pending=/var/lib/underlay/pending-desktop
        console_login() {
            case "$1/$2" in
                none/*|hyprland/manual) return 0 ;;
                plasma/manual) ! systemctl is-enabled --quiet plasmalogin.service ;;
                *) return 1 ;;
            esac
        }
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
        elif console_login "$1" "$2"; then
            if systemctl is-active --quiet getty@tty1.service; then echo ready; else echo starting; fi
        else
            # A stale Wayland socket can survive a compositor crash. Require a
            # listening socket and live processes in the foreground session.
            starting() { echo starting; exit 0; }
            read -r uptime idle < /proc/uptime || exit 1
            seat=$(loginctl show-seat seat0 -p ActiveSession --value) || starting
            [ -n "$seat" ] || starting
            uid=$(loginctl show-session "$seat" -p User --value) || starting
            case "$uid" in ''|0|*[!0-9]*) starting ;; esac
            # Current Fedora and Ubuntu run GDM as a dynamic, high UID.
            # Only a user's session can satisfy automatic sign-in.
            class=$(loginctl show-session "$seat" -p Class --value) || starting
            case "$class/$2" in
                user/*|user-early/*|greeter/manual) ;;
                *) starting ;;
            esac
            listening=
            for socket in /run/user/"$uid"/wayland-*; do
                [ -S "$socket" ] || continue
                [ "$(stat -c %u "$socket")" = "$uid" ] || continue
                awk -v path="$socket" '$4 == "00010000" && $5 == "0001" && $6 == "01" && $8 == path { found=1 }
                    END { exit !found }' /proc/net/unix && { listening=yes; break; }
            done
            [ -n "$listening" ] || starting
            # KDE's shell and compositor are separate. A KWin splash alone
            # isn't a ready desktop; wait for plasmashell as well.
            compositor= shell=
            for file in /proc/[0-9]*/comm; do
                read -r process 2>/dev/null < "$file" || continue
                case "$1/$process" in
                    gnome/gnome-shell|plasma/plasmashell|plasma/plasma-login-gr|plasma/kwin_wayland|hyprland/Hyprland) ;;
                    *) continue ;;
                esac
                # Non-dumpable processes like KWin can have root-owned
                # proc files. Read the process's effective UID instead.
                owner=$(awk '$1 == "Uid:" { print $3 }' "${file%/*}/status" 2>/dev/null)
                [ "$owner" = "$uid" ] || continue
                start=$(awk '$3 ~ /^[RSD]$/ { print $22 }' "${file%/*}/stat" 2>/dev/null)
                [ -n "$start" ] || continue
                case "$process" in
                    plasmashell) [ "$class" != greeter ] && shell=yes ;;
                    plasma-login-gr) [ "$class" = greeter ] && shell=yes ;;
                    *) compositor=$start ;;
                esac
            done
            [ -n "$compositor" ] || starting
            [ "$1" != plasma ] || [ -n "$shell" ] || starting
            ticks=$(getconf CLK_TCK) || exit 1
            awk -v up="$uptime" -v born="$compositor" -v hz="$ticks" 'BEGIN {
                if (hz <= 0 || born <= 0) exit 1
                printf "graphical %.0f\n", (up - born / hz) * 1000
            }'
        fi
        """#
        return ["-u", "root", "--", "sh", "-c", script, "underlay-setup", "\(desktop)", automatic ? "automatic" : "manual"]
    }

    // A package manager's progress may contain ANSI escapes, overwritten
    // lines and incomplete UTF-8 at the beginning of the captured tail.
    static func logExcerpt(_ text: String?) -> String? {
        guard let text else { return nil }
        let plain = text.replacingOccurrences(of: #"\x1B\[[0-?]*[ -/]*[@-~]"#, with: "", options: .regularExpression)
        let lines = plain.split(whereSeparator: \.isNewline).compactMap { line -> String? in
            let clean = String(line.filter { $0.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) } }).trimmingCharacters(in: .whitespaces)
            return clean.isEmpty ? nil : clean
        }
        return lines.isEmpty ? nil : lines.suffix(12).joined(separator: "\n")
    }

    static func needsSession(_ desktop: Desktop, automatic: Bool) -> Bool {
        desktop == .gnome || (automatic && desktop != .none)
    }

    // Linux and the Mac have different clock origins. Compare the age
    // of the current compositor with the age of the latest attached frame
    // at probe launch. A static desktop need not redraw after a reconnect.
    static func verified(_ answer: String?, graphical: Bool, sent: UInt64, picture: UInt64?) -> String? {
        guard let answer, graphical || answer.hasPrefix("graphical ") else { return answer }
        if answer == "ready" { return "starting" }
        guard answer.hasPrefix("graphical ") else { return answer }
        guard let ms = UInt64(answer.dropFirst("graphical ".count)),
              let picture, ms >= (sent - min(sent, picture)) / 1_000_000 else { return "starting" }
        return "ready"
    }

    struct Request {
        let id = UUID().uuidString
        let connection: UInt64
        private(set) var reply: String?

        init(connection: UInt64 = 0) { self.connection = connection }

        mutating func receive(_ fields: [String], on current: UInt64 = 0) {
            guard current == connection, reply == nil, fields.count == 2,
                  fields[0] == id, FirstBoot(rawValue: fields[1]) != nil else { return }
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
        let graphical = FirstBoot.needsSession(setup.desktop, automatic: setup.automatic)
        var monitor = FirstBoot.Monitor(now: Date())
        var request: Process?
        var probe: FirstBoot.Request?
        var missed = 0
        Bridge.setupReply = nil
        firstBootWatch = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] timer in
            guard let self, let model = library?.model, model.setup?.phase == .firstBoot,
                  model.setup?.machine == setup.machine else {
                timer.invalidate()
                Bridge.setupReply = nil
                return
            }
            guard request == nil, !restarting, !stopping else { return }
            func observe(_ reply: String?, picture: UInt64? = nil) {
                guard timer.isValid, !self.restarting, !self.stopping,
                      let state = monitor.observe(reply, at: Date(), hasPicture: picture != nil) else { return }
                if state == .ready {
                    guard self.vm?.isRunning == true, model.setup?.machine == setup.machine else { return }
                    timer.invalidate()
                    Bridge.setupReply = nil
                    self.firstBootWatch = nil
                    self.firstAccount = nil
                    model.setupDone(machine: setup.machine)
                } else if model.setup?.boot != state {
                    model.setup?.boot = state
                    model.setup?.installLog = nil
                    if state == .interrupted {
                        query(["-u", "root", "--", "tail", "-c", "4096", "/var/lib/underlay/setup-desktop.log"]) { text in
                            guard model.setup?.machine == setup.machine, model.setup?.boot == .interrupted else { return }
                            model.setup?.installLog = FirstBoot.logExcerpt(text)
                        }
                    }
                }
                if state == .installing || state == .interrupted || state == .starting {
                    self.firstAccount = nil
                }
            }

            func query(_ args: [String], done: @escaping (String?) -> Void) {
                guard let sock = self.execSocket else { return done(nil) }
                let connection = Bridge.agentConnection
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
                    let result = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                    DispatchQueue.main.async {
                        request = nil
                        guard timer.isValid, connection == Bridge.agentConnection else { return }
                        done(proc.terminationStatus == 0 ? result : nil)
                    }
                }
                do {
                    try p.run()
                    request = p
                    DispatchQueue.main.asyncAfter(deadline: .now() + 10) {
                        if p.isRunning { p.terminate() }
                    }
                } catch { done(nil) }
            }

            func verify() {
                let sent = uptimeNs()
                query(args) { result in
                    let picture = self.display.latestPicture
                    observe(FirstBoot.verified(result, graphical: graphical, sent: sent, picture: picture), picture: picture)
                }
            }

            guard agentUp, vm?.isRunning == true else { return observe(nil) }
            // An unanswered request expires at the next tick. Older agents
            // don't speak setup-v1, so periodically retry the CLI instead.
            if let previous = probe {
                missed = previous.connection == Bridge.agentConnection ? missed + 1 : 0
                probe = nil
                Bridge.setupReply = nil
                observe(nil)
                if missed >= 2 {
                    missed = 0
                    return verify()
                }
            }
            let next = FirstBoot.Request(connection: Bridge.agentConnection)
            probe = next
            Bridge.setupReply = { fields in
                guard timer.isValid, !self.restarting, !self.stopping else { return }
                probe?.receive(fields, on: Bridge.agentConnection)
                guard let reply = probe?.reply else { return }
                probe = nil
                missed = 0
                Bridge.setupReply = nil
                // The native probe only checks for the existence of the
                // socket file. Check liveness and frame age before handoff.
                if reply == "ready" && (graphical || setup.desktop == .plasma) { return verify() }
                observe(reply, picture: reply == "ready" ? self.display.latestPicture : nil)
            }
            Bridge.post("setup-v1", [next.id, String(describing: setup.desktop), setup.automatic ? "automatic" : "manual"])
        }
    }
}
