import AVFoundation
import SwiftUI

/// A grant belongs to one child process. Closing settings does not stop
/// an ongoing call, but another boot must always get a new grant.
final class CameraSharing: ObservableObject {
    static let shared = CameraSharing()
    private let webcam = Webcam()
    private var endpoint: WebcamEndpoint?
    @Published private(set) var machine: String?
    @Published private(set) var enabled = false
    @Published private(set) var problem: String?
    @Published private(set) var denied = false
    private var request = UUID()

    private let ask: (@escaping (Bool) -> Void) -> Void

    init(ask: @escaping (@escaping (Bool) -> Void) -> Void = {
        AVCaptureDevice.requestAccess(for: .video, completionHandler: $0)
    }) {
        self.ask = ask
        webcam.onProblem = { [weak self] problem in
            if self?.enabled == true { self?.problem = problem }
        }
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
        request = UUID()
        enabled = false
        denied = false
        problem = nil
        webcam.useEndpoint(nil)
    }

    func enable(for id: String) {
        guard id == machine, let endpoint, endpoint.process.isRunning else { return }
        disable()
        enabled = true
        let token = request
        ask { [weak self] granted in
            DispatchQueue.main.async {
                guard let self, self.request == token, endpoint.process.isRunning else { return }
                guard granted else {
                    self.disable()
                    self.denied = true
                    return
                }
                self.webcam.useEndpoint(endpoint)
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
