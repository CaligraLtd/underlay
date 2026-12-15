// The design language of the app's own windows: ink surfaces in four
// steps, one lit blue that is only ever the way to Linux, green for a
// Linux that is on, red for what cannot be undone. Spacing goes in steps
// of four; corners are 6 (small), 8 (a control), 12 (a card), 16 (a sheet).
// Buttons are primary (one in a window: the next step), secondary, quiet
// (inside bars and rows) and careful (deleting), at 40, 32 and 26 high.
import AppKit
import SwiftUI

extension Color {
    init(hex: UInt32) {
        self.init(red: Double((hex >> 16) & 255) / 255, green: Double((hex >> 8) & 255) / 255, blue: Double(hex & 255) / 255)
    }
}

enum Theme {
    static let ink = Color(hex: 0x111317)
    static let side = Color(hex: 0x16181D)
    static let surface = Color(hex: 0x1B1E24)
    static let raised = Color(hex: 0x242830)
    static let line = Color(hex: 0x2E333C)
    static let edge = Color(hex: 0x3D434E)
    static let text = Color(hex: 0xF2F4F7)
    static let text2 = Color(hex: 0xAEB4BF)
    static let text3 = Color(hex: 0x8C93A0)
    static let accent = Color(hex: 0x4CC4FA)
    static let onAccent = Color(hex: 0x04202F)
    static let accentSoft = Color(hex: 0x12303F)
    static let accentLine = Color(hex: 0x1F5670)
    static let green = Color(hex: 0x46D39A)
    static let red = Color(hex: 0xFF7A6B)
    static let redSoft = Color(hex: 0x3A1D1B)

    static let inkNS = NSColor(red: 0x11 / 255.0, green: 0x13 / 255.0, blue: 0x17 / 255.0, alpha: 1)
}

struct UButton: ButtonStyle {
    enum Kind { case primary, secondary, quiet, careful }
    enum Size { case large, regular, small }

    var kind = Kind.secondary
    var size = Size.regular
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        let height: CGFloat = size == .large ? 40 : size == .regular ? 32 : 26
        let pad: CGFloat = size == .large ? 20 : size == .regular ? 14 : 10
        let radius: CGFloat = size == .small ? 6 : 8
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let fill: Color, ink: Color, stroke: Color
        switch kind {
        case .primary: (fill, ink, stroke) = (Theme.accent, Theme.onAccent, Theme.accent)
        case .secondary: (fill, ink, stroke) = (Theme.raised, Theme.text, Theme.edge)
        case .quiet: (fill, ink, stroke) = (.clear, Theme.text2, .clear)
        case .careful: (fill, ink, stroke) = (Theme.redSoft, Theme.red, Color(hex: 0x5A2A26))
        }
        return configuration.label
            .font(.system(size: size == .large ? 14 : size == .regular ? 13 : 12, weight: .semibold))
            .foregroundStyle(ink)
            .lineLimit(1)
            .padding(.horizontal, pad)
            .frame(height: height)
            .background(shape.fill(fill))
            .overlay(shape.strokeBorder(stroke, lineWidth: 1))
            .brightness(configuration.isPressed ? -0.06 : 0)
            .opacity(enabled ? 1 : 0.4)
            .contentShape(shape)
    }
}

extension View {
    func ubutton(_ kind: UButton.Kind = .secondary, _ size: UButton.Size = .regular) -> some View {
        buttonStyle(UButton(kind: kind, size: size))
    }
}

/// A state, always said the same way: a dot and a word.
struct Badge: View {
    enum Tone { case on, off, busy }

    let text: String
    let tone: Tone

    var body: some View {
        HStack(spacing: 6) {
            if tone != .off {
                Circle().fill(tone == .on ? Theme.green : Theme.accent).frame(width: 7, height: 7)
            }
            Text(text).font(.system(size: 11.5, weight: .medium)).foregroundStyle(Theme.text)
        }
        .padding(.horizontal, 9).frame(height: 22)
        .background(Capsule().fill(Theme.raised))
        .overlay(Capsule().strokeBorder(Theme.line, lineWidth: 1))
    }
}

/// A distribution's mark: its colour and its letter.
struct DistroMark: View {
    let distro: String?
    var size: CGFloat = 40

