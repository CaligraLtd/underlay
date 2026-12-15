import AppKit
import IOSurface
import Testing
@testable import Underlay

@Test @MainActor func reattachedCursorKeepsItsHotspotAndMoveTime() throws {
    let image = try #require(CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8,
                                       bytesPerRow: 64, space: CGColorSpaceCreateDeviceRGB(),
                                       bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage())
    let when = Date(timeIntervalSince1970: 123)
    let saved = ScanoutCursor(shape: (image, CGPoint(x: 4, y: 6)), position: (36, 14, when))
    let container = CALayer()
    container.bounds = CGRect(x: 0, y: 0, width: 200, height: 100)
    let overlay = CursorOverlay()
    container.addSublayer(overlay.layer)
    overlay.set(scanoutSize: CGSize(width: 400, height: 200))
    saved.restore(on: overlay)
    #expect(overlay.hotSpot() == CGPoint(x: 20, y: 90))
    #expect(overlay.moved == when)
}

@Test @MainActor func detachedTilesDropPreviousRingEvenAtSameSize() throws {
    let tiles = Tiles()
    tiles.configure(width: 16, height: 16)
    let layer = try #require(tiles.layer.sublayers?.first)
    for replace in [true, false] {
        let surface = try #require(IOSurface(properties: [.width: 16, .height: 16, .bytesPerElement: 4]))
        tiles.show([surface], index: 0, damage: .zero)
        #expect(layer.contents != nil)
        if replace {
            tiles.configure(width: 16, height: 16)
        } else {
            tiles.clear()
        }
        #expect(layer.contents == nil)
        #expect(tiles.composite() == nil)
    }
}
