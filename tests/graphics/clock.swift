// Feed compare.py the built-in panel's actual refresh timeline without
// opening a window. The receiver still measures frame arrival, not scanout.
import AppKit
import QuartzCore

final class Clock: NSObject {
    @objc func tick(_ link: CADisplayLink) {
        print(UInt64(link.timestamp * 1e9), UInt64(link.targetTimestamp * 1e9),
              clock_gettime_nsec_np(CLOCK_UPTIME_RAW))
        fflush(stdout)
    }
}

let app = NSApplication.shared
guard CommandLine.arguments.count == 2, let hz = Int(CommandLine.arguments[1]),
      let screen = NSScreen.screens.first(where: { screen in
          guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? UInt32
              else { return false }
          return CGDisplayIsBuiltin(id) != 0
      }), hz > 0, hz <= screen.maximumFramesPerSecond else {
    fputs("Need a built-in display supporting the requested rate.\n", stderr)
    exit(1)
}
let clock = Clock()
let link = screen.displayLink(target: clock, selector: #selector(Clock.tick))
let fps = Float(hz)
link.preferredFrameRateRange = CAFrameRateRange(minimum: fps, maximum: fps, preferred: fps)
link.add(to: .main, forMode: .common)
RunLoop.main.run()
