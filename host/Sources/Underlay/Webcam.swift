// Adapted from Robert Borg, seg6/underlay PR #5 (76d2ad8), GPL-3.0-only.
import AVFoundation
import Darwin
import Foundation
import VideoToolbox

enum WebcamRequest: UInt8 {
    case stop = 0
    case frame = 1
}

struct WebcamDemand {
    private var expires: ContinuousClock.Instant?

    mutating func accept(_ request: WebcamRequest, at now: ContinuousClock.Instant = .now) {
        switch request {
        case .stop: expires = nil
        case .frame:
            // The guest waits up to twelve seconds for the first byte.
            expires = now + (expires == nil ? .seconds(10) : .seconds(2))
        }
    }

    mutating func frameReady(at now: ContinuousClock.Instant = .now) {
        // Once the first frame arrives, give it the normal send deadline.
        expires = now + .seconds(2)
    }

    func active(at now: ContinuousClock.Instant = .now) -> Bool {
        expires.map { $0 > now } ?? false
    }
}

struct WebcamEndpoint: Equatable {
    let path: String
    let process: Process

    func openSocket() -> Int32? {
        guard process.isRunning else { return nil }
        var address = sockaddr_un()
        let name = path.utf8CString
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard name.count > 1, name.count <= capacity,
              !name.dropLast().contains(0) else { return nil }
        name.withUnsafeBytes { source in
            withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: source) }
        }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size - capacity + name.count)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var verified = false
        defer {
            if !verified { close(fd) }
        }
        var noSignal: Int32 = 1
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
              fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout.size(ofValue: noSignal))) == 0
        else { return nil }
        let addressLength = socklen_t(address.sun_len)
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, addressLength) }
        }
        guard connected == 0 else { return nil }

        // Check the connected descriptor before the greeting or any video goes out.
        // Retain the launched Process so retries also stop when that child exits.
        var peer: pid_t = 0
        var size = socklen_t(MemoryLayout.size(ofValue: peer))
        verified = getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &peer, &size) == 0 &&
            size == MemoryLayout.size(ofValue: peer) && peer == process.processIdentifier && process.isRunning
        return verified ? fd : nil
    }
}

/// A frame is sent only in response to a request. One request at a time
/// bounds buffering even when the guest stops reading.
final class Webcam: NSObject, WebcamRouting, AVCaptureVideoDataOutputSampleBufferDelegate {
    static let width = 1280
    static let height = 720
    private let queue = DispatchQueue(label: "underlay.camera", qos: .userInitiated)
    private let sessionQueue = DispatchQueue(label: "underlay.camera.session", qos: .userInitiated)
    private var endpoint: WebcamEndpoint?
    private var device: AVCaptureDevice?
    private var suspension: NSKeyValueObservation?
    private var reconnect: DispatchWorkItem?
    private var retryDelay = 2
    private var captureFailures = 0
    private var connection: DispatchIO?
    private var session: AVCaptureSession?
    private var output: AVCaptureVideoDataOutput?
    private var packer: WebcamFramePacker?
    private var demand = WebcamDemand()
    private var readingRequest = false
    private var awaitingFrame = false
    private var sendingFrame = false
    private var watchdog: DispatchSourceTimer?
    private var onProblem: ((String?) -> Void)?
    private var problem: String? {
        didSet {
            guard problem != oldValue else { return }
            if let problem { NSLog("Underlay: %@", problem) }
            DispatchQueue.main.async { [onProblem, problem] in onProblem?(problem) }
        }
    }

