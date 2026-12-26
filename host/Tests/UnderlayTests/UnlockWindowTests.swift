import AppKit
import Testing
@testable import Underlay

@MainActor private final class UnlockScreen: NSWindow {
    var withdrawn = false
    override func orderOut(_ sender: Any?) { withdrawn = true }
}

@Test @MainActor func diskUnlockWithdrawsEveryCoveringDisplayAndFocusesSecureInput() {
    _ = NSApplication.shared
    let screens = [NSWindow.StyleMask.borderless, .borderless, .titled].map {
        UnlockScreen(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
                     styleMask: $0, backing: .buffered, defer: true)
    }
    let alert = NSAlert()
    let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
    alert.accessoryView = field
    alert.addButton(withTitle: "Unlock")
    Ask.prepareUnlock(alert, field: field, screens: screens)
    #expect(screens.map(\.withdrawn) == [true, true, false])
    #expect(alert.window.initialFirstResponder === field)
    #expect(alert.window.collectionBehavior.contains(.moveToActiveSpace))
}
