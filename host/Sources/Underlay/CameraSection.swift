import AVFoundation
import SwiftUI

protocol WebcamRouting: AnyObject {
    func useEndpoint(_ endpoint: WebcamEndpoint?, onProblem: ((String?) -> Void)?)
}

/// Sharing is a Mac preference for a particular installation. A live
/// connection is always scoped to one verified helper process.
final class CameraSharing: ObservableObject {
    static let shared = CameraSharing()
    private let webcam: WebcamRouting
    private let defaults: UserDefaults
    private let authorized: () -> Bool
    private var accessTimer: Timer?
    private var endpoint: WebcamEndpoint?
    private(set) var machine: Machine?
    @Published private(set) var enabled = false
    @Published private(set) var problem: String?
    private var request = UUID()

    var sleeping = false { didSet { reconcile() } }
    var sessionActive = true { didSet { reconcile() } }
    var suspended = false { didSet { reconcile() } }

    init(webcam: WebcamRouting = Webcam(), defaults: UserDefaults = .standard,
         authorized: @escaping () -> Bool = { AVCaptureDevice.authorizationStatus(for: .video) == .authorized }) {
        self.webcam = webcam
        self.defaults = defaults
        self.authorized = authorized
    }

    deinit { accessTimer?.invalidate() }

    // IDs can be reused. Include the installation date at machine.json's
    // resolution, and scope the preference to this app's support directory.
    private func key(_ id: String) -> String { "cameraSharing/" + Machines.root.appendingPathComponent(id).path }

    func shares(_ target: Machine) -> Bool {
        defaults.object(forKey: key(target.id)) as? Int == Int(target.created.timeIntervalSince1970)
    }

    func setSharing(_ on: Bool, for target: Machine) {
        if !on { forget(target.id); return }
        guard authorized() else { return }
        objectWillChange.send()
        defaults.set(Int(target.created.timeIntervalSince1970), forKey: key(target.id))
        if machine?.id == target.id { reconcile() }
    }

    func forget(_ id: String) {
        objectWillChange.send()
        defaults.removeObject(forKey: key(id))
        if machine?.id == id { stop() }
    }

    func attach(machine: Machine, endpoint: WebcamEndpoint) {
        detach()
        self.endpoint = endpoint
        self.machine = machine
        reconcile()
    }

    func detach() {
        stop()
        endpoint = nil
        machine = nil
        suspended = false
    }

    private func stop() {
        accessTimer?.invalidate()
        accessTimer = nil
        request = UUID()
        enabled = false
        problem = nil
        webcam.useEndpoint(nil, onProblem: nil)
    }

    // Setup owns permission prompts. Never prompt in the background or
    // reopen the relay after a detected revocation without a new opt-in.
    private func reconcile() {
        guard let machine, let endpoint else { return }
        guard endpoint.process.isRunning else { detach(); return }
        guard shares(machine), sessionActive, !sleeping, !suspended else {
            if enabled { stop() }
            return
        }
        guard authorized() else { forget(machine.id); return }
        guard !enabled else { return }
        enabled = true
        let token = request
        accessTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            self?.refreshAccess()
        }
        webcam.useEndpoint(endpoint) { [weak self] problem in
            guard let self, self.request == token else { return }
            self.problem = problem
        }
    }

    @discardableResult
    func refreshAccess() -> Bool {
        guard enabled else { return false }
        reconcile()
        return enabled
    }
}

struct CameraControl: View {
    let machine: Machine
    let allowed: Bool
    @ObservedObject private var camera = CameraSharing.shared

    var body: some View {
        Toggle(isOn: Binding(
            get: { camera.shares(machine) },
            set: { camera.setSharing($0, for: machine) }
        )) {
            Text("Share the built-in camera")
            Text(allowed ? "Linux apps can use the camera whenever this machine runs."
                         : "Allow camera access in Permissions.")
        }
        .disabled(!allowed && !camera.shares(machine))
        if camera.machine?.id == machine.id, let problem = camera.problem {
            Text(problem).foregroundStyle(.secondary)
        }
    }
}
