import SwiftUI

/// The host controls access. Linux reports only which of the devices
/// attached at startup it mounted. Never interpret a reply as a path.
@MainActor
final class ShareMounts: ObservableObject {
    enum Status: String {
        case mounted, missing, absent, conflict
    }

    static weak var current: ShareMounts?
    @Published private(set) var states: [String: Status] = [:]
    @Published private(set) var retrying = false
    private var nonce: String?
    private var names: [String] = []

    func observe(_ booted: [SharedFolder]) async {
        states = [:]
        retrying = false
        nonce = nil
        names = booted.map(\.name)
        guard !names.isEmpty else { return }
        Self.current = self
        while !Task.isCancelled {
            request()
            do {
                try await Task.sleep(for: .seconds(4))
            } catch { return }
        }
    }

    func request(retry: Bool = false) {
        if retrying && !retry { return }
        if nonce != nil { states = [:] }
        let id = UUID().uuidString
        nonce = id
        retrying = retry
        Bridge.post("shares-v1", [id, retry ? "retry" : "status"] + names)
        if retry {
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(10))
                guard let self, nonce == id else { return }
                retrying = false
                states = [:]
            }
        }
    }

    static func decode(_ fields: [String], nonce: String, names: [String]) -> [String: Status]? {
        guard fields.first == nonce, fields.count == names.count + 1 else { return nil }
        var result: [String: Status] = [:]
        for (name, value) in zip(names, fields.dropFirst()) {
            guard result[name] == nil, let state = Status(rawValue: value) else { return nil }
            result[name] = state
        }
        return result
    }

    func receive(_ fields: [String]) {
        guard let nonce, let result = Self.decode(fields, nonce: nonce, names: names) else { return }
        self.nonce = nil
        retrying = false
        if states != result { states = result }
    }

    func description(_ folder: SharedFolder, booted: [SharedFolder]?) -> String? {
        guard let booted else { return nil }
        guard let active = booted.first(where: { $0.path == folder.path && $0.name == folder.name }) else {
            return "Added on next start"
        }
        let access = active.readOnly ? "read only" : "read and write"
        switch states[folder.name] {
        case .mounted: return "Mounted · \(access)"
        case .missing: return "Not mounted · \(access)"
        case .conflict: return "Another mount uses this location"
        case .absent: return "Not attached · check the Mac folder and restart"
        case nil: return "Mount unconfirmed · started with \(access)"
        }
    }
}
