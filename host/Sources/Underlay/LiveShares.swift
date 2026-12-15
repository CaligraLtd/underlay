import Foundation

/// One queue per boot. A saved preference is a request, never evidence
/// that the running VM has relinquished access to a folder.
final class LiveShares {
    struct Pending: Equatable {
        let id = UUID().uuidString
        let folder: SharedFolder
        let mode: String
        let adding: Bool

        var fields: [String] {
            [id, folder.name, mode] + (adding && mode != "query" ? [folder.path] : [])
        }
    }

    static weak var current: LiveShares?

    private(set) var effective: [SharedFolder]
    private var desired: [SharedFolder]
    private var retired = Set<String>()
    private var blocked = Set<String>()
    private var remount = Set<String>()
    private var uncertain: [String: Pending] = [:]
    private(set) var messages: [String: String] = [:]
    private(set) var pending: Pending?
    private let send: ([String]) -> Void
    var changed: () -> Void = {}

    init(_ initial: [SharedFolder], send: @escaping ([String]) -> Void = { Bridge.post("share-live-v1", $0) }) {
        effective = initial
        desired = initial
        self.send = send
    }

    /// Keep a potentially granted folder visible even if the request to
    /// add it timed out and the user has since removed it from settings.
    var unconfirmed: [SharedFolder] {
        var folders = uncertain.values.filter { $0.adding }.map(\.folder)
        if let pending, pending.adding, !folders.contains(pending.folder) { folders.append(pending.folder) }
        return folders
    }

    func update(_ folders: [SharedFolder]) {
        for name in Set((folders + desired).map(\.name)) {
            if folders.first(where: { $0.name == name }) != desired.first(where: { $0.name == name }) {
                blocked.remove(name)
                messages.removeValue(forKey: name)
            }
        }
        desired = folders
        advance()
    }

    func retry(_ name: String) {
        blocked.remove(name)
        messages.removeValue(forKey: name)
        advance()
    }

    func canRetry(_ name: String) -> Bool { blocked.contains(name) }

    private func advance() {
        guard pending == nil else { return }
        // Query a lost acknowledgement before making any more changes
        // to the same device, even when the edited value now matches.
        if let prior = uncertain.values.first(where: { !blocked.contains($0.folder.name) }) {
            return start(Pending(folder: prior.folder, mode: "query", adding: prior.adding))
        }
        for old in effective where !blocked.contains(old.name) {
            let next = desired.first { $0.name == old.name && $0.path == old.path }
            if next == old && !remount.contains(old.name) { continue }
            let mode = next.map { $0.readOnly ? "ro" : "rw" } ?? "off"
            return start(Pending(folder: old, mode: mode, adding: false))
        }
        for folder in desired where !blocked.contains(folder.name) && !retired.contains(folder.name) {
            guard !effective.contains(where: { $0.name == folder.name || $0.path == folder.path }) else { continue }
            return start(Pending(folder: folder, mode: folder.readOnly ? "ro" : "rw", adding: true))
        }
        changed()
    }

    private func start(_ request: Pending) {
        pending = request
        messages[request.folder.name] = request.mode == "query" ? "Checking access…" : "Updating access…"
        changed()
        send(request.fields)
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in self?.timeout(request.id) }
    }

    func timeout(_ id: String) {
        guard let request = pending, request.id == id else { return }
        let name = request.folder.name
        pending = nil
        uncertain[name] = request
        if request.mode == "query" {
            blocked.insert(name)
            messages[name] = "Access unconfirmed. Check again or restart Linux."
        }
        advance()
    }

    func receive(_ fields: [String]) {
        guard let request = pending, fields.count == 4, fields[0] == request.id,
              fields[1] == request.folder.name, ["ro", "rw", "off", "unknown"].contains(fields[2]) else { return }
        let name = request.folder.name, mode = fields[2], status = fields[3]
        guard mode != "unknown", status != "timeout", status != "in-progress" else {
            return timeout(request.id)
        }
        var actual = request.folder
        actual.readOnly = mode == "ro"
        if mode == "off" {
            if !request.adding { retired.insert(name) }
            effective.removeAll { $0.name == name }
        } else if let i = effective.firstIndex(where: { $0.name == name }) {
            effective[i] = actual
        } else {
            effective.append(actual)
        }
        pending = nil
        uncertain.removeValue(forKey: name)
        if request.mode != "query" { remount.remove(name) }
        messages.removeValue(forKey: name)
        if status != "ok" || (request.mode != "query" && mode != request.mode) {
            blocked.insert(name)
            switch status {
            case "busy": messages[name] = "Close files and terminals using this folder in Linux, then retry."
            case "unmounted":
                remount.insert(name)
                messages[name] = "Linux couldn’t mount the folder. Retry to mount it."
            case "conflict": messages[name] = "The mount point is in use. Restart to apply the change."
            case "unavailable": messages[name] = "Restart to apply this change."
            default: messages[name] = "Couldn’t change access. Retry or restart Linux."
            }
        }
        advance()
    }
}
