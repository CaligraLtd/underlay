// Forward the standard extended profile only. No discovery, pairing or
// background input. A complete report also reestablishes state on reconnect.
import GameController

struct GamepadReport: Equatable {
    var buttons = 0
    var leftX: Float = 0, leftY: Float = 0, rightX: Float = 0, rightY: Float = 0
    var leftTrigger: Float = 0, rightTrigger: Float = 0
    var hatX = 0, hatY = 0

    func fields(slot: Int) -> [String] {
        func scale(_ value: Float, trigger: Bool = false) -> Int {
            guard value.isFinite else { return 0 }
            let bounded = max(trigger ? 0 : -1, min(1, value))
            return Int((bounded * (trigger ? 255 : 32767)).rounded())
        }
        // GameController's positive Y points up. Linux ABS_Y points down.
        return [slot, buttons, scale(leftX), scale(-leftY), scale(rightX), scale(-rightY),
                scale(leftTrigger, trigger: true), scale(rightTrigger, trigger: true),
                hatX.signum(), -hatY.signum()].map(String.init)
    }
}

extension GamepadReport {
    init(_ pad: GCExtendedGamepad) {
        self.init()
        let keys: [GCControllerButtonInput?] = [
            pad.buttonA, pad.buttonB, pad.buttonX, pad.buttonY,
            pad.leftShoulder, pad.rightShoulder, pad.buttonOptions, pad.buttonMenu,
            pad.buttonHome, pad.leftThumbstickButton, pad.rightThumbstickButton,
        ]
        for (index, key) in keys.enumerated() where key?.isPressed == true {
            buttons |= 1 << index
        }
        leftX = pad.leftThumbstick.xAxis.value
        leftY = pad.leftThumbstick.yAxis.value
        rightX = pad.rightThumbstick.xAxis.value
        rightY = pad.rightThumbstick.yAxis.value
        leftTrigger = pad.leftTrigger.value
        rightTrigger = pad.rightTrigger.value
        hatX = (pad.dpad.right.isPressed ? 1 : 0) - (pad.dpad.left.isPressed ? 1 : 0)
        hatY = (pad.dpad.up.isPressed ? 1 : 0) - (pad.dpad.down.isPressed ? 1 : 0)
    }
}

// Don't renumber a second player when the first unplugs. A neutral report
// keeps the Linux device present across focus changes and releases its keys.
final class GamepadSlots<ID: Hashable> {
    private let send: ([String]) -> Void
    private var slots = [ID: Int]()
    private var last = [Int: [String]]()
    private(set) var focused = false

    init(send: @escaping ([String]) -> Void) { self.send = send }

    func focus(_ active: Bool) {
        focused = active
        if !active {
            for slot in slots.values { post(GamepadReport(), slot: slot) }
        }
    }

    @discardableResult
    func connect(_ id: ID, _ report: GamepadReport) -> Bool {
        guard focused, let slot = slots[id] ?? (0..<4).first(where: { !slots.values.contains($0) })
        else { return false }
        slots[id] = slot
        post(report, slot: slot)
        return true
    }

    func update(_ id: ID, _ report: GamepadReport) {
        guard focused, let slot = slots[id] else { return }
        post(report, slot: slot)
    }

    func disconnect(_ id: ID) {
        guard let slot = slots.removeValue(forKey: id) else { return }
        last[slot] = nil
        send([String(slot)])
    }

    private func post(_ report: GamepadReport, slot: Int) {
        let fields = report.fields(slot: slot)
        if last[slot] == fields { return }
        last[slot] = fields
        send(fields)
    }
}

final class Gamepads {
    static let shared = Gamepads()
    static let topic = "gamepad-v1"
    var hasFocus: () -> Bool = { false }
    var sessionActive = true { didSet { focusChanged() } }
    var sleeping = false { didSet { focusChanged() } }

    private var slots: GamepadSlots<ObjectIdentifier>?
    private var controllers = [ObjectIdentifier: GCController]()
    private var observers = [NSObjectProtocol]()
    private var active: Bool { sessionActive && !sleeping && hasFocus() }

    // The guest drops its virtual devices when the agent reconnects.
    func ready() {
        end()
        slots = GamepadSlots { Bridge.post(Self.topic, $0) }
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { [weak self] note in
                guard let pad = note.object as? GCController else { return }
                self?.connect(pad)
            },
            center.addObserver(forName: .GCControllerDidDisconnect, object: nil, queue: .main) { [weak self] note in
                guard let self, let pad = note.object as? GCController else { return }
                let id = ObjectIdentifier(pad)
                self.controllers.removeValue(forKey: id)?.extendedGamepad?.valueChangedHandler = nil
                self.slots?.disconnect(id)
                // A fifth controller may have been waiting for a slot.
                if self.active {
                    for other in GCController.controllers() where other !== pad { self.connect(other) }
                }
            },
        ]
        focusChanged()
    }

    func end() {
        for token in observers { NotificationCenter.default.removeObserver(token) }
        observers.removeAll()
        for pad in controllers.values { pad.extendedGamepad?.valueChangedHandler = nil }
        controllers.removeAll()
        slots = nil
    }

    func focusChanged() {
        guard let slots else { return }
        slots.focus(active)
        if slots.focused {
            for pad in GCController.controllers() { connect(pad) }
        } else {
            for pad in controllers.values { pad.extendedGamepad?.valueChangedHandler = nil }
        }
    }

    private func connect(_ pad: GCController) {
        let id = ObjectIdentifier(pad)
        guard let slots, slots.focused, active, let profile = pad.extendedGamepad,
              slots.connect(id, GamepadReport(profile)) else { return }
        controllers[id] = pad
        // GameController uses the main queue by default. Ignore callbacks
        // queued before disconnect, focus loss or an agent replacement.
        profile.valueChangedHandler = { [weak self, weak slots] profile, _ in
            guard let self, let slots, slots.focused else { return }
            guard self.active else { self.focusChanged(); return }
            slots.update(id, GamepadReport(profile))
        }
    }
}
