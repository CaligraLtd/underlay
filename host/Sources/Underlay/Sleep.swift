// Only macOS can initiate host sleep. A pause requested by either Linux
// or Underlay belongs to the guest until the user explicitly resumes it.
import AppKit
import IOKit
import IOKit.pwr_mgt

final class SleepWatch {
    var onWillSleep: () -> Bool = { false }
    var onPause: () -> Void = {}
    var onWake: () -> Void = {}

    // Keep ownership separate from the IOKit deadline. The acknowledgement
    // can arrive after IOKit was released or after the user chose Resume.
    private(set) var paused = false
    private var macSleeping = false
    private var awaitingSuspend = false

    func pause() -> Bool {
        guard !paused, !macSleeping else { return false }
        paused = true
        awaitingSuspend = true
        onPause()
        return true
    }

    func resume() {
        guard paused else { return }
        paused = false
        if !macSleeping { onWake() }
    }

    func macWillSleep() -> Bool {
        macSleeping = true
        guard !paused else { return false }
        awaitingSuspend = true
        return true
    }

    func macWoke() {
        allow()
        macSleeping = false
        if !paused { onWake() }
    }

    func reset() {
        allow()
        paused = false
        awaitingSuspend = false
        macSleeping = false
    }

    private var root: io_connect_t = 0
    private var notifier: io_object_t = 0
    private var port: IONotificationPortRef?
    /// The sleep the Mac waits with for the guest, as IOKit names it.
    private var pending: Int?
    static let patience = 8.0

    // IOMessage.h's, which Swift does not import.
    private static let canSleep: UInt32 = 0xE000_0270
    private static let willSleep: UInt32 = 0xE000_0280

    func start() {
        let me = Unmanaged.passUnretained(self).toOpaque()
        root = IORegisterForSystemPower(me, &port, { refcon, _, type, argument in
            guard let refcon else { return }
            let watch = Unmanaged<SleepWatch>.fromOpaque(refcon).takeUnretainedValue()
            watch.message(type, Int(bitPattern: argument))
        }, &notifier)
        guard root != 0, let port else {
            NSLog("Underlay: no power notifications; the guest is not told of sleep")
            return
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), IONotificationPortGetRunLoopSource(port).takeUnretainedValue(), .commonModes)
    }

    private func message(_ type: UInt32, _ id: Int) {
        switch type {
        case Self.canSleep:
            IOAllowPowerChange(root, id)
        case Self.willSleep:
            // Suspended already, at the app's word: nothing to wait for.
            if !macWillSleep() { IOAllowPowerChange(root, id); return }
            pending = id
            NSLog("Underlay: the Mac is going to sleep; suspending the guest")
            guard onWillSleep() else {
                awaitingSuspend = false
                allow()
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.patience) { [weak self] in
                guard let self, self.pending == id else { return }
                NSLog("Underlay: the guest did not suspend in time; sleeping anyway")
                self.allow()
            }
        default:
            break
        }
    }

    private func allow() {
        guard let id = pending else { return }
        pending = nil
        IOAllowPowerChange(root, id)
    }

    func guestSuspended() {
        let requested = awaitingSuspend
        awaitingSuspend = false
        if macSleeping {
            allow()
        } else if paused {
            NSLog("Underlay: Linux confirmed suspend")
        } else if requested {
            // An earlier wake may have arrived before logind started waiting.
            onWake()
        } else {
            paused = true
            onPause()
        }
    }
}
