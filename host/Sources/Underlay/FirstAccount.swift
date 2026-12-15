// What a new Linux is made with: the account the agent hands to the
// guest's first-boot service, so nothing is typed on a console, and the
// desktop it sets up. The library asks for both (Library.swift).
import Foundation

struct FirstAccount {
    let name: String
    let password: String
    let autologin: Bool
    let desktop: Desktop
    /// The guest's host name; empty leaves the image's.
    var host = ""
    /// The distribution the machine is made of; nil for a disk image of
    /// the user's, which has its account already.
    var distro: Distro? = .arch

    /// The rules useradd and the guest's firstboot hold a name to.
    static func nameProblem(_ n: String) -> String? {
        if n.isEmpty { return "" }
        guard n.count <= 32, let first = n.unicodeScalars.first,
              CharacterSet.lowercaseLetters.contains(first) || first == "_",
              n.unicodeScalars.allSatisfy({ ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" || $0 == "_" })
        else { return "Use lowercase letters, digits, - and _, starting with a letter." }
        let taken = ["root", "bin", "daemon", "mail", "ftp", "http", "nobody", "dbus", "polkitd", "alpm", "git", "avahi"]
        if taken.contains(n) || n.hasPrefix("systemd-") { return "\(n) is one of the system's own." }
        return nil
    }
}

/// What the guest sets itself up with on its first boot (setup-desktop in
/// the guest package); the raw values are the protocol's.
enum Desktop: UInt8, CaseIterable {
    case plasma = 2, hyprland = 1, gnome = 3, none = 0

    var title: String {
        switch self {
        case .plasma: "KDE Plasma"
        case .hyprland: "Hyprland"
        case .gnome: "GNOME"
        case .none: "None"
        }
    }

    var line: String {
        switch self {
        case .plasma: "A traditional desktop with a panel and detailed settings."
        case .hyprland: "Tiling windows. Click Apps or press ⌘Space to launch apps. Press ⌘Return for a terminal."
        case .gnome: "A simple desktop built around gestures and search."
        case .none: "Command line only."
        }
    }

    init?(name: String) {
        guard let d = Desktop.allCases.first(where: { "\($0)" == name }) else { return nil }
        self = d
    }
}
