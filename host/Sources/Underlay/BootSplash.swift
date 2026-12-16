// Centered boot splash drawn over the guest view until the first scanout frame
// arrives. Configured via `brand.json` (`bootSplash`); stays hidden when unset.
import AppKit
import QuartzCore

final class BootSplash {
    let layer = CALayer()
    private let logoLayer = CALayer()
    private let lock = NSLock()
    private let image: NSImage?
    private let targetWidth: CGFloat
    private var renderedScale: CGFloat = 0
    private var dismissed = false

    private static let still: [String: CAAction] = [
        "contents": NSNull(), "bounds": NSNull(), "position": NSNull(),
        "frame": NSNull(), "hidden": NSNull(),
    ]

    init(config: BrandConfig = .current) {
        layer.isOpaque = true
        layer.actions = BootSplash.still
        logoLayer.contentsGravity = .resizeAspect
        logoLayer.actions = BootSplash.still

        if let splash = config.bootSplash,
           let url = config.resolveResource(splash.logo),
           let loaded = NSImage(contentsOf: url),
           loaded.size.width > 0, loaded.size.height > 0 {
            let bgHex = splash.resolvedBackgroundHex
            layer.backgroundColor = NSColor(
                red: Double((bgHex >> 16) & 255) / 255.0,
                green: Double((bgHex >> 8) & 255) / 255.0,
                blue: Double(bgHex & 255) / 255.0,
                alpha: 1
            ).cgColor
            image = loaded
            targetWidth = splash.resolvedWidth
            layer.addSublayer(logoLayer)
            layer.isHidden = false
        } else {
            image = nil
            targetWidth = 0
            dismissed = true
            layer.isHidden = true
        }
    }

    var isVisible: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !dismissed
    }

    /// Updates the splash bounds and re-rasterises the logo if the display scale changed.
    func place(in bounds: CGRect, scale: CGFloat) {
        lock.lock()
        defer { lock.unlock() }
        guard !dismissed, let image else { return }
        let clampedScale = max(scale, 1)
        let w = targetWidth
        let h = targetWidth * (image.size.height / image.size.width)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.frame = bounds
        if renderedScale != clampedScale, let cg = BootSplash.rasterize(image, size: CGSize(width: w, height: h), scale: clampedScale) {
            logoLayer.contents = cg
            logoLayer.contentsScale = clampedScale
            renderedScale = clampedScale
        }
        logoLayer.frame = CGRect(
            x: floor((bounds.width - w) / 2),
            y: floor((bounds.height - h) / 2),
            width: w,
            height: h
        )
        CATransaction.commit()
    }

    /// Hides the splash atomically with the first guest frame.
    func dismiss() {
        lock.lock()
        defer { lock.unlock() }
        guard !dismissed else { return }
        dismissed = true
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.isHidden = true
        logoLayer.contents = nil
        CATransaction.commit()
    }

    private static func rasterize(_ image: NSImage, size: CGSize, scale: CGFloat) -> CGImage? {
        let pxW = max(1, Int(ceil(size.width * scale)))
        let pxH = max(1, Int(ceil(size.height * scale)))
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pxW,
            pixelsHigh: pxH,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else { return nil }
        rep.size = size
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        ctx.imageInterpolation = .high
        NSGraphicsContext.current = ctx
        image.draw(in: NSRect(origin: .zero, size: size), from: .zero, operation: .copy, fraction: 1)
        return rep.cgImage
    }
}
