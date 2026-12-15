import AppKit

enum WindowPlacement {
    /// Keep a restored title bar and all four resize edges reachable
    /// after a resolution change or the removal of a display.
    static func fit(_ frame: NSRect, in visible: NSRect) -> NSRect {
        guard visible.width > 0, visible.height > 0 else { return frame }
        let width = min(frame.width, visible.width)
        let height = min(frame.height, visible.height)
        let x = min(max(frame.minX, visible.minX), visible.maxX - width)
        let y = min(max(frame.minY, visible.minY), visible.maxY - height)
        return NSRect(x: x, y: y, width: width, height: height)
    }

    /// The saved frame includes the toolbar. Preserve the guest aspect
    /// ratio, allowing for different panel shapes and toolbar heights.
    static func guest(_ frame: NSRect, in visible: NSRect, aspect: NSSize, chrome: CGFloat) -> NSRect? {
        guard aspect.width > 0, aspect.height > 0, visible.height > chrome, visible.width > 0,
              frame.width.isFinite, frame.height.isFinite, frame.origin.x.isFinite, frame.origin.y.isFinite,
              frame.width >= 320, frame.height > chrome else { return nil }
        let scale = min(min(visible.width, frame.width) / aspect.width, (visible.height - chrome) / aspect.height)
        let height = floor(aspect.height * scale) + chrome
        let restored = NSRect(x: frame.minX, y: frame.maxY - height, width: floor(aspect.width * scale), height: height)
        return fit(restored, in: visible)
    }
}
