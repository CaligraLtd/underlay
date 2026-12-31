import AppKit
import Testing
@testable import Underlay

private func contact(_ id: Int, _ x: Double) -> Contact {
    Contact(id: id, x: x, y: 0.5, major: 10, minor: 6)
}

@Test @MainActor func inputDelayedSecondaryTapDoesNotClickTwice() throws {
    var time = 0.0
    var touches = [Proto.Event](), clicks = [Proto.Event]()
    let pad = TrackpadInput(size: (14000, 8000), now: { time }) { touches += $0 }
    let capture = PointerCapture(trackpad: pad, mouse: MouseInput { clicks += $0 })
    func rightClick(_ subtype: NSEvent.EventSubtype) throws {
        for down in [true, false] {
            let cg = try #require(CGEvent(mouseEventSource: nil, mouseType: down ? .rightMouseDown : .rightMouseUp,
                                          mouseCursorPosition: .zero, mouseButton: .right))
            cg.setIntegerValueField(.mouseEventSubtype, value: Int64(subtype.rawValue))
            capture.button(try #require(NSEvent(cgEvent: cg)), down: down)
        }
    }

    pad.enable(true)
    pad.updateRaw([contact(1, 0.4), contact(2, 0.55)])
    time = 0.05
    pad.updateRaw([contact(2, 0.55)])
    time = 0.06
    pad.updateRaw([])
    #expect(touches.filter { $0.code == Evdev.absMtTrackingID }.map(\.value) == [0, 1, -1, -1])

    // A separate mouse can click before AppKit delivers the tap.
    time = 0.37
    try rightClick(.mouseEvent)
    #expect(clicks.filter { $0.code == Evdev.btnRight }.map(\.value) == [1, 0])
    clicks = []

    // Only the delayed copy of the tap belongs to the trackpad. A later
    // Magic Mouse click can also carry the touch subtype.
    time = 0.38
    try rightClick(.touch)
    #expect(clicks.isEmpty)
    time = 0.47
    try rightClick(.touch)
    #expect(clicks.filter { $0.code == Evdev.btnRight }.map(\.value) == [1, 0])

    // A single finger and a long two-finger hold aren't secondary taps.
    clicks = []
    pad.updateAppKit([contact(3, 0.4)])
    pad.updateAppKit([])
    time = 0.8
    try rightClick(.touch)
    #expect(clicks.filter { $0.code == Evdev.btnRight }.map(\.value) == [1, 0])
    clicks = []
    pad.updateAppKit([contact(4, 0.4), contact(5, 0.55)])
    time = 1.8
    pad.updateAppKit([])
    time = 2.12
    try rightClick(.touch)
    #expect(clicks.filter { $0.code == Evdev.btnRight }.map(\.value) == [1, 0])

    // An unmatched tap expires even without another touch.
    clicks = []
    pad.updateAppKit([contact(6, 0.4), contact(7, 0.55)])
    pad.updateAppKit([])
    time = 3 + NSEvent.doubleClickInterval
    try rightClick(.touch)
    #expect(clicks.filter { $0.code == Evdev.btnRight }.map(\.value) == [1, 0])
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

@Test @MainActor func inputRelativeMotionSurvivesSilentTouchFeeds() {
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
    capture.moved(dx: 5, dy: -2)
    #expect(!pad.active && !pad.raw)
    #expect(events.filter { $0.type == Evdev.rel }.map(\.value) == [5, -2])
    events = []
    pad.updateRaw([contact(1, .nan)])
    pad.updateRaw([])
    capture.moved(dx: 6, dy: 0)
    #expect(events.filter { $0.type == Evdev.rel }.map(\.value) == [6])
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
