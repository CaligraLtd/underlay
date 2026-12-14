// The Mac's displays as the guest's scanouts. Each display belongs to Linux
// or to macOS, as its owner was last chosen, and one that is Linux's keeps
// its scanout: the same monitor is the same output in the guest whenever it
// comes back, so the layout made for it there holds. Scanout 0 is the
// built-in panel's alone. A scanout whose display is away (lid closed,
// cable out, given to macOS) is reported to the guest as disconnected.
import AppKit
import CoreGraphics

struct ScreenMode: Equatable {
    var width: Int
    var height: Int
    var hz: Int
    var widthMM: Int
    var heightMM: Int

    /// underlayd's --display: the size goes into the display's EDID, from
    /// which Linux's desktops choose a scale.
    var arg: String {
        "\(width)x\(height)@\(hz)" + (widthMM > 0 && heightMM > 0 ? "/\(widthMM)x\(heightMM)" : "")
    }
}

/// Which system a display shows.
enum Owner: String {
    case linux, mac

    var other: Owner { self == .linux ? .mac : .linux }
}

/// A display that is connected now.
struct ConnectedDisplay: Identifiable {
    /// What the display is known by across launches and cables.
    let id: String
    let name: String
    let screen: NSScreen
    let owner: Owner
    /// Its scanout, while it is Linux's and one is free.
    let slot: Int?
}

enum Screens {
    /// As many scanouts as the guest is started with. The guest sees that
    /// many outputs, most of them disconnected.
    static let count = 8
    static let builtIn = 0
    /// What the built-in panel is assumed to be when it is not online at
    /// launch (lid closed): the 14-inch panel. Corrected when it appears.
    static let builtInFallback = ScreenMode(width: 3024, height: 1964, hz: 120, widthMM: 0, heightMM: 0)
    static let externalFallback = ScreenMode(width: 2560, height: 1440, hz: 120, widthMM: 0, heightMM: 0)

    static func id(_ screen: NSScreen) -> CGDirectDisplayID {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }

    /// The display's own identity, not its place in the list macOS gives:
    /// that order changes with cables and with which screen has the menu
    /// bar, and a display picked by it is a different one the next time.
    static func key(_ screen: NSScreen) -> String {
        let d = id(screen)
        if CGDisplayIsBuiltin(d) != 0 { return "built-in" }
        if let uuid = CGDisplayCreateUUIDFromDisplayID(d)?.takeRetainedValue() {
            return CFUUIDCreateString(nil, uuid) as String
        }
        return "display-\(CGDisplayVendorNumber(d))-\(CGDisplayModelNumber(d))-\(CGDisplaySerialNumber(d))"
    }

    static func mode(_ screen: NSScreen) -> ScreenMode {
        let scale = screen.backingScaleFactor
        let mm = CGDisplayScreenSize(id(screen))
        return ScreenMode(width: Int(screen.frame.width * scale), height: Int(screen.frame.height * scale),
                          hz: max(screen.maximumFramesPerSecond, 60),
                          widthMM: Int(mm.width.rounded()), heightMM: Int(mm.height.rounded()))
    }

    /// The camera housing at the top of a MacBook's panel, in the scanout's
    /// pixels, origin top left: the gap between the two unobscured top
    /// corners, as deep as the safe area's top inset. Nil for a screen
    /// without one.
    static func notch(_ screen: NSScreen) -> (x: Int, width: Int, height: Int)? {
        let top = screen.safeAreaInsets.top
        guard top > 0, let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea else {
            return nil
        }
        // The left area starts at the screen's left edge, so its width is
        // where the notch starts, whatever coordinates the areas are in.
        let scale = screen.backingScaleFactor
        let width = screen.frame.width - left.width - right.width
        guard width > 0 else { return nil }
        return (Int((left.width * scale).rounded()), Int((width * scale).rounded()), Int((top * scale).rounded()))
    }

    // What is remembered of every display seen: its owner, the scanout it
    // had, and when it was last connected.
    private static let storeKey = "displays"
    private static let newOwnerKey = "newDisplayOwner"

    private struct Known {
        var owner: Owner
        var slot: Int?
        var seen: Double

        init(_ d: [String: Any], fallback: Owner) {
            owner = (d["owner"] as? String).flatMap(Owner.init) ?? fallback
            slot = d["slot"] as? Int
            seen = d["seen"] as? Double ?? 0
        }

        var dictionary: [String: Any] {
            var d: [String: Any] = ["owner": owner.rawValue, "seen": seen]
            if let slot { d["slot"] = slot }
            return d
        }
    }

