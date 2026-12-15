import AppKit
import Testing
@testable import Underlay

@MainActor private final class SimulatedWindow: GuestSpaceWindow {
    var isOnActiveSpace: Bool
    var actions = [String]()
    let selected: () -> Void

    init(here: Bool, selected: @escaping () -> Void) {
        isOnActiveSpace = here
        self.selected = selected
    }

    func orderOut(_ sender: Any?) { actions.append("out") }
    func orderFront(_ sender: Any?) { actions.append("front") }
    func makeKeyAndOrderFront(_ sender: Any?) {
        actions.append("key")
        isOnActiveSpace = true
        selected()
    }
}

@Test @MainActor func guestSpaceReturnMovesAllStaleWindowsAndRestoresFocusLast() {
    var selection = [Int]()
    let primary = SimulatedWindow(here: false) { selection.append(0) }
    let external = SimulatedWindow(here: false) { selection.append(1) }
    let current = SimulatedWindow(here: true) { selection.append(2) }
    let windows = [primary, external, current]
    GuestSpace.restore(windows, focus: primary)
    #expect(primary.actions == ["out", "key"])
    #expect(external.actions == ["out", "key"])
    #expect(current.actions == ["front"])
    #expect(selection == [1, 0])

    GuestSpace.restore(windows, focus: external)
    #expect(primary.actions == ["out", "key", "front"])
    #expect(external.actions == ["out", "key", "key"])
    #expect(selection == [1, 0, 1])
}

@Test @MainActor func guestSpaceReturnFromAnotherDesktopReordersEvenOneWindow() {
    let guest = SimulatedWindow(here: false) {}
    GuestSpace.restore([guest], focus: guest)
    #expect(guest.actions == ["out", "key"])
}
