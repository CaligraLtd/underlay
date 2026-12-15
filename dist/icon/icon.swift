// Draws the app icon: Tux, with a white Apple logo standing in front of
// his foot; Linux, on a Mac. No plate behind it: the shape is the icon.
//
//   swift dist/icon/icon.swift TUX.svg OUT.iconset
//
// dist/bundle.sh runs it and iconutil makes the .icns. Tux is Larry
// Ewing's (lewing@isc.tamu.edu, drawn with The GIMP), who lets anyone use
// and change him; tux.svg is the vector version from Wikimedia Commons.
// The Apple logo is Apple's trademark, used here to say where the app
// runs.
import AppKit

let args = CommandLine.arguments
guard args.count == 3 else { fatalError("usage: icon.swift TUX.svg OUT.iconset") }
let S: CGFloat = 1024
let cs = CGColorSpace(name: CGColorSpace.sRGB)!
func rgb(_ h: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(red: CGFloat((h >> 16) & 255) / 255, green: CGFloat((h >> 8) & 255) / 255, blue: CGFloat(h & 255) / 255, alpha: a)
}
func bitmap(_ w: CGFloat, _ h: CGFloat) -> CGContext {
    CGContext(data: nil, width: Int(w), height: Int(h), bitsPerComponent: 8, bytesPerRow: 0, space: cs,
              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
}
/// An image drawn to fit a square of `size`, keeping its proportions.
func render(_ image: NSImage, _ size: CGFloat) -> CGImage {
    let c = bitmap(size, size)
    NSGraphicsContext.current = NSGraphicsContext(cgContext: c, flipped: false)
    let s = image.size, k = min(size / s.width, size / s.height)
    image.draw(in: CGRect(x: (size - s.width * k) / 2, y: (size - s.height * k) / 2, width: s.width * k, height: s.height * k))
    return c.makeImage()!
}
func grad(_ colors: [UInt32]) -> CGGradient { CGGradient(colorsSpace: cs, colors: colors.map { rgb($0) } as CFArray, locations: nil)! }

/// A flat shape made an object: a thick side below it, a face lit from
/// above, a bright rim along its upper edges, a soft shadow under it.
func solid(_ c: CGContext, _ m: CGImage, _ r: CGRect, face: [UInt32], side: [UInt32], depth: Int, rim: CGFloat, shadow: CGFloat) {
    c.saveGState()
    c.setShadow(offset: CGSize(width: 0, height: -CGFloat(depth) - 14), blur: 46, color: rgb(0x000000, shadow))
    c.beginTransparencyLayer(auxiliaryInfo: nil)
    for d in 0...depth { c.saveGState(); c.clip(to: r.offsetBy(dx: 0, dy: -CGFloat(d)), mask: m); c.setFillColor(rgb(side[1])); c.fill(r.offsetBy(dx: 0, dy: -CGFloat(d))); c.restoreGState() }
    c.endTransparencyLayer()
    c.restoreGState()
    for d in stride(from: depth, through: 1, by: -1) {
        let rr = r.offsetBy(dx: 0, dy: -CGFloat(d))
        c.saveGState(); c.clip(to: rr, mask: m)
        c.drawLinearGradient(grad(side), start: CGPoint(x: r.minX, y: r.maxY), end: CGPoint(x: r.maxX, y: r.minY), options: [])
        c.setFillColor(rgb(0x000000, 0.22 * CGFloat(d) / CGFloat(depth))); c.fill(rr)
        c.restoreGState()
    }
    c.saveGState(); c.clip(to: r, mask: m)
    c.drawLinearGradient(grad(face), start: CGPoint(x: r.midX, y: r.maxY), end: CGPoint(x: r.midX, y: r.minY), options: [])
    c.drawRadialGradient(CGGradient(colorsSpace: cs, colors: [rgb(0xFFFFFF, 0.38), rgb(0xFFFFFF, 0)] as CFArray, locations: nil)!,
                         startCenter: CGPoint(x: r.minX + r.width * 0.36, y: r.maxY - r.height * 0.18), startRadius: 0,
                         endCenter: CGPoint(x: r.minX + r.width * 0.36, y: r.maxY - r.height * 0.18), endRadius: r.width * 0.62, options: [])
    c.restoreGState()
    // rim light: the shape minus itself moved down and right
    let l = bitmap(S, S)
    l.clip(to: r, mask: m); l.setFillColor(rgb(0xFFFFFF)); l.fill(r); l.resetClip()
    l.setBlendMode(.destinationOut)
    let rr = r.offsetBy(dx: rim * 0.5, dy: -rim)
    l.clip(to: rr, mask: m); l.setFillColor(rgb(0x000000)); l.fill(rr)
    c.saveGState(); c.setAlpha(0.55); c.draw(l.makeImage()!, in: CGRect(x: 0, y: 0, width: S, height: S)); c.restoreGState()
}

let c = bitmap(S, S)
guard let tux = NSImage(contentsOfFile: args[1]) else { fatalError("cannot read \(args[1])") }
// Tux as he is drawn, a little left of the middle, with a shadow under him.
let body = CGRect(x: 22, y: 44, width: 940, height: 940)
c.saveGState()
c.setShadow(offset: CGSize(width: 0, height: -22), blur: 44, color: rgb(0x000000, 0.42))
c.draw(render(tux, body.width), in: body)
c.restoreGState()

let symbol = NSImage(systemSymbolName: "apple.logo", accessibilityDescription: nil)!
    .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 300, weight: .regular))!
let place = CGRect(x: 580, y: 50, width: 420, height: 420)
solid(c, render(symbol, place.width), place,
      face: [0xFFFFFF, 0xF1F4F8, 0xD5DBE4], side: [0xAEB7C4, 0x7C8696], depth: 18, rim: 6, shadow: 0.5)
let full = c.makeImage()!

try! FileManager.default.createDirectory(atPath: args[2], withIntermediateDirectories: true)
for (points, scale) in [(16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2), (256, 1), (256, 2), (512, 1), (512, 2)] {
    let px = CGFloat(points * scale)
    let s = bitmap(px, px)
    s.interpolationQuality = .high
    s.draw(full, in: CGRect(x: 0, y: 0, width: px, height: px))
    let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
    try! NSBitmapImageRep(cgImage: s.makeImage()!).representation(using: .png, properties: [:])!
        .write(to: URL(fileURLWithPath: args[2]).appendingPathComponent(name))
}
