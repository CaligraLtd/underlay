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
        trackpad.connect { receive in
            replacement = receive
            return nil
        }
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
}