    /// Whose a display is when it is connected for the first time.
    static var newOwner: Owner {
        get { UserDefaults.standard.string(forKey: newOwnerKey).flatMap(Owner.init) ?? .linux }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: newOwnerKey) }
    }

    private static func load() -> [String: Known] {
        let raw = UserDefaults.standard.dictionary(forKey: storeKey) as? [String: [String: Any]] ?? [:]
        return raw.mapValues { Known($0, fallback: newOwner) }
    }

    private static func save(_ known: [String: Known]) {
        UserDefaults.standard.set(known.mapValues(\.dictionary), forKey: storeKey)
    }

    /// A machine with displays of its own keeps the choice in its record;
    /// otherwise it is the app's, for every machine.
    static func setOwner(_ owner: Owner, of key: String) {
        if var own = Machines.current.displays {
            own[key] = owner.rawValue
            Machines.update { $0.displays = own }
        } else {
            setDefaultOwner(owner, of: key)
        }
    }

    static func setDefaultOwner(_ owner: Owner, of key: String) {
        var known = load()
        var k = known[key] ?? Known([:], fallback: newOwner)
        k.owner = owner
        known[key] = k
        save(known)
    }

    /// The displays connected now, each with its owner and, for Linux's,
    /// its scanout. A display keeps the scanout it had; one that never had
    /// any takes a scanout no known display remembers, and failing that the
    /// one of the display that has been away longest.
    /// `defaults`: as the app's settings have it, whatever the current
    /// machine's own say; nothing is written then.
    static func connected(defaults: Bool = false) -> [ConnectedDisplay] {
        var known = load()
        let own = defaults ? nil : Machines.current.displays
        func owner(_ key: String) -> Owner { own?[key].flatMap(Owner.init) ?? known[key]!.owner }
        let before = known.mapValues(\.dictionary) as NSDictionary
        let now = Date().timeIntervalSince1970
        let screens = NSScreen.screens.map { (key: key($0), screen: $0) }
        for s in screens {
            var k = known[s.key] ?? Known([:], fallback: newOwner)
            // Whole days: this is for telling old from recent, and a finer
            // time would write the defaults at every look.
            k.seen = (now / 86400).rounded(.down) * 86400
            known[s.key] = k
        }
        let present = Set(screens.map(\.key))
        var taken = Set<Int>()
        var slots: [String: Int] = [:]
        let linux = screens.filter { owner($0.key) == .linux }
        for s in linux where s.key == "built-in" {
            slots[s.key] = builtIn
            taken.insert(builtIn)
        }
        for s in linux where s.key != "built-in" {
            if let slot = known[s.key]!.slot, (1..<count).contains(slot), !taken.contains(slot) {
                slots[s.key] = slot
                taken.insert(slot)
            }
        }
        for s in linux where slots[s.key] == nil && s.key != "built-in" {
            let free = (1..<count).filter { !taken.contains($0) }
            // How recently an absent display that remembers the scanout was
            // here; never, for a scanout nobody remembers.
            func claim(_ slot: Int) -> Double {
                known.filter { !present.contains($0.key) && $0.value.slot == slot }.map(\.value.seen).max() ?? 0
            }
            guard let slot = free.min(by: { (claim($0), $0) < (claim($1), $1) }) else {
                NSLog("Underlay: no scanout left for %@", s.screen.localizedName)
                continue
            }
            for (key, k) in known where !present.contains(key) && k.slot == slot { known[key]!.slot = nil }
            slots[s.key] = slot
            taken.insert(slot)
        }
        for (key, slot) in slots { known[key]!.slot = slot }
        if !defaults, !(known.mapValues(\.dictionary) as NSDictionary).isEqual(before) { save(known) }
        return screens.map {
            ConnectedDisplay(id: $0.key, name: $0.screen.localizedName, screen: $0.screen,
                             owner: owner($0.key), slot: slots[$0.key])
        }
    }

    /// The display on each scanout now.
    static func current() -> [Int: ConnectedDisplay] {
        var out: [Int: ConnectedDisplay] = [:]
        for d in connected() { if let slot = d.slot { out[slot] = d } }
        return out
    }

    /// Whether a connected display is macOS's: Linux and macOS are then
    /// side by side, and the pointer goes from one to the other.
    static var mixed: Bool { connected().contains { $0.owner == .mac } }

    /// The connected display a point of the Mac's desktop is on (AppKit's
    /// coordinates).
    static func display(at point: NSPoint) -> ConnectedDisplay? {
        // Its top row and right column too, which a rectangle leaves out.
        connected().first { $0.screen.frame.insetBy(dx: -0.5, dy: -0.5).contains(point) }
    }
}
