import AppKit
import Testing
@testable import Underlay

private func contact(_ id: Int, _ x: Double) -> Contact {
    Contact(id: id, x: x, y: 0.5, major: 10, minor: 6)
}

@Test @MainActor func inputStalledRawFrameReleasesDragAndFallsBackToAppKit() {
    var time = 0.0
    var events = [Proto.Event]()
    let pad = TrackpadInput(size: (14000, 8000), now: { time }) { events += $0 }
    pad.enable(true)
    pad.resetAfterWake()
    pad.updateRaw([contact(1, 0.25)])
    pad.pressure(stage: 1)
    events = []
    time = 0.03
    pad.updateAppKit([contact(8, 0.35)])
    #expect(events.isEmpty)
    time = 0.4
    pad.updateAppKit([contact(8, 0.5)])
    #expect(!pad.raw && pad.active)
    #expect(events.contains { $0.code == Evdev.btnLeft && $0.value == 0 })
    #expect(events.filter { $0.code == Evdev.absMtTrackingID }.map(\.value) == [-1, 1])
    #expect(events.contains { $0.code == Evdev.absMtPositionX && $0.value == 7000 })

    // A resumed raw stream cannot duplicate the ongoing fallback gesture.
    events = []
    pad.updateRaw([contact(2, 0.6)])
    #expect(events.isEmpty)
    pad.updateAppKit([])
    pad.updateRaw([contact(3, 0.7)])
    #expect(pad.raw && pad.active)
}

@Test @MainActor func inputRelativeMotionSurvivesSilentTouchFeeds() throws {
    var time = 0.0
    var events = [Proto.Event]()
    let pad = TrackpadInput(size: (14000, 8000), now: { time }) { _ in }
    let capture = PointerCapture(trackpad: pad, mouse: MouseInput { events += $0 })
    pad.enable(true)
    pad.updateRaw([contact(1, 0.4), contact(2, 0.6)])
    capture.moved(dx: 4, dy: 0)
    #expect(events.isEmpty)
    // No lift arrived. A single mouse delta must be enough to recover.
    time = 0.5
    let move = try #require(CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: .zero, mouseButton: .left))
    move.setIntegerValueField(.mouseEventSubtype, value: Int64(NSEvent.EventSubtype.touch.rawValue))
    move.setIntegerValueField(.mouseEventDeltaX, value: 5)
    move.setIntegerValueField(.mouseEventDeltaY, value: -2)
    capture.moved(try #require(NSEvent(cgEvent: move)))
    #expect(!pad.active && !pad.raw)
    #expect(events.filter { $0.type == Evdev.rel }.map(\.value) == [5, -2])
    events = []
    pad.updateRaw([contact(1, .nan)])
    pad.updateRaw([])
    capture.moved(dx: 6, dy: 0)
    #expect(events.filter { $0.type == Evdev.rel }.map(\.value) == [6])
}

@Test @MainActor func inputScalesRelativeMotionForGuestScale() {
    var events = [Proto.Event]()
    let capture = PointerCapture(trackpad: nil, mouse: MouseInput { events += $0 })
    // BenQ at 225%: 2276x1280 guest logical pixels in a 2560x1440 view.
    capture.motionScale = { CGSize(width: 2276.0 / 2560.0, height: 1280.0 / 1440.0) }
    capture.moved(dx: 90, dy: 45)
    #expect(events.filter { $0.type == Evdev.rel }.map(\.value) == [80, 40])
    events = []
    capture.motionScale = { CGSize(width: 0.5, height: 0.5) }
    capture.moved(dx: 1, dy: 0)
    capture.moved(dx: 1, dy: 0)
    #expect(events.filter { $0.type == Evdev.rel }.map(\.value) == [1])
}

@Test @MainActor func rawContactsSuppressDuplicateMacScrollButKeepWheelClicks() throws {
    let pad = TrackpadInput(size: (14000, 8000)) { _ in }
    var events = [Proto.Event]()
    let capture = PointerCapture(trackpad: pad, mouse: MouseInput { events += $0 })
    pad.enable(true)
    pad.updateRaw([contact(1, 0.4), contact(2, 0.6)])
    for unit in [CGScrollEventUnit.pixel, .line] {
        let wheel = try #require(CGEvent(scrollWheelEvent2Source: nil, units: unit, wheelCount: 1,
                                         wheel1: 1, wheel2: 0, wheel3: 0))
        capture.scroll(try #require(NSEvent(cgEvent: wheel)))
        if unit == .pixel { #expect(events.isEmpty) }
    }
    #expect(events.filter { $0.code == Evdev.relWheelHiRes }.map { abs($0.value) } == [120])
}

@Test @MainActor func inputFocusLossDropsContactsAndLatePressure() {
    var events = [Proto.Event]()
    let pad = TrackpadInput(size: (14000, 8000)) { events += $0 }
    pad.enable(true)
    pad.updateRaw([contact(1, 0.5)])
    pad.pressure(stage: 1)
    pad.enable(false)
    #expect(!pad.active && !pad.raw)
    #expect(events.filter { $0.code == Evdev.btnLeft }.map(\.value) == [1, 0])
    events = []
    pad.pressure(stage: 1)
    pad.updateRaw([contact(2, 0.7)])
    pad.updateAppKit([contact(2, 0.7)])
    #expect(events.isEmpty)
    pad.enable(true)
    #expect(!pad.representsMotion())
    pad.updateAppKit([contact(9, 0.5)])
    #expect(events.contains { $0.type == Evdev.abs && $0.code == Evdev.absX })
}

@Test @MainActor func inputFocusLossReleasesKeyboardAndAbsolutePointerOnce() throws {
    var keyboard = [Proto.Event](), pointer = [Proto.Event]()
    let input = InputTranslator(scanout: 2) { device, events in
        if device == Proto.keyboard { keyboard += events }
        if device == Proto.pointer(2) { pointer += events }
    }
    let down = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: [],
                                              timestamp: 0, windowNumber: 0, context: nil,
                                              eventNumber: 1, clickCount: 1, pressure: 1))
    input.key(42, down: true)
    input.button(down, down: true)
    input.releaseAll()
    input.releaseAll()
    input.button(down, down: false)
    #expect(keyboard.filter { $0.code == 42 }.map(\.value) == [1, 0])
    #expect(pointer.filter { $0.code == Evdev.btnLeft }.map(\.value) == [1, 0])
}

@Test func inputTapTracksGrantsRevocationAndInvalidation() {
    #expect(KeyTap.action(trusted: false, installed: false, enabled: false) == .keep)
    #expect(KeyTap.action(trusted: true, installed: false, enabled: false) == .install)
    #expect(KeyTap.action(trusted: true, installed: true, enabled: true) == .keep)
    #expect(KeyTap.action(trusted: true, installed: true, enabled: false) == .install)
    #expect(KeyTap.action(trusted: false, installed: true, enabled: true) == .remove)
}

@Test func preciseScrollAccumulatesWithoutChangingPhysicalWheelClicks() {
    var steps = WheelSteps()
    let events = (0..<3).flatMap { _ in steps.events(x: 12, y: -12, precise: true) }
    #expect(events.map(\.value) == Array(repeating: -40, count: 6))
    #expect(steps.events(x: 0, y: 1, precise: false).map(\.value) == [120])
    #expect(steps.events(x: 0, y: 0.1, precise: true).isEmpty)
    #expect(steps.events(x: 0, y: 0.2, precise: true).map(\.value) == [1])
}
