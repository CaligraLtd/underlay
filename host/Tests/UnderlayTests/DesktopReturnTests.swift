import AppKit
import Testing
@testable import Underlay

@Test @MainActor func nestedPassphraseKeepsInputSuspendedUntilBothPromptsClose() {
    let app = App(options: Options())
    app.beginDialog()
    app.beginDialog()
    app.endDialog()
    #expect(app.capture.suspended && app.askingSystem == 1)
    app.endDialog()
    #expect(!app.capture.suspended && app.askingSystem == 0)
}

@Test func failedDesktopReturnFallsBackOnceThenReleases() {
    var restore = DesktopReturn()
    let id = restore.begin()
    #expect(restore.check(id, step: 0, eligible: true, visible: false, windowed: false) == .retry)
    #expect(restore.check(id, step: 1, eligible: true, visible: false, windowed: false) == .window)
    #expect(restore.check(id, step: 2, eligible: true, visible: false, windowed: true) == .release)
    #expect(restore.check(id, step: 3, eligible: true, visible: false, windowed: true) == .finish)
    let window = restore.begin()
    #expect(restore.check(window, step: 1, eligible: true, visible: false, windowed: true) == .release)
}

@Test func newOrCancelledReturnInvalidatesQueuedRecovery() {
    var restore = DesktopReturn()
    let a = restore.begin()
    let b = restore.begin()
    #expect(restore.check(a, step: 1, eligible: true, visible: false, windowed: false) == .finish)
    #expect(restore.check(b, step: 0, eligible: true, visible: false, windowed: false) == .retry)
    restore.cancel()
    #expect(restore.check(b, step: 1, eligible: true, visible: false, windowed: false) == .finish)
    for (eligible, visible) in [(true, true), (false, false)] {
        let c = restore.begin()
        #expect(restore.check(c, step: 0, eligible: eligible, visible: visible, windowed: false) == .finish)
        #expect(restore.check(c, step: 1, eligible: true, visible: false, windowed: false) == .finish)
    }
}

@Test func desktopHistoryBoundsInputAndVisibilityEvents() {
    var history = DesktopHistory()
    for i in 0..<50 {
        history.record(.space, windowed: false, paused: true, visible: 0, total: 2,
                       active: true, captured: false, now: Double(i))
    }
    #expect(history.lines.count == 48)
    #expect(history.lines.first == "+2000ms  space  0/2 visible  full paused active free")
    #expect(history.lines.last?.hasPrefix("+49000ms") == true)
}

import UserNotifications

@Test func onlyOpeningCurrentBootNotificationReturnsToLinux() {
    let open = UNNotificationDefaultActionIdentifier
    #expect(Notices.opensLinux(action: open, session: "a", current: "a"))
    #expect(!Notices.opensLinux(action: open, session: "a", current: "b"))
    #expect(!Notices.opensLinux(action: open, session: nil, current: nil))
    #expect(!Notices.opensLinux(action: UNNotificationDismissActionIdentifier, session: "a", current: "a"))
}

@Test @MainActor func powerShortcutReturnsToLibraryWithoutQuitting() throws {
    _ = NSApplication.shared
    var options = Options()
    options.bundled = true
    let app = App(options: options)
    let quit = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero,
        modifierFlags: [.control, .option, .command], timestamp: 0, windowNumber: 0,
        context: nil, characters: "q", charactersIgnoringModifiers: "q", isARepeat: false, keyCode: 0x0C))
    #expect(app.chord(quit))
    #expect(!app.stopping && !app.quitting)
    app.launched = true
    #expect(app.chord(quit))
    #expect(app.stopping && !app.quitting && app.parked)
    #expect(!app.guestVisible && app.openAgain)
    #expect(app.openArguments.isEmpty)
}
