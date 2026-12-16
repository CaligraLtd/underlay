// Tells underlayd, at each vsync of a screen, the newest frame that reached
// its layer before that vsync. underlayd releases the guest's flush for it,
// so the guest draws its next frame just after the Mac's vsync. The display
// link runs only while frames come.
import AppKit
import QuartzCore

final class Pacer: NSObject {
    private struct Applied { var generation: UInt32; var index: UInt32; var seq: UInt64; var at: UInt64; var times: Stutter.Times }

    let scanout: UInt32
    /// What the guest showed when, for the stutter figures.
    let meter: Stutter.Meter
    private let send: (Data) -> Void
    private let lock = NSLock()
    /// The two newest frames, newest last.
    private var applied: [Applied] = []
    private var dropped: UInt32 = 0
    var surfaceDrops: UInt32 { lock.withLock { dropped } }
    private var reported: UInt64 = 0
    /// The newest frames' ways here, shown or not, for a hitch's account.
    private var history: [(seq: UInt64, times: Stutter.Times)] = []
    private var running = false
    private var visible = true
    private var visibilityObserver: NSObjectProtocol?
    private var idleTicks = 0
    private var link: CADisplayLink?

    init(scanout: UInt32, view: ScreenView, send: @escaping (Data) -> Void) {
        self.scanout = scanout
        self.meter = Stutter.Meter(scanout: scanout)
        self.send = send
        super.init()
        attach(to: view)
    }

    /// Main thread. A display link of the view's, in place of any before:
    /// one whose window was taken off screen does not tick again when the
    /// window comes back.
    func attach(to view: ScreenView) {
        link?.invalidate()
        let link = view.displayLink(target: self, selector: #selector(tick))
        link.preferredFrameRateRange = view.preferredRate
        lock.lock()
        link.isPaused = !running
        lock.unlock()
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    /// Each scanout can be covered independently. The display link can
    /// stop ticking by itself, but the display channel still gets frames.
    func trackVisibility(of window: ScreenWindow) {
        visibilityObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
        ) { [weak self, weak window] _ in
            guard let window else { return }
            self?.setVisible(window.occlusionState.contains(.visible), on: window.view)
        }
        setVisible(window.occlusionState.contains(.visible), on: window.view)
    }

    func setVisible(_ visible: Bool, on view: ScreenView) {
        lock.lock()
        self.visible = visible
        if !visible {
            running = false
            applied.removeAll()
            history.removeAll()
        }
        lock.unlock()
        if !visible { link?.isPaused = true }
        view.tiles.setVisible(visible)
    }

    /// Main thread. The display link holds its target; this lets go.
    func stop() {
        if let visibilityObserver { NotificationCenter.default.removeObserver(visibilityObserver) }
        visibilityObserver = nil
        link?.invalidate()
        link = nil
    }

    /// The display channel received a new ring. A reboot reuses both
    /// the generation and sequence numbers, so even a ring with the same
    /// generation must discard all pending and reported frames.
    func newSurfaces() {
        lock.lock()
        dropped = 0
        reported = 0
        applied.removeAll()
        history.removeAll()
        lock.unlock()
    }

    /// Any thread: a frame was given to the layer at `times.applied`
    /// (CLOCK_UPTIME_RAW ns).
    func applied(generation: UInt32, index: UInt32, seq: UInt64, times: Stutter.Times, dropped: UInt32 = 0) {
        lock.lock()
        guard visible else { lock.unlock(); return }
        self.dropped = dropped
        applied.append(Applied(generation: generation, index: index, seq: seq, at: times.applied, times: times))
        if applied.count > 2 { applied.removeFirst() }
        history.append((seq, times))
        if history.count > 8 { history.removeFirst() }
        let start = !running
        running = true
        lock.unlock()
        if start {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.lock.withLock({ self.running }) else { return }
                idleTicks = 0
                link?.isPaused = false
            }
        }
    }

    @objc private func tick(_ link: CADisplayLink) {
        let vsync = UInt64(link.timestamp * 1e9)
        let period = UInt32(clamping: Int64((link.targetTimestamp - link.timestamp) * 1e9))
        reportFrame(vsync: vsync, period: period)
    }

    func reportFrame(vsync: UInt64, period: UInt32) {
        lock.lock()
        // A frame committed after this vsync shows at the next one.
        let shown = applied.last { $0.at <= vsync }
        var report: Applied?
        if let shown, shown.seq > reported {
            reported = shown.seq
            report = shown
        }
        if report == nil && applied.last.map({ $0.seq <= reported }) ?? true {
            idleTicks += 1
            if idleTicks > 4 {
                running = false
                link?.isPaused = true
            }
        } else {
            idleTicks = 0
        }
        let history = self.history
        lock.unlock()
        if let r = report {
            meter.frame(vsync: vsync, period: UInt64(period), seq: r.seq, history: history)
            send(Proto.shown(scanout: scanout, generation: r.generation, index: r.index, periodNs: period, seq: r.seq, hostTime: vsync))
        }
    }
}
