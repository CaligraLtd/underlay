// A full frame needs one layer. Keep it as the background for small changes,
// drawing only the affected 256-pixel tiles from the newest IOSurface.
import CoreGraphics
import CoreImage
import Foundation
import IOSurface
import QuartzCore

final class Tiles {
    /// Tile side, in scanout pixels.
    static let side = 256

    /// The view's layer's first sublayer, scanout pixels from the top left,
    /// scaled to fit the view.
    let layer = CALayer()
    private let lock = NSLock()
    private var size = CGSize.zero
    private var columns = 0
    private let base = CALayer()
    private var rows = 0
    private var overlays: [Int: CALayer] = [:]
    private var anchor: Int?
    private var latest: IOSurface?
    private var visible = true
    private var deferredIndex: Int?
    /// Fired once inside the first frame's transaction, after the base layer receives pixels.
    var onFirstFrame: (() -> Void)?
    var onSizeChange: (() -> Void)?
    private var hasFrame = false

    // Each IOSurface holds a complete frame. Replay the newest one even
    // when the guest has since stopped drawing, e.g. at the lock screen.
    func setVisible(_ visible: Bool) {
        locked {
            self.visible = visible
            if visible, let index = deferredIndex, let latest {
                promote(latest, index: index)
                deferredIndex = nil
            }
        }
    }

    private func promote(_ surface: IOSurface, index: Int) {
        removeOverlays()
        base.contents = surface
        anchor = index
        if !hasFrame {
            hasFrame = true
            let cb = onFirstFrame
            onFirstFrame = nil
            cb?()
        }
    }

    init() {
        layer.isGeometryFlipped = true
        layer.isOpaque = true
        layer.actions = Tiles.still
        base.actions = Tiles.still
        base.isOpaque = true
        layer.addSublayer(base)
    }

    /// No implicit animation of any change.
    private static let still: [String: CAAction] = [
        "contents": NSNull(), "contentsRect": NSNull(), "bounds": NSNull(), "position": NSNull(),
        "transform": NSNull(), "sublayers": NSNull(), "frame": NSNull(), "hidden": NSNull(),
    ]

    /// Replacing the ring invalidates even a frame with the same dimensions.
    func configure(width: Int, height: Int) {
        locked {
            resetFrames()
            let new = CGSize(width: width, height: height)
            guard new != size else { return }
            size = new
            columns = (width + Tiles.side - 1) / Tiles.side
            rows = (height + Tiles.side - 1) / Tiles.side
            layer.bounds = CGRect(origin: .zero, size: new)
            base.frame = layer.bounds
            fit()
            if let onSizeChange { DispatchQueue.main.async(execute: onSizeChange) }
        }
    }

