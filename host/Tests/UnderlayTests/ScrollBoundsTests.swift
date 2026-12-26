import SwiftUI
import Testing
@testable import Underlay

@Test @MainActor func libraryScrollViewsStopAtBothEdges() {
    _ = NSApplication.shared
    let host = NSHostingView(rootView: AppScrollView([.horizontal, .vertical]) {
        SettingsPage { Text("Overflow").frame(width: 720, height: 900) }
            .frame(width: 500, height: 400)
    })
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 300),
                          styleMask: [.borderless], backing: .buffered, defer: false)
    window.contentView = host
    func scrollViews(_ view: NSView) -> [NSScrollView] {
        [view as? NSScrollView].compactMap { $0 } + view.subviews.flatMap(scrollViews)
    }
    for width in [360, 600] {
        window.setContentSize(NSSize(width: width, height: 300))
        host.layoutSubtreeIfNeeded()
        let views = scrollViews(host)
        #expect(views.count == 2)
        for view in views {
            #expect(view.horizontalScrollElasticity == .none)
            #expect(view.verticalScrollElasticity == .none)
        }
    }
}
