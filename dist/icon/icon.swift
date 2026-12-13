// Draws the app icon: two sheets on a dark plate, a pale one lying over a
// lit one. What is on the screen, and what runs under it.
//
//   swift dist/icon/icon.swift OUT.iconset
//
// dist/bundle.sh runs it and iconutil makes the .icns. The same mark is
// drawn by the app itself where it shows one (Brand.swift).
import AppKit

let args = CommandLine.arguments
guard args.count == 2 else { fatalError("usage: icon.swift OUT.iconset") }
let S: CGFloat = 1024
let cs = CGColorSpace(name: CGColorSpace.sRGB)!
func rgb(_ h: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(red: CGFloat((h >> 16) & 255) / 255, green: CGFloat((h >> 8) & 255) / 255, blue: CGFloat(h & 255) / 255, alpha: a)
}
func bitmap(_ w: CGFloat, _ h: CGFloat) -> CGContext {
    CGContext(data: nil, width: Int(w), height: Int(h), bitsPerComponent: 8, bytesPerRow: 0, space: cs,
              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
}
func grad(_ colors: [CGColor]) -> CGGradient { CGGradient(colorsSpace: cs, colors: colors as CFArray, locations: nil)! }

/// A square sheet seen from above and to the side: a rounded square
/// turned a quarter and laid back.
func sheet(side: CGFloat, at centre: CGPoint) -> CGPath {
    var t = CGAffineTransform(translationX: centre.x, y: centre.y).scaledBy(x: 1, y: 0.5).rotated(by: .pi / 4)
    return CGPath(roundedRect: CGRect(x: -side / 2, y: -side / 2, width: side, height: side),
                  cornerWidth: side * 0.17, cornerHeight: side * 0.17, transform: &t)
}

/// A sheet with some thickness: its edge below it, its face lit from the
/// upper left.
func solid(_ c: CGContext, side: CGFloat, at centre: CGPoint, face: [UInt32], edge: [UInt32], depth: Int,
           glow: CGColor, blur: CGFloat, drop: CGFloat) {
    let top = sheet(side: side, at: centre)
    let box = top.boundingBox
    c.saveGState()
    c.setShadow(offset: CGSize(width: 0, height: -drop), blur: blur, color: glow)
    c.beginTransparencyLayer(auxiliaryInfo: nil)
    for d in 0...depth {
        c.addPath(sheet(side: side, at: CGPoint(x: centre.x, y: centre.y - CGFloat(d))))
        c.setFillColor(rgb(edge[1]))
        c.fillPath()
    }
    c.endTransparencyLayer()
    c.restoreGState()
    for d in stride(from: depth, through: 1, by: -1) {
        c.saveGState()
        c.addPath(sheet(side: side, at: CGPoint(x: centre.x, y: centre.y - CGFloat(d))))
        c.clip()
        c.drawLinearGradient(grad(edge.map { rgb($0) }), start: CGPoint(x: box.minX, y: 0), end: CGPoint(x: box.maxX, y: 0), options: [])
        c.restoreGState()
    }
    c.saveGState()
    c.addPath(top)
    c.clip()
    c.drawLinearGradient(grad(face.map { rgb($0) }), start: CGPoint(x: box.minX + box.width * 0.2, y: box.maxY),
                         end: CGPoint(x: box.maxX - box.width * 0.2, y: box.minY), options: [])
    c.restoreGState()
    // a thin bright line where the face turns to the edge
    c.saveGState()
    c.addPath(top)
    c.clip()
    c.addPath(top)
    c.setStrokeColor(rgb(0xFFFFFF, 0.35))
    c.setLineWidth(5)
    c.strokePath()
    c.restoreGState()
}

let c = bitmap(S, S)

// The plate, in the place and shape macOS gives an icon.
let plate = CGPath(roundedRect: CGRect(x: 100, y: 100, width: 824, height: 824), cornerWidth: 186, cornerHeight: 186, transform: nil)
c.saveGState()
c.setShadow(offset: CGSize(width: 0, height: -10), blur: 22, color: rgb(0x000000, 0.35))
c.addPath(plate)
c.setFillColor(rgb(0x0D1014))
c.fillPath()
c.restoreGState()
c.saveGState()
c.addPath(plate)
c.clip()
c.drawLinearGradient(grad([rgb(0x242D3D), rgb(0x12161D), rgb(0x0B0D11)]), start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])
// the lit sheet's light on the plate
c.drawRadialGradient(grad([rgb(0x35B4F0, 0.30), rgb(0x35B4F0, 0)]), startCenter: CGPoint(x: 512, y: 420), startRadius: 0,
                     endCenter: CGPoint(x: 512, y: 420), endRadius: 430, options: [])
c.addPath(plate)
c.setStrokeColor(rgb(0xFFFFFF, 0.10))
c.setLineWidth(4)
c.strokePath()
c.restoreGState()

solid(c, side: 372, at: CGPoint(x: 512, y: 436), face: [0x6FD2FF, 0x35B4F0, 0x1793D1], edge: [0x1280BC, 0x0A5A8A], depth: 20,
      glow: rgb(0x35B4F0, 0.85), blur: 70, drop: 0)
solid(c, side: 372, at: CGPoint(x: 512, y: 592), face: [0xFFFFFF, 0xEEF1F6, 0xC9D1DE], edge: [0xB4BDCB, 0x8791A1], depth: 20,
      glow: rgb(0x000000, 0.5), blur: 30, drop: 14)
let full = c.makeImage()!

try! FileManager.default.createDirectory(atPath: args[1], withIntermediateDirectories: true)
for (points, scale) in [(16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2), (256, 1), (256, 2), (512, 1), (512, 2)] {
    let px = CGFloat(points * scale)
    let s = bitmap(px, px)
    s.interpolationQuality = .high
    s.draw(full, in: CGRect(x: 0, y: 0, width: px, height: px))
    let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
    try! NSBitmapImageRep(cgImage: s.makeImage()!).representation(using: .png, properties: [:])!
        .write(to: URL(fileURLWithPath: args[1]).appendingPathComponent(name))
}
