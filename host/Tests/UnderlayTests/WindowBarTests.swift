import AppKit
import Testing
@testable import Underlay

@Test @MainActor func windowBarPreservesGuestInputAndControls() throws {
    _ = NSApplication.shared
    guard let screen = NSScreen.main else { return }
    let input = InputTranslator(scanout: 0) { _, _ in }
    let capture = PointerCapture(trackpad: nil, mouse: MouseInput { _ in })
    let win = ScreenWindow(screen: screen, input: input, capture: capture, covering: false)
    defer { win.close() }
    var machine = Machine(id: "test", name: String(repeating: "Linux ", count: 10))
    machine.desktop = "plasma"
    var actions = [WindowBar.Action]()
    win.installBar(on: screen, machine: machine) { actions.append($0) }
    let toolbar = try #require(win.toolbar)
    #expect(win.title == machine.name)
    #expect(win.contentView === win.view)
    #expect(win.firstResponder === win.view)
    #expect(win.contentAspectRatio == screen.frame.size)
    for width: CGFloat in [460, 900] {
        win.setContentSize(NSSize(width: width, height: width * screen.frame.height / screen.frame.width))
        win.windowDidResize(Notification(name: NSWindow.didResizeNotification, object: win))
        win.contentView?.superview?.layoutSubtreeIfNeeded()
        #expect(abs(win.view.bounds.width - width) < 1)
        #expect(win.contentLayoutRect.size == win.view.bounds.size)
        #expect(win.firstResponder === win.view)
    }
    for item in toolbar.items where WindowBar.Action(rawValue: item.itemIdentifier.rawValue) != nil {
        let selector = try #require(item.action)
        #expect(NSApp.sendAction(selector, to: item.target, from: item))
    }
    #expect(actions == [.library, .sharing, .resources])
    let covering = ScreenWindow(screen: screen, input: input, capture: capture, covering: true)
    defer { covering.close() }
    covering.installBar(on: screen, machine: machine) { _ in }
    #expect(covering.toolbar == nil)
    #expect(covering.frame == screen.frame)
}
