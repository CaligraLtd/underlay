import Foundation

/// A bridge is installed and managed by the Mac's administrator. The
/// machine stores the BSD interface name, never a command or socket path.
enum LAN {
    static func interfaces(in directory: String) -> [String: String] {
        let prefix = "socket_vmnet.bridged."
        let fm = FileManager.default
        var result: [String: String] = [:]
        for name in (try? fm.contentsOfDirectory(atPath: directory)) ?? [] where name.hasPrefix(prefix) {
            let nic = String(name.dropFirst(prefix.count))
            guard nic.wholeMatch(of: #/[a-zA-Z]+[0-9]+/#) != nil else { continue }
            let path = (directory as NSString).appendingPathComponent(name)
            guard let attrs = try? fm.attributesOfItem(atPath: path),
                  attrs[.type] as? FileAttributeType == .typeSocket else { continue }
            result[nic] = path
        }
        return result
    }

    static var available: [String: String] {
        ["/var/run", "/opt/homebrew/var/run", "/usr/local/var/run"].reduce(into: [:]) {
            $0.merge(interfaces(in: $1)) { first, _ in first }
        }
    }
}