    override init() {
        super.init()
        for name in [AVCaptureDevice.wasConnectedNotification, AVCaptureDevice.wasDisconnectedNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(deviceChanged), name: name, object: nil)
        }
    }

    func useEndpoint(_ endpoint: WebcamEndpoint?, onProblem: ((String?) -> Void)?) {
        queue.async { [weak self] in
            guard let self, self.endpoint != endpoint else { return }
            self.onProblem = onProblem
            self.endpoint = endpoint
            refreshDevice()
        }
    }

    @objc private func deviceChanged(_ note: Notification) {
        guard let device = note.object as? AVCaptureDevice, device.deviceType == .builtInWideAngleCamera else { return }
        queue.async { [weak self] in self?.refreshDevice() }
    }

    private func refreshDevice() {
        disconnect()
        retryDelay = 2
        captureFailures = 0
        suspension = nil
        device = nil
        guard endpoint != nil else { problem = nil; return }
        guard let camera = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .unspecified),
              camera.isConnected else {
            problem = "No built-in camera is available."
            return
        }
        device = camera
        // The camera can stay connected while a MacBook's lid is closed.
        suspension = camera.observe(\.isSuspended) { [weak self] _, _ in
            self?.queue.async { [weak self] in self?.refreshDevice() }
        }
        if camera.isSuspended {
            problem = "The built-in camera is suspended. Open the lid to resume sharing."
            return
        }
        problem = nil
        connect()
    }

    private func connect() {
        guard connection == nil, let endpoint, endpoint.process.isRunning,
              let device, device.isConnected, !device.isSuspended else { return }
        guard let fd = endpoint.openSocket() else {
            if retryDelay >= 32 {
                problem = "The camera socket is unavailable. Check the VM log and restart Linux."
            } else {
                retry("The camera socket is unavailable.")
            }
            return
        }
        let link = DispatchIO(type: .stream, fileDescriptor: fd, queue: queue) { _ in close(fd) }
        connection = link
        let hello = Array("ULCAM1\n".utf8).withUnsafeBytes { DispatchData(bytes: $0) }
        send(hello, to: link)
    }

    private func captureFailed(_ reason: String) {
        captureFailures += 1
        if captureFailures >= 3 {
            disconnect()
            problem = reason + " Turn camera sharing off and on to try again."
            return
        }
        retry(reason)
    }

    private func retry(_ reason: String) {
        disconnect()
        // The relay can be ready well before Linux has finished booting.
        if retryDelay > 2 || captureFailures > 0 { problem = reason + " Retrying…" }
        let work = DispatchWorkItem { [weak self] in self?.connect() }
        reconnect = work
        queue.asyncAfter(deadline: .now() + .seconds(retryDelay), execute: work)
        retryDelay = min(retryDelay * 2, 32)
    }

    private func disconnect() {
        reconnect?.cancel()
        reconnect = nil
        let old = connection
        connection = nil
        old?.close(flags: .stop)
        readingRequest = false
        sendingFrame = false
        stopCapture()
    }

    private func receive(from link: DispatchIO) {
        guard !readingRequest, !sendingFrame else { return }
        readingRequest = true
        link.read(offset: 0, length: 1, queue: queue) { [weak self, weak link] done, data, error in
            guard done, let self, let link, connection === link else { return }
            readingRequest = false
            guard error == 0, let byte = data?.first, let request = WebcamRequest(rawValue: byte) else {
                retry("The Linux camera receiver disconnected.")
                return
            }
            problem = nil
            retryDelay = 2
            switch request {
            case .stop:
                let cancelled = awaitingFrame
                stopCapture()
                if cancelled {
                    // The guest drains exactly one fixed-size reply even if
                    // STOP beats the first sample. Never send camera data here.
                    let zeros = Data(count: Self.width * Self.height * 3 / 2)
                    send(zeros.withUnsafeBytes { DispatchData(bytes: $0) }, to: link)
                } else {
                    receive(from: link)
                }
            case .frame:
                guard !awaitingFrame else {
                    retry("The Linux camera receiver requested overlapping frames.")
                    return
                }
                demand.accept(request)
                awaitingFrame = true
                // Listen for STOP or EOF while AVFoundation starts.
                receive(from: link)
                if session == nil, !startCapture() {
                    captureFailed("The built-in camera could not start.")
                }
            }
        }
    }

    private func send(_ data: DispatchData, to link: DispatchIO) {
        link.write(offset: 0, data: data, queue: queue) { [weak self, weak link] done, _, error in
            guard done, let self, let link, connection === link else { return }
            if sendingFrame && error == 0 { captureFailures = 0 }
            sendingFrame = false
            if error == 0 { receive(from: link) }
            else { retry("Could not send data to the Linux camera receiver.") }
        }
    }

    private func startCapture() -> Bool {
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized,
              let device, device.isConnected, !device.isSuspended,
              let input = try? AVCaptureDeviceInput(device: device),
              let packer = WebcamFramePacker() else { return false }
        let session = AVCaptureSession()
        let output = AVCaptureVideoDataOutput()
        guard session.canAddInput(input) else { return false }
        session.addInput(input)
        if session.canSetSessionPreset(.hd1280x720) { session.sessionPreset = .hd1280x720 }
        guard session.canAddOutput(output) else { return false }
        session.addOutput(output)
        let nv12 = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        if output.availableVideoPixelFormatTypes.contains(nv12) {
            output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: nv12]
        }
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: queue)
        self.session = session
        self.output = output
        self.packer = packer
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .milliseconds(250), repeating: .milliseconds(250))
        timer.setEventHandler { [weak self] in
            guard let self, self.session === session, !demand.active() else { return }
            if awaitingFrame || sendingFrame { captureFailed("The camera frame timed out.") }
            else { stopCapture() }
        }
        watchdog = timer
        timer.resume()
        // startRunning can block. Keep the watchdog and disconnects responsive.
        sessionQueue.async { [weak self] in
            guard let self, self.queue.sync(execute: { self.session === session }) else { return }
            guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else { return }
            session.startRunning()
            if !session.isRunning {
                self.queue.async { [weak self] in
                    guard let self, self.session === session else { return }
                    captureFailed("The built-in camera could not start.")
                }
            }
        }
        return true
    }

    private func stopCapture() {
        demand.accept(.stop)
        awaitingFrame = false
        watchdog?.cancel()
        watchdog = nil
        output?.setSampleBufferDelegate(nil, queue: nil)
        output = nil
        if let session { sessionQueue.async { session.stopRunning() } }
        session = nil
        packer = nil
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard output === self.output, awaitingFrame, !sendingFrame, demand.active(), let link = self.connection,
              AVCaptureDevice.authorizationStatus(for: .video) == .authorized,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sample),
              let frame = packer?.pack(pixelBuffer) else { return }
        awaitingFrame = false
        sendingFrame = true
        demand.frameReady()
        send(frame, to: link)
    }
}

