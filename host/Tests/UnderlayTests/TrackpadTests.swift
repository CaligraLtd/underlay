import XCTest
@testable import Underlay

final class TrackpadTests: XCTestCase {
    func testReconnectLiftsContactsAndButtonUntilRawInputReturns() {
        var events: [Proto.Event] = []
        let trackpad = TrackpadInput(size: (12000, 8000)) { events += $0 }
        let finger = Contact(id: 1, x: 0.5, y: 0.5, major: 10, minor: 8)
        trackpad.enable(true)
        trackpad.updateRaw([finger])
        trackpad.pressure(stage: 1)
        XCTAssertTrue(trackpad.active)
        events.removeAll()

        var replacement: (([Contact]) -> Void)?
        trackpad.connect(open: { receive in
            replacement = receive
            return nil
        }, schedule: { _, _ in })
        XCTAssertFalse(trackpad.active)
        XCTAssertFalse(trackpad.raw)
        XCTAssertTrue(events.contains { $0.code == Evdev.absMtTrackingID && $0.value == -1 })
        XCTAssertTrue(events.contains { $0.code == Evdev.btnLeft && $0.value == 0 })
        XCTAssertTrue(events.contains { $0.code == Evdev.btnTouch && $0.value == 0 })

        XCTAssertFalse(trackpad.representsMotion())
        trackpad.updateAppKit([finger])
        XCTAssertTrue(trackpad.active)
        XCTAssertFalse(trackpad.raw)
        trackpad.updateAppKit([])

        events.removeAll()
        replacement?([finger])
        XCTAssertTrue(trackpad.active)
        XCTAssertTrue(trackpad.raw)
        XCTAssertTrue(events.contains { $0.code == Evdev.absMtTrackingID && $0.value >= 0 })
    }

    func testWakeRetriesAreBoundedAndPreserveFallbackGestures() {
        let pad = TrackpadInput(size: (12000, 8000)) { _ in }
        pad.enable(true)
        var retry: (() -> Void)?
        var attempts = 0
        func reconnect() {
            pad.connect(open: { _ in attempts += 1; return nil },
                        schedule: { _, work in retry = work })
        }
        reconnect()
        let staleRetry = retry
        reconnect()
        staleRetry?()
        XCTAssertEqual(attempts, 2)

        pad.updateAppKit([Contact(id: 1, x: 0.5, y: 0.5, major: 10, minor: 8)])
        for _ in 0..<3 {
            let next = retry
            retry = nil
            next?()
            XCTAssertTrue(pad.active)
        }
        XCTAssertEqual(attempts, 5)
        XCTAssertNil(retry)
    }
}
