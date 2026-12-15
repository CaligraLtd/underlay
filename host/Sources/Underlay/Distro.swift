// The distributions the app makes a machine of. Arch is installed from
// its tarball with the app's own packages and boots through the firmware,
// as it always has; the others are their own official images, started on
// the app's kernel with the guest kit (guest/kit, guest/image/
// import-image.sh). The raw values are what a machine.json and the
// builder's image.conf call them.
import Foundation

enum Distro: String, CaseIterable, Identifiable {
    case arch, fedora, ubuntu, debian

    var id: String { rawValue }

    var title: String {
        switch self {
        case .arch: "Arch Linux"
        case .fedora: "Fedora"
        case .ubuntu: "Ubuntu"
        case .debian: "Debian"
        }
    }

    /// As in "Arch's repositories".
    var short: String { self == .arch ? "Arch" : title }

    /// Which release a new machine gets.
    var release: String {
        switch self {
        case .arch: "Rolling"
        case .fedora: "45"
        case .ubuntu: "26.04 LTS"
        case .debian: "13"
        }
    }

    var line: String {
        switch self {
        case .arch: "A minimal system. The only option with Hyprland."
        case .fedora: "Recent software with GNOME or KDE Plasma."
        case .ubuntu: "Long-term support with Ubuntu Desktop or Kubuntu."
        case .debian: "A stable base with GNOME or KDE Plasma."
        }
    }

    /// What is downloaded, as the progress names it.
    var source: String {
        switch self {
        case .arch: "Arch Linux ARM"
        case .fedora: "Fedora 45"
        case .ubuntu: "Ubuntu 26.04"
        case .debian: "Debian 13"
        }
    }

    /// The tool a console's user installs things with.
    var installer: String {
        switch self {
        case .arch: "pacman"
        case .fedora: "dnf"
        case .ubuntu, .debian: "apt"
        }
    }

    /// The desktops setup-desktop in the guest knows for it, first the
    /// one it is known for.
    var desktops: [Desktop] {
        switch self {
        case .arch: [.plasma, .hyprland, .gnome, .none]
        case .fedora, .ubuntu, .debian: [.gnome, .plasma, .none]
        }
    }

    /// A desktop as this distribution has it.
    func line(for desktop: Desktop) -> String {
        switch (self, desktop) {
        case (.fedora, .gnome): "Fedora Workstation, with GNOME."
        case (.fedora, .plasma): "Fedora KDE Plasma Desktop."
        case (.ubuntu, .gnome): "Ubuntu Desktop, with Ubuntu's dock and apps."
        case (.ubuntu, .plasma): "Kubuntu, with KDE Plasma."
        case (_, .none): "Command line only. You can install a desktop later with \(installer)."
        default: desktop.line
        }
    }

    /// The distributions this copy of the app can make: all of them where
    /// the bundle has the guest kit, Arch alone where it has not. A
    /// development run makes none and shows all.
    static var offered: [Distro] { ImageBuild.others || !Bundled.isBundle ? allCases : [.arch] }
}
