// Ctrl-Option-Cmd-H (and D, for a display) as a system-wide hot key, so the way back to Linux
// works from any app whether or not the key tap does: the tap needs the
// Accessibility permission and macOS can switch it off; a registered hot
// key needs neither. Where the tap is running it sees the chord first and
// this never fires.
import AppKit
import Carbon.HIToolbox

final class HotKey {
    private var ref: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private let act: () -> Void
    private let number: UInt32

    /// `act` runs on the main thread at each press.
    init?(key: Int = kVK_ANSI_H, id number: UInt32 = 1, act: @escaping () -> Void) {
        self.act = act
        self.number = number
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let me = Unmanaged.passUnretained(self).toOpaque()
        let installed = InstallEventHandler(GetApplicationEventTarget(), { _, event, me in
            // Every hot key of the app comes to every handler: each takes
            // its own and passes the others on.
            let key = Unmanaged<HotKey>.fromOpaque(me!).takeUnretainedValue()
            var pressed = EventHotKeyID()
            let got = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                        nil, MemoryLayout<EventHotKeyID>.size, nil, &pressed)
            guard got == noErr, pressed.id == key.number else { return OSStatus(eventNotHandledErr) }
            key.act()
            return noErr
        }, 1, &spec, me, &handler)
        let id = EventHotKeyID(signature: OSType(0x554E_4459), id: number)
        let registered = RegisterEventHotKey(UInt32(key), UInt32(cmdKey | optionKey | controlKey), id,
                                             GetApplicationEventTarget(), 0, &ref)
        guard installed == noErr, registered == noErr else {
            NSLog("Underlay: no hot key for the way back (%d, %d)", installed, registered)
            return nil
        }
    }
}