    /// The colour that stands for a distribution where its logo does not
    /// fit (an empty screen's tint).
    static func look(_ distro: String?) -> (Color, String) {
        switch Distro(rawValue: distro ?? "arch") {
        case .arch: (Color(hex: 0x1793D1), "A")
        case .fedora: (Color(hex: 0x3C6EB4), "F")
        case .ubuntu: (Color(hex: 0xD9480F), "U")
        case .debian: (Color(hex: 0xB5103C), "D")
        case nil: (Color(hex: 0x5B6472), "L")
        }
    }

    private static var logos: [String: NSImage?] = [:]

    /// The distribution's own logo, from the bundle's `distros` folder;
    /// Tux for one the app does not know or has no logo of.
    static func logo(_ distro: String?) -> NSImage? {
        let id = distro ?? "arch"
        if let known = logos[id] { return known }
        let found = Bundle.main.url(forResource: id, withExtension: "svg", subdirectory: "distros")
            ?? Bundle.main.url(forResource: "logo", withExtension: "svg")
        let image = found.flatMap { NSImage(contentsOf: $0) }
        logos[id] = image
        return image
    }

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
            .fill(Theme.raised)
            .overlay(RoundedRectangle(cornerRadius: size * 0.28, style: .continuous).strokeBorder(Theme.line, lineWidth: 1))
            .frame(width: size, height: size)
            .overlay {
                if let logo = Self.logo(distro) {
                    Image(nsImage: logo).resizable().interpolation(.high).aspectRatio(contentMode: .fit).padding(size * 0.19)
                } else {
                    Text(Self.look(distro).1).font(.system(size: size * 0.46, weight: .bold)).foregroundStyle(Theme.text)
                }
            }
    }
}

/// Keys, as on the keyboard.
struct Keys: View {
    let keys: [String]

    static let home = Keys(keys: ["⌃", "⌥", "⌘", "H"])

    var body: some View {
        HStack(spacing: 3) {
            ForEach(keys, id: \.self) { k in
                Text(k).font(.system(size: 11, weight: .medium, design: .monospaced)).foregroundStyle(Theme.text)
                    .frame(minWidth: 10).padding(.horizontal, 5).frame(height: 20)
                    .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Theme.raised))
                    .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(Theme.edge, lineWidth: 1))
            }
        }
    }
}

struct Card<Content: View>: View {
    var padding: CGFloat = 0
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) { content }
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.surface))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.line, lineWidth: 1))
    }
}

/// A row of a card: an icon, what it is, one control.
struct CardRow<Control: View>: View {
    var symbol: String?
    let title: String
    var note = ""
    var first = false
    @ViewBuilder var control: Control

    var body: some View {
        VStack(spacing: 0) {
            if !first { Rectangle().fill(Theme.line).frame(height: 1) }
            HStack(spacing: 12) {
                if let symbol {
                    Image(systemName: symbol).font(.system(size: 13)).foregroundStyle(Theme.text2).frame(width: 18)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.system(size: 13.5, weight: .medium)).foregroundStyle(Theme.text)
                    if !note.isEmpty {
                        Text(note).font(.system(size: 12)).foregroundStyle(Theme.text2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 8)
                control
            }
            .padding(.horizontal, 16).padding(.vertical, 8).frame(minHeight: 52)
        }
    }
}

/// A Linux's screen, small: the picture of it when there is one, and a
/// plain desktop in its colour when there is not.
struct ScreenPreview: View {
    let image: NSImage?
    let distro: String?
    var dimmed = false
    var fit = false

    var body: some View {
        GeometryReader { g in
            ZStack {
                if let image {
                    Image(nsImage: image).resizable().aspectRatio(contentMode: fit ? .fit : .fill)
                        .frame(width: g.size.width, height: g.size.height).background(Color.black).clipped()
                } else {
                    // Nothing seen of it yet: its mark on an empty screen.
                    Theme.surface
                    DistroMark(distro: distro, size: 56)
                }
                if dimmed { Theme.ink.opacity(0.6) }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Theme.edge, lineWidth: 1))
    }
}

struct Note: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text).font(.system(size: 12.5)).foregroundStyle(Theme.text2).fixedSize(horizontal: false, vertical: true)
    }
}
