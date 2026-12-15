// A bar at the top of the guest's screen: pushed against the middle of
// the top edge, the pointer brings it down, and with it the Mac's own
// cursor, which can click it. It names the Linux and has the way to the
// library, to a shared folder and back to the Mac. The pointer leaving it
// puts it away and gives the pointer back to Linux. ("edgeBar" in the
// defaults turns it off; the chords work whether it shows or not.)
import AppKit
import SwiftUI

private final class FirstClickHost<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

final class EdgeBar {
    private let panel: NSPanel
    private var watch: Timer?
    /// The pill itself, in screen coordinates: where the Mac's cursor is
    /// put when the bar comes.
    let pill: NSRect

    init(over window: NSWindow, machine: Machine, library: @escaping () -> Void, sharing: @escaping () -> Void, folder: (() -> Void)?,
         mac: @escaping () -> Void, gone: @escaping () -> Void) {
        let host = FirstClickHost(rootView: EdgeBarView(machine: machine, library: library, sharing: sharing, folder: folder, mac: mac))
        let size = host.fittingSize
        let f = (window.screen ?? NSScreen.main)?.frame ?? window.frame
        // Under the notch, where the screen has one.
        let top = f.maxY - (window.screen?.safeAreaInsets.top ?? 0) - 10
        panel = NSPanel(contentRect: NSRect(x: f.midX - size.width / 2, y: top - size.height, width: size.width, height: size.height),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = NSWindow.Level(rawValue: window.level.rawValue + 1)
        panel.collectionBehavior = [.fullScreenAuxiliary, .ignoresCycle, .stationary, .moveToActiveSpace]
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.contentView = host
        panel.alphaValue = 0
        panel.orderFront(nil)
        pill = panel.frame.insetBy(dx: 30, dy: 0).offsetBy(dx: 0, dy: 15).insetBy(dx: 0, dy: 15)
        NSAnimationContext.runAnimationGroup { $0.duration = 0.12; panel.animator().alphaValue = 1 }
        // It stays while the pointer is anywhere near the top of the
        // screen, and for a while after it has left: time to read it and
        // to come back to it. Well away for a second, the pointer is
        // Linux's again.
        let zone = NSRect(x: f.minX, y: panel.frame.minY - 140, width: f.width, height: f.maxY - panel.frame.minY + 140)
        let shown = Date()
        var left: Date?
        watch = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
            if zone.contains(NSEvent.mouseLocation) { left = nil; return }
            let since = left ?? Date()
            left = since
            guard Date().timeIntervalSince(shown) > 2.5, Date().timeIntervalSince(since) > 1 else { return }
            gone()
        }
    }

    func close() {
        watch?.invalidate()
        watch = nil
        panel.orderOut(nil)
    }
}

private struct EdgeBarView: View {
    let machine: Machine
    let library: () -> Void
    let sharing: () -> Void
    let folder: (() -> Void)?
    let mac: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            DistroMark(distro: machine.distro, size: 22)
            Text(machine.name).lineLimit(1).truncationMode(.tail).frame(maxWidth: 140).font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.text).padding(.leading, 6).padding(.trailing, 10)
            Rectangle().fill(Theme.edge).frame(width: 1, height: 20).padding(.trailing, 4)
            Button(action: library) { Label("Underlay", systemImage: "macwindow") }.ubutton(.quiet)
            Button(action: sharing) { Label("Sharing", systemImage: "externaldrive.connected.to.line.below") }
                .ubutton(.quiet).help("Camera, microphone, shared folders and USB")
            if let folder, let share = machine.shares.first {
                Button(action: folder) { Label((share.path as NSString).lastPathComponent, systemImage: "folder").lineLimit(1).frame(maxWidth: 130) }.ubutton(.quiet)
            }
            Button(action: mac) {
                HStack(spacing: 7) {
                    Image(systemName: "arrow.left.to.line")
                    Text("Back to Mac")
                    Text("⌃⌥⌘H").font(.system(size: 11, weight: .medium, design: .monospaced)).opacity(0.7)
                }
            }
            .ubutton(.primary)
        }
        .padding(.leading, 14).padding(.trailing, 6).frame(height: 44)
        .background(Capsule().fill(Theme.side.opacity(0.96)))
        .overlay(Capsule().strokeBorder(Theme.edge, lineWidth: 1))
        .shadow(color: .black.opacity(0.5), radius: 16, y: 8)
        .padding(.horizontal, 30).padding(.bottom, 30)
        .preferredColorScheme(.dark)
    }
}

extension App {
    /// The pointer, the guest's, pushed up against the middle of the top
    /// edge of a screen: enough of that brings the bar. True when it did.
    func pushedAtTop(dx: CGFloat, dy: CGFloat) -> Bool {
        guard edgeBar == nil, UserDefaults.standard.object(forKey: "edgeBar") as? Bool ?? true,
              let w = cursorWindow(), let hot = w.view.overlay.hotSpot() else { return false }
        let picture = w.view.tiles.rect(in: w.view.bounds)
        // The view's y grows upwards; an event's dy grows downwards. The
        // corners are the desktop's own (a hot corner, a menu).
        let middle = hot.x > picture.minX + picture.width * 0.3 && hot.x < picture.maxX - picture.width * 0.3
        guard middle, hot.y >= picture.maxY - 2, dy < 0, abs(dy) > abs(dx) else {
            if dy > 0 || hot.y < picture.maxY - 2 { edgePush = 0 }
            return false
        }
        edgePush -= dy
        guard edgePush > 90 else { return false }
        edgePush = 0
        // A display of macOS's above this one takes the pointer itself.
        let at = w.convertPoint(toScreen: w.view.convert(hot, to: nil))
        if mixed, Screens.display(at: NSPoint(x: at.x, y: at.y + 3))?.owner == .mac { return false }
        showEdgeBar(over: w)
        return true
    }

    func showEdgeBar(over w: NSWindow) {
        guard edgeBar == nil, !away, vm?.isRunning == true else { return }
        let machine = Machines.current
        let share = machine.shares.first
        NSLog("Underlay: the bar at the top shows")
        let bar = EdgeBar(over: w, machine: machine,
                          library: { [weak self] in self?.showLibrary() },
                          sharing: { [weak self] in self?.showLibrary(tab: .sharing) },
                          folder: share.map { s in { [weak self] in
                              self?.hideEdgeBar()
                              NSWorkspace.shared.open(URL(fileURLWithPath: s.path))
                          } },
                          mac: { [weak self] in
                              self?.hideEdgeBar()
                              NSApp.hide(nil)
                          },
                          gone: { [weak self] in
                              self?.hideEdgeBar()
                              if NSApp.isActive, self?.away == false { self?.takePointer() }
                          })
        edgeBar = bar
        // The Mac's cursor comes out on the bar, under where the pointer
        // was pushed.
        let at = cursorWindow().flatMap { w in w.view.overlay.hotSpot().map { w.convertPoint(toScreen: w.view.convert($0, to: nil)).x } }
        let x = min(max(at ?? bar.pill.midX, bar.pill.minX + 24), bar.pill.maxX - 24)
        releasePointer(at: globalPoint(NSPoint(x: x, y: bar.pill.midY)))
    }

    func hideEdgeBar() {
        if edgeBar != nil { NSLog("Underlay: the bar at the top goes") }
        edgeBar?.close()
        edgeBar = nil
        edgePush = 0
    }
}
