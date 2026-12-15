import SwiftUI
import Testing
@testable import Underlay

@Test @MainActor func libraryExposesMachineNamesAndStates() throws {
    _ = NSApplication.shared
    let model = LibraryModel()
    let machines = ["Test A", "Test B"].map { Machine(id: UUID().uuidString, name: $0) }
    model.stage(machines, selected: machines[0].id, guest: machines[0].id, run: .running)

    // Ask SwiftUI to build its accessibility tree for this view alone.
    // The test window stays off screen and needs no macOS permissions.
    let view = NSHostingView(rootView: MachineRows(model: model).environment(\.accessibilityEnabled, true))
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 232, height: 600),
                          styleMask: [.borderless], backing: .buffered, defer: false)
    window.contentView = view
    view.layoutSubtreeIfNeeded()

    let children = try #require(view.accessibilityChildren()).map { $0 as AnyObject }
    let buttons = children.filter { $0.accessibilityRole?() == .button }
    #expect(buttons.compactMap { $0.accessibilityLabel?() } == machines.map(\.name))
    #expect(buttons.compactMap { ($0.accessibilityValue?() as Any?) as? String } == ["Running", "Off"])
    let second = try #require(buttons.last)
    let pressed = second.accessibilityPerformPress?()
    #expect(pressed == true)
    #expect(model.selected == machines[1].id)
}
