import Darwin
import Foundation
import XCTest
@testable import Underlay

final class ShutdownTests: XCTestCase {
    private func connect(_ control: Control) -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        var timeout = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: control.path.utf8) }
        let status = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        XCTAssertEqual(status, 0)
        receive(Proto.hello(), from: fd)
        return fd
    }

    private func receive(_ expected: Data, from fd: Int32) {
        var bytes = [UInt8](repeating: 0, count: expected.count)
        XCTAssertEqual(recv(fd, &bytes, expected.count, MSG_WAITALL), expected.count)
        XCTAssertEqual(Data(bytes), expected)
    }

    func testStopBeforeAndAfterControlConnects() throws {
        for early in [true, false] {
            let control = try Control()
            let closed = expectation(description: "control closed")
            if early { control.requestStop() }
            control.serve(onClose: { closed.fulfill() })
            let fd = connect(control)
            defer { close(fd) }
            control.requestStop()
            control.requestStop()
            control.send(Proto.wake())
            receive(Proto.stop(), from: fd)
            var byte: UInt8 = 0
            XCTAssertEqual(recv(fd, &byte, 1, MSG_DONTWAIT), -1)
            XCTAssertEqual(errno, EAGAIN)
            shutdown(fd, SHUT_WR)
            wait(for: [closed], timeout: 2)
        }
    }

    func testStopWhileWriterIsBlocked() throws {
        let control = try Control()
        let closed = expectation(description: "control closed")
        let sent = expectation(description: "writer released")
        control.serve(onFrame: { _, _ in
            control.send(Data(repeating: 42, count: 8 << 20))
            sent.fulfill()
        }, onClose: { closed.fulfill() })
        let fd = connect(control)
        Proto.wake().withUnsafeBytes { _ = write(fd, $0.baseAddress, $0.count) }
        receive(Data([42]), from: fd)
        // Release a stuck send even if requestStop regresses.
        let watchdog = DispatchWorkItem { shutdown(fd, SHUT_RDWR) }
        DispatchQueue.global().asyncAfter(deadline: .now() + 2, execute: watchdog)
        let start = ContinuousClock.now
        control.requestStop()
        watchdog.cancel()
        XCTAssertLessThan(start.duration(to: .now), .seconds(1))
        wait(for: [sent], timeout: 1)
        // Other tests may have spawned a subprocess inheriting this fd.
        // End the connection explicitly before dropping our reference.
        shutdown(fd, SHUT_RDWR)
        close(fd)
        wait(for: [closed], timeout: 2)
    }
}
