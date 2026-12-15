import AVFoundation
import SwiftUI

protocol WebcamRouting: AnyObject {
    func useEndpoint(_ endpoint: WebcamEndpoint?, onProblem: ((String?) -> Void)?)
}

/// A grant belongs to one child process. Closing settings does not stop
/// an ongoing call, but another boot must always get a new grant.
final class CameraSharing: ObservableObject {
    static let shared = CameraSharing()
    private let webcam: WebcamRouting
    private let authorized: () -> Bool
    private var accessTimer: Timer?
    private var endpoint: WebcamEndpoint?
    @Published private(set) var machine: String?
    @Published private(set) var enabled = false
    @Published private(set) var problem: String?
    @Published private(set) var denied = false
    private var request = UUID()

    private let ask: (@escaping (Bool) -> Void) -> Void

    init(webcam: WebcamRouting = Webcam(),
         authorized: @escaping () -> Bool = { AVCaptureDevice.authorizationStatus(for: .video) == .authorized },
         ask: @escaping (@escaping (Bool) -> Void) -> Void = {
             AVCaptureDevice.requestAccess(for: .video, completionHandler: $0)
         }) {
        self.webcam = webcam
        self.authorized = authorized
        self.ask = ask
    }

    deinit { accessTimer?.invalidate() }

    // Revocation also matters when no app is requesting frames. A later
    // grant in System Settings must not silently restart this session.
    @discardableResult
    func refreshAccess() -> Bool {
        guard enabled else { return false }
        guard endpoint?.process.isRunning == true else { detach(); return false }
        guard authorized() else {
            disable()
            denied = true
            return false
        }
        return true
    }

    func attach(machine: String, endpoint: WebcamEndpoint) {
        disable()
        self.endpoint = endpoint
        self.machine = machine
    }

    func detach() {
        disable()
        endpoint = nil
        machine = nil
    }

    func disable() {
        accessTimer?.invalidate()
        accessTimer = nil
        request = UUID()
        enabled = false
        denied = false
        problem = nil
        webcam.useEndpoint(nil, onProblem: nil)
    }

    func enable(for id: String) {
        guard id == machine, let endpoint, endpoint.process.isRunning else { return }
        disable()
        enabled = true
        let token = request
        ask { [weak self] granted in
            DispatchQueue.main.async {
                guard let self, self.request == token else { return }
                guard endpoint.process.isRunning else { self.detach(); return }
                guard granted else {
                    self.disable()
                    self.denied = true
                    return
                }
                guard self.refreshAccess() else { return }
                self.accessTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                    self?.refreshAccess()
                }
                self.webcam.useEndpoint(endpoint) { [weak self] problem in
                    guard let self, self.request == token else { return }
                    self.problem = problem
                }
            }
        }
    }
}

struct CameraSection: View {
    let machineID: String
    @ObservedObject private var camera = CameraSharing.shared

    var body: some View {
        let running = camera.machine == machineID
        Section {
            Toggle("Share the built-in camera", isOn: Binding(
                get: { running && camera.enabled },
                set: { on in
                    guard running else { return }
                    if on { camera.enable(for: machineID) } else { camera.disable() }
                }
            )).disabled(!running)
            if running, camera.denied {
                Button("Open Camera Privacy Settings…") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") {
                        NSWorkspace.shared.open(url)
                    }
                }
            }
            if running, let problem = camera.problem {
                Text(problem).foregroundStyle(.secondary)
            }
        } header: {
            Text("Camera")
        } footer: {
            Text(running
                 ? "Any Linux app with camera access can request video while sharing is on. Sharing ends at sleep or restart."
                 : "Start this machine to share the Mac’s built-in camera.")
                .font(.callout).foregroundStyle(.secondary)
        }
    }
}
