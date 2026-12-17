import AppKit
import Testing
@testable import Underlay

private let left = ["0", "0", "150", "1440", "900"]
private let right = ["1", "1440", "0", "960", "1200"]

@Test func pointerLayoutMapsUnequalOffsetOutputs() throws {
    let layout = try #require(PointerLayout(right + left))
    // 2400 × 1200 desktop: the center of the left display is (720, 600).
    #expect(layout.fraction(scanout: 0, x: 0.5, y: 0.5) == CGPoint(x: 0.3, y: 0.5))
    #expect(layout.fraction(scanout: 1, x: 0.5, y: 0.25) == CGPoint(x: 0.8, y: 0.25))
    let edge = try #require(layout.fraction(scanout: 0, x: 1, y: 0.5))
    #expect(edge.x < 0.6)
    #expect(layout.fraction(scanout: 2, x: 0.5, y: 0.5) == nil)
}

@Test func pointerLayoutRejectsIncompleteOrInvalidSnapshots() {
    #expect(PointerLayout([]) == nil)
    #expect(PointerLayout(left) == nil)
    #expect(PointerLayout(left + left) == nil)
    #expect(PointerLayout(left + right.dropLast()) == nil)
    #expect(PointerLayout(left + ["1", "1440", "0", "0", "1200"]) == nil)
    #expect(PointerLayout(left + ["1", "-960", "0", "960", "1200"]) == nil)
}

@Test @MainActor func pointerHandoffOnlyUsesDesktopCoordinatesWhenSupplied() throws {
    let layout = try #require(PointerLayout(left + right))
    var events: [Proto.Event] = []
    let input = InputTranslator(scanout: 1) { device, batch in
        #expect(device == Proto.pointer(1))
        events += batch
    }
    let rect = CGRect(x: 20, y: 40, width: 100, height: 200)
    let point = CGPoint(x: 70, y: 190) // (0.5, 0.25) with y flipped.
    input.move(to: point, in: rect, layout: layout)
    #expect(events.filter { $0.type == Evdev.abs }.map(\.value) == [26214, 8192])
    events = []
    input.move(to: point, in: rect)
    #expect(events.filter { $0.type == Evdev.abs }.map(\.value) == [16384, 8192])
}

@Test @MainActor func repeatedHandoffForcesAnAxisChangeWithoutAnotherReport() {
    var events: [Proto.Event] = []
    let input = InputTranslator(scanout: 0) { _, batch in events = batch }
    let rect = CGRect(x: 0, y: 0, width: 100, height: 80)
    for x in [0, 100] {
        let p = CGPoint(x: x, y: 40)
        input.move(to: p, in: rect, reassert: true)
        let target = x == 0 ? 0 : Int32(Proto.absMax)
        #expect(events.map(\.type) == [Evdev.abs, Evdev.abs, Evdev.abs, Evdev.report.type])
        #expect(events.prefix(3).map(\.code) == [0, 0, 1])
        #expect(events.prefix(3).map(\.value) == [x == 0 ? 1 : target - 1, target, 16384])
    }
}