    /// Keep at most two ring surfaces on screen. Every overlay follows the
    /// newest complete frame, even when the change was elsewhere. Promote
    /// that frame to the base once more than a quarter of the grid is dirty.
    @discardableResult
    func show(_ surfaces: [IOSurface], index: Int, damage: CGRect) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard columns > 0, rows > 0, surfaces.indices.contains(index) else { return false }
        let new = surfaces[index]
        guard visible else {
            // No Core Animation transaction for a hidden frame. The VMM
            // releases unreported flips on its existing fallback deadline.
            latest = new
            deferredIndex = index
            return false
        }
        transaction {
            // The VMM still paces a flip whose pixels did not change.
            // Keep the existing layers, including any partial overlays.
            if anchor != nil && damage.isEmpty { return }
            latest = new
            guard anchor != nil, anchor != index else { return promote(new, index: index) }
            let rect = damage.intersection(CGRect(origin: .zero, size: size))
            if !rect.isEmpty {
                let left = Int(rect.minX) / Tiles.side, right = (Int(ceil(rect.maxX)) - 1) / Tiles.side
                let top = Int(rect.minY) / Tiles.side, bottom = (Int(ceil(rect.maxY)) - 1) / Tiles.side
                let limit = columns * rows / 4
                guard (right - left + 1) * (bottom - top + 1) <= limit else { return promote(new, index: index) }
                for row in top...bottom {
                    for col in left...right {
                        let key = row * columns + col
                        guard overlays[key] == nil else { continue }
                        guard overlays.count < limit else { return promote(new, index: index) }
                        let tile = CALayer()
                        tile.actions = Tiles.still
                        tile.isOpaque = true
                        tile.edgeAntialiasingMask = []
                        let x = col * Tiles.side, y = row * Tiles.side
                        let w = min(Tiles.side, Int(size.width) - x), h = min(Tiles.side, Int(size.height) - y)
                        tile.frame = CGRect(x: x, y: y, width: w, height: h)
                        tile.contentsRect = CGRect(x: CGFloat(x) / size.width, y: CGFloat(y) / size.height,
                                                   width: CGFloat(w) / size.width, height: CGFloat(h) / size.height)
                        layer.addSublayer(tile)
                        overlays[key] = tile
                    }
                }
            }
            for tile in overlays.values { tile.contents = new }
        }
        return true
    }

    func clear() { locked { resetFrames() } }

    private func removeOverlays() {
        guard !overlays.isEmpty else { return }
        for tile in overlays.values {
            tile.contents = nil
            tile.removeFromSuperlayer()
        }
        overlays.removeAll(keepingCapacity: true)
    }

    private func resetFrames() {
        removeOverlays()
        base.contents = nil
        latest = nil
        deferredIndex = nil
        anchor = nil
    }

    /// Composite the same base and changed tiles as the display for diagnostics.
    func composite() -> CGImage? {
        var parts: [(CGRect, IOSurface)] = []
        var size = CGSize.zero
        locked {
            guard let latest else { return }
            size = self.size
            if deferredIndex != nil {
                parts = [(CGRect(origin: .zero, size: size), latest)]
                return
            }
            guard let background = base.contents as? IOSurface else { return }
            parts = [(base.frame, background)] + overlays.values.map { ($0.frame, latest) }
        }
        let width = Int(size.width), height = Int(size.height)
        guard width > 0, height > 0,
              let out = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                                      | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        out.setBlendMode(.copy)
        let ci = CIContext()
        var whole: [ObjectIdentifier: CGImage] = [:]
        for (frame, surface) in parts {
            let key = ObjectIdentifier(surface)
            if whole[key] == nil {
                let image = CIImage(ioSurface: surface)
                whole[key] = ci.createCGImage(image, from: image.extent)
            }
            guard let part = whole[key]?.cropping(to: frame) else { return nil }
            out.draw(part, in: CGRect(x: frame.minX, y: CGFloat(height) - frame.maxY, width: frame.width, height: frame.height))
        }
        return out.makeImage()
    }

    /// Use the displayed frame's scale for the Mac cursor too. The guest
    /// may use fewer pixels than the backing store or be letterboxed.
    func pointsPerPixel(in bounds: CGRect) -> CGFloat? {
        geometry(in: bounds)?.pointsPerPixel
    }

    /// Where the scanout is drawn in `bounds`, or `bounds` before the first
    /// surfaces arrive.
    func rect(in bounds: CGRect) -> CGRect {
        geometry(in: bounds)?.rect ?? bounds
    }

    func geometry(in bounds: CGRect) -> (rect: CGRect, pointsPerPixel: CGFloat)? {
        let s = lock.withLock { size }
        guard s.width > 0, s.height > 0, bounds.width > 0, bounds.height > 0 else { return nil }
        let k = min(bounds.width / s.width, bounds.height / s.height)
        let w = s.width * k, h = s.height * k
        return (CGRect(x: bounds.midX - w / 2, y: bounds.midY - h / 2, width: w, height: h), k)
    }

    /// The view's size changed.
    func relayout() { locked { fit() } }

    /// Fits the scanout in the view, keeping its aspect.
    private func fit() {
        guard let bounds = layer.superlayer?.bounds, size.width > 0, size.height > 0 else { return }
        let k = min(bounds.width / size.width, bounds.height / size.height)
        layer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        layer.setAffineTransform(CGAffineTransform(scaleX: k, y: k))
    }

    private func locked(_ f: () -> Void) {
        lock.withLock { transaction(f) }
    }

    private func transaction(_ f: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        f()
        CATransaction.commit()
    }
}
