import AppKit
import Testing
@testable import Underlay

@Test @MainActor func touchIDAndPassphraseKeepLinuxBehindThePrompt() {
    _ = NSApplication.shared
    guard let screen = NSScreen.main else { return }
    let app = App(options: Options())
    let input = InputTranslator(scanout: 0) { _, _ in }
    let guest = ScreenWindow(screen: screen, input: input, capture: app.capture, covering: true)
    defer { guest.close() }
    // Exercise real window ordering without covering the test runner.
    guest.alphaValue = 0
    guest.orderFront(nil)
    app.windows[0] = guest
    app.launched = true
    let level = guest.level
    #expect(level > .mainMenu)
    app.beginDialog() // Touch ID
    #expect(guest.isVisible && guest.level == .normal && !app.parked)
    app.beginDialog() // Passphrase fallback
    let alert = NSAlert()
    let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
    alert.accessoryView = field
    alert.addButton(withTitle: "Unlock")
    Ask.prepare(alert)
    #expect(alert.window.level > guest.level)
    #expect(alert.window.initialFirstResponder === field)
    #expect(alert.window.collectionBehavior.contains(.moveToActiveSpace))
    app.endDialog()
    #expect(guest.isVisible && guest.level == .normal && app.capture.suspended)
    app.stopping = true // Avoid capturing the test runner's pointer.
    app.endDialog()
    #expect(guest.isVisible && guest.level == level && !app.capture.suspended)
}
