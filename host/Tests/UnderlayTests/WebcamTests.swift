// Adapted from Robert Borg, seg6/underlay PR #5 (76d2ad8), GPL-3.0-only.
import CoreVideo
import Darwin
import XCTest
@testable import Underlay

final class WebcamTests: XCTestCase {
    @MainActor
    func testLateConsentDoesNotCarryToAnotherBoot() async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["5"]
        try process.run()
        defer { process.terminate(); process.waitUntilExit() }
        var pending: ((Bool) -> Void)?
        let sharing = CameraSharing(ask: { pending = $0 })
        let endpoint = WebcamEndpoint(path: "", process: process)
        sharing.attach(machine: "A", endpoint: endpoint)
        sharing.enable(for: "B")
        XCTAssertNil(pending)
        sharing.enable(for: "A")
        XCTAssertTrue(sharing.enabled)
        let callback = try XCTUnwrap(pending)
        sharing.detach()
        sharing.attach(machine: "B", endpoint: endpoint)
        callback(false)
        await Task.yield()
        XCTAssertFalse(sharing.enabled)
        XCTAssertFalse(sharing.denied)
    }

    private final class Route: WebcamRouting {
        var problem: ((String?) -> Void)?
        var active = false
        func useEndpoint(_ endpoint: WebcamEndpoint?, onProblem: ((String?) -> Void)?) {
            active = endpoint != nil
            problem = onProblem
        }
    }

    @MainActor
    func testRevocationEndsSharingAndInvalidatesPreviousCallbacks() async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["5"]
        try process.run()
        defer { if process.isRunning { process.terminate(); process.waitUntilExit() } }
        let route = Route()
        var allowed = true
        let sharing = CameraSharing(webcam: route, authorized: { allowed }, ask: { $0(true) })
        sharing.attach(machine: "A", endpoint: WebcamEndpoint(path: "", process: process))
        sharing.enable(for: "A")
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        XCTAssertTrue(route.active)
        let stale = try XCTUnwrap(route.problem)
        allowed = false
        XCTAssertFalse(sharing.refreshAccess())
        XCTAssertFalse(sharing.enabled)
        XCTAssertTrue(sharing.denied)
        XCTAssertFalse(route.active)
        allowed = true
        XCTAssertFalse(sharing.refreshAccess())
        XCTAssertFalse(route.active)
        sharing.enable(for: "A")
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        stale("Stale error")
        XCTAssertNil(sharing.problem)
        XCTAssertTrue(route.active)
        route.problem?("Camera unplugged")
        XCTAssertEqual(sharing.problem, "Camera unplugged")
        process.terminate()
        process.waitUntilExit()
        XCTAssertFalse(sharing.refreshAccess())
        XCTAssertNil(sharing.machine)
        XCTAssertFalse(route.active)
    }

    func testCaptureDemandEndsOnStopOrMissingFrameRequests() {
        var demand = WebcamDemand()
        let now = ContinuousClock.now

        XCTAssertFalse(demand.active(at: now))
        demand.accept(.frame, at: now)
        XCTAssertTrue(demand.active(at: now))
        demand.frameReady(at: now)
        XCTAssertFalse(demand.active(at: now + .seconds(3)))

        demand.accept(.stop, at: now)
        XCTAssertFalse(demand.active(at: now))

        demand.accept(.frame, at: now)
        XCTAssertTrue(demand.active(at: now + .seconds(4)))
        XCTAssertFalse(demand.active(at: now + .seconds(10)))
    }

    func testOnlyTheFirstFrameGetsTheStartupTimeout() {
        var demand = WebcamDemand()
        let now = ContinuousClock.now
        demand.accept(.frame, at: now)
        demand.frameReady(at: now + .seconds(4))
        demand.accept(.frame, at: now + .seconds(5))
        XCTAssertTrue(demand.active(at: now + .seconds(6)))
        XCTAssertFalse(demand.active(at: now + .seconds(7)))
    }

    func testReconnectRequiresTheExpectedProcessAtTheSocketPath() throws {
        let directory = URL(fileURLWithPath: "/tmp/underlay-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("camera.sock").path

        let helper = try listen(at: path)
        defer { helper.terminate(); helper.waitUntilExit() }
        let endpoint = WebcamEndpoint(path: path, process: helper)
        checkConnection(to: endpoint)

        try FileManager.default.removeItem(atPath: path)
        let replacement = try listen(at: path)
        defer { replacement.terminate(); replacement.waitUntilExit() }
        let newEndpoint = WebcamEndpoint(path: path, process: replacement)
        checkConnection(to: newEndpoint)

        let unexpectedSocket = endpoint.openSocket()
        if let unexpectedSocket { close(unexpectedSocket) }
        XCTAssertNil(unexpectedSocket)
        checkConnection(to: newEndpoint)
    }

    private func listen(at path: String) throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
        process.arguments = ["-lkU", path]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        return process
    }

    private func checkConnection(to endpoint: WebcamEndpoint, file: StaticString = #filePath, line: UInt = #line) {
        let deadline = ContinuousClock.now + .seconds(2)
        repeat {
            if let fd = endpoint.openSocket() {
                close(fd)
                return
            }
            Thread.sleep(forTimeInterval: 0.01)
        } while ContinuousClock.now < deadline && endpoint.process.isRunning
        XCTFail("Could not connect to the expected webcam process", file: file, line: line)
    }
}

extension WebcamTests {
    func testSyntheticFrameHasNoStridePadding() throws {
        var buffer: CVPixelBuffer?
        let attrs = [kCVPixelBufferBytesPerRowAlignmentKey as String: 2048] as CFDictionary
        XCTAssertEqual(CVPixelBufferCreate(nil, Webcam.width, Webcam.height,
                                         kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                                         attrs, &buffer), kCVReturnSuccess)
        let source = try XCTUnwrap(buffer)
        XCTAssertEqual(CVPixelBufferLockBaseAddress(source, []), kCVReturnSuccess)
        for plane in 0...1 {
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(source, plane))
            let stride = CVPixelBufferGetBytesPerRowOfPlane(source, plane)
            for row in 0..<CVPixelBufferGetHeightOfPlane(source, plane) {
                memset(base.advanced(by: row * stride), plane == 0 ? 80 : 128, Webcam.width)
            }
        }
        CVPixelBufferUnlockBaseAddress(source, [])
        let bytes = try XCTUnwrap(WebcamFramePacker()?.pack(source))
        let luma = Webcam.width * Webcam.height
        XCTAssertEqual(bytes.count, luma * 3 / 2)
        XCTAssertEqual(bytes[luma - 1], 80)
        XCTAssertEqual(bytes[luma], 128)
        XCTAssertEqual(bytes[bytes.count - 1], 128)
    }
}
