import GameController
import Testing
@testable import Underlay

@Test func gamepadNormalizesAxesAndRejectsBadValues() {
    let report = GamepadReport(buttons: 2047, leftX: -2, leftY: 1, rightX: .nan, rightY: -0.5,
                               leftTrigger: 0.5, rightTrigger: 2, hatX: 1, hatY: 1)
    #expect(report.fields(slot: 3) == ["3", "2047", "-32767", "-32767", "0", "16384", "128", "255", "1", "-1"])
}

@Test @MainActor func gamepadMapsExtendedProfile() throws {
    // A writable snapshot stays local to this process.
    let controller = GCController.withExtendedGamepad()
    let pad = try #require(controller.extendedGamepad)
    pad.buttonA.setValue(1)
    pad.buttonX.setValue(1)
    pad.rightShoulder.setValue(1)
    pad.buttonMenu.setValue(1)
    pad.dpad.setValueForXAxis(-1, yAxis: 1)
    pad.leftThumbstick.setValueForXAxis(1, yAxis: -1)
    pad.rightTrigger.setValue(1)
    #expect(GamepadReport(pad).fields(slot: 0) == ["0", "165", "32767", "32767", "0", "0", "0", "255", "-1", "-1"])
}

@Test func gamepadFocusLossReleasesHeldInputsAndRejectsQueuedEvents() {
    var frames = [[String]]()
    let slots = GamepadSlots<String> { frames.append($0) }
    let held = GamepadReport(buttons: 1, leftX: 1, leftTrigger: 1)
    #expect(!slots.connect("one", held))
    slots.focus(true)
    slots.connect("one", held)
    slots.update("one", held)
    slots.focus(false)
    slots.update("one", held)
    slots.focus(false)
    #expect(frames == [held.fields(slot: 0), GamepadReport().fields(slot: 0)])
    slots.focus(true)
    slots.connect("one", held)
    slots.disconnect("one")
    slots.update("one", held)
    #expect(frames.count == 4)
    #expect(frames.suffix(2) == [held.fields(slot: 0), ["0"]])
}

@Test func gamepadKeepsPlayerNumbersAcrossHotplug() {
    var frames = [[String]]()
    let slots = GamepadSlots<Int> { frames.append($0) }
    slots.focus(true)
    for i in 0..<4 { slots.connect(i, GamepadReport()) }
    #expect(!slots.connect(4, GamepadReport()))
    slots.focus(false)
    slots.disconnect(1)
    slots.disconnect(1)
    slots.focus(true)
    #expect(slots.connect(4, GamepadReport()))
    slots.update(1, GamepadReport(buttons: 5))
    slots.update(2, GamepadReport(buttons: 2))
    #expect(frames.count == 7)
    #expect(frames.suffix(3) == [["1"], GamepadReport().fields(slot: 1), GamepadReport(buttons: 2).fields(slot: 2)])
}
