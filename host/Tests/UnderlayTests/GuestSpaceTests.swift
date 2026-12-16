import AppKit
import Testing
@testable import Underlay

@MainActor private final class SimulatedWindow: GuestSpaceWindow {
    var isOnActiveSpace: Bool
    var isVisible = true
    var occlusionState: NSWindow.OcclusionState = [.visible]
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

@Test @MainActor func inputWaitsForVisibleWindowOnCurrentSpace() {
    let guest = SimulatedWindow(here: false) {}
    #expect(!guest.presentedOnCurrentDesktop)
    guest.occlusionState = []
    GuestSpace.restore([guest], focus: guest)
    #expect(guest.isOnActiveSpace)
    #expect(!guest.presentedOnCurrentDesktop)
    guest.occlusionState = [.visible]
    #expect(guest.presentedOnCurrentDesktop)
    guest.isVisible = false
    #expect(!guest.presentedOnCurrentDesktop)
}

@Test @MainActor func backgroundSwitchRunsDesktopCommandOnce() async throws {
    var keys = [UInt16]()
    let tap = KeyTap(target: { nil }, chord: { keys.append($0.keyCode); return true })
    func press(_ code: UInt16, repeating: Bool = false) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero,
            modifierFlags: [.control, .option, .command], timestamp: 0, windowNumber: 0,
            context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: repeating, keyCode: code))
    }
    #expect(!tap.backgroundShortcut(try press(0x0C)))
    #expect(tap.backgroundShortcut(try press(0x04)))
    #expect(tap.backgroundShortcut(try press(0x04, repeating: true)))
    await withCheckedContinuation { continuation in
        DispatchQueue.main.async { continuation.resume() }
    }
    #expect(keys == [0x04])
}

@Test @MainActor func emergencyExitHasItsOwnShortcut() {
    #expect(GuestShortcut.navigation.contains(.releaseInput))
    #expect(GuestShortcut.releaseInput.rawValue == "E")
    #expect(GuestShortcut.releaseInput != .switchSystem)
}
