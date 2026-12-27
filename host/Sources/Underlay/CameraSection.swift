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

    // Sharing owns permission prompts. Never prompt in the background or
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
    @ObservedObject var preferences: AppPreferences
    @ObservedObject private var camera = CameraSharing.shared
    @State private var waiting = false

    private func share(_ enabled: Bool) {
        guard enabled, preferences.access.camera == .notDetermined else {
            camera.setSharing(enabled, for: machine)
            return
        }
        waiting = true
        let target = machine
        AVCaptureDevice.requestAccess(for: .video) { granted in
            DispatchQueue.main.async {
                waiting = false
                preferences.refreshPermissions()
                if granted, Machines.all.contains(where: { $0.id == target.id && Int($0.created.timeIntervalSince1970) == Int(target.created.timeIntervalSince1970) }) {
                    camera.setSharing(true, for: target)
                }
            }
        }
    }

    var body: some View {
        let status = preferences.access.camera
        if (status == .denied || status == .restricted) && !camera.shares(machine) {
            LabeledContent {
                AccessAction(item: .camera, status: status, refresh: preferences.refreshPermissions)
            } label: { Text("Built-in camera") }
        } else {
            Toggle(isOn: Binding(get: { camera.shares(machine) }, set: share)) {
                Text("Share the built-in camera")
                Text("Linux apps can use the camera whenever this machine runs.")
            }.disabled(waiting)
        }
        if camera.machine?.id == machine.id, let problem = camera.problem {
            Text(problem).foregroundStyle(.secondary)
        }
    }
}
