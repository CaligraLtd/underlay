// Build alongside host/Sources/Underlay/Tiles.swift. This times layer
// assignments and transactions without a window or a physical display.
import Foundation
import IOSurface
import QuartzCore

@main
struct LayerWork {
    static func main() {
        for (width, height) in [(1920, 1080), (3024, 1964), (3840, 2160)] {
            let surfaces = (0..<4).map { _ in
                IOSurface(properties: [.width: width, .height: height, .bytesPerElement: 4])!
            }
            let tiles = Tiles()
            tiles.configure(width: width, height: height)
            let full = CGRect(x: 0, y: 0, width: width, height: height)
            let caret = CGRect(x: 40, y: 30, width: 4, height: 24)
            let scroll = CGRect(x: 10, y: 10, width: width / 2, height: height)
            for (name, damage) in [("full", full), ("caret", caret), ("scroll", scroll)] {
                tiles.show(surfaces, index: 0, damage: full)
                var ns = [UInt64]()
                for i in 0..<2100 {
                    autoreleasepool {
                        // Never select the pinned anchor in the caret case.
                        let index = 1 + i % 3
                        let start = DispatchTime.now().uptimeNanoseconds
                        tiles.show(surfaces, index: index, damage: damage)
                        let elapsed = DispatchTime.now().uptimeNanoseconds - start
                        if i >= 100 { ns.append(elapsed) }
                    }
                }
                ns.sort()
                print("\(width) \(name) ns p50/p95/p99 \(ns[999]) \(ns[1899]) \(ns[1979])")
            }
        }
    }
}