/// Packs full-range BT.601 NV12 without the Core Video row padding.
final class WebcamFramePacker {
    let transfer: VTPixelTransferSession
    let frame: CVPixelBuffer

    init?() {
        var transfer: VTPixelTransferSession?
        var frame: CVPixelBuffer?
        guard VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &transfer) == noErr,
              let transfer,
              VTSessionSetProperty(transfer, key: kVTPixelTransferPropertyKey_ScalingMode,
                                   value: kVTScalingMode_Letterbox) == noErr,
              VTSessionSetProperty(transfer, key: kVTPixelTransferPropertyKey_DestinationYCbCrMatrix,
                                   value: kCVImageBufferYCbCrMatrix_ITU_R_601_4) == noErr,
              CVPixelBufferCreate(nil, Webcam.width, Webcam.height, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                                  [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &frame) == kCVReturnSuccess,
              let frame else { return nil }
        self.transfer = transfer
        self.frame = frame
    }

    func pack(_ source: CVPixelBuffer) -> DispatchData? {
        guard VTPixelTransferSessionTransferImage(transfer, from: source, to: frame) == noErr,
              CVPixelBufferLockBaseAddress(frame, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(frame, .readOnly) }
        let width = Webcam.width
        let height = Webcam.height
        let lumaSize = width * height
        guard let y = CVPixelBufferGetBaseAddressOfPlane(frame, 0),
              let cbcr = CVPixelBufferGetBaseAddressOfPlane(frame, 1) else { return nil }
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(frame, 0)
        let cbcrStride = CVPixelBufferGetBytesPerRowOfPlane(frame, 1)
        let size = lumaSize * 3 / 2
        let bytes = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: MemoryLayout<UInt64>.alignment)
        for row in 0..<height {
            bytes.advanced(by: row * width).copyMemory(from: y.advanced(by: row * yStride), byteCount: width)
        }
        for row in 0..<(height / 2) {
            bytes.advanced(by: lumaSize + row * width)
                .copyMemory(from: cbcr.advanced(by: row * cbcrStride), byteCount: width)
        }
        return DispatchData(bytesNoCopy: UnsafeRawBufferPointer(start: bytes, count: size),
                            deallocator: .custom(nil) { bytes.deallocate() })
    }
}
