import AppKit
import SwiftUI

extension Color {
    init(hex: UInt32) {
        self.init(red: Double((hex >> 16) & 255) / 255, green: Double((hex >> 8) & 255) / 255, blue: Double(hex & 255) / 255)
    }
}

// Use the Mac’s appearance in the library and in guest controls,
// with optional per-token hex overrides from brand.json.
enum Theme {
    private static func parseHex(_ hex: String?) -> UInt32? {
        guard let hex else { return nil }
        let clean = hex.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")
            .replacingOccurrences(of: "0x", with: "")
        guard clean.count == 6 else { return nil }
        return UInt32(clean, radix: 16)
    }

    private static func adaptive(_ override: String?, _ dark: UInt32, _ light: UInt32) -> NSColor {
        if let v = parseHex(override) {
            return NSColor(srgbRed: CGFloat((v >> 16) & 255) / 255, green: CGFloat((v >> 8) & 255) / 255,
                           blue: CGFloat(v & 255) / 255, alpha: 1)
        }
        return NSColor(name: nil) { appearance in
            let rgb = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat((rgb >> 16) & 255) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                           blue: CGFloat(rgb & 255) / 255, alpha: 1)
        }
    }

    private static var overrides: BrandConfig.ThemeOverrides? { BrandConfig.current.theme }

    static let inkNS = adaptive(overrides?.ink, 0x151619, 0xF7F8FA)
    static let ink = Color(nsColor: inkNS)
    static let side = Color(nsColor: adaptive(overrides?.side, 0x1D1F24, 0xEDEFF3))
    static let surface = Color(nsColor: adaptive(overrides?.surface, 0x202227, 0xFFFFFF))
    static let raised = Color(nsColor: adaptive(overrides?.raised, 0x2B2E35, 0xFFFFFF))
    static let line = Color(nsColor: adaptive(overrides?.line, 0x31343B, 0xDEE1E7))
    static let edge = Color(nsColor: adaptive(overrides?.edge, 0x40444E, 0xCED2DA))
    static let text = Color(nsColor: adaptive(overrides?.text, 0xF5F6F8, 0x191B20))
    static let text2 = Color(nsColor: adaptive(overrides?.text2, 0xB4BAC5, 0x545C6B))
    static let text3 = Color(nsColor: adaptive(overrides?.text3, 0x949CAA, 0x656E7B))
    static let accent = Color(nsColor: adaptive(overrides?.accent, 0x78BAFF, 0x0966CF))
    static let primary = Color(nsColor: adaptive(overrides?.primary ?? overrides?.accent, 0x116ED8, 0x086AD9))
    static let onAccent = Color(nsColor: adaptive(overrides?.onAccent, 0xFFFFFF, 0xFFFFFF))
    static let accentSoft = Color(nsColor: adaptive(overrides?.accentSoft, 0x213B5B, 0xD6E6FA))
    static let accentLine = Color(nsColor: adaptive(overrides?.accentLine, 0x335477, 0xBCD7F6))
    static let green = Color(nsColor: adaptive(overrides?.green, 0x51D7A5, 0x087956))
    static let red = Color(nsColor: adaptive(overrides?.red, 0xFF8F80, 0xBC2E22))
    static let redSoft = Color(nsColor: adaptive(overrides?.redSoft, 0x3A1D1B, 0xFFEBE8))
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
        case .primary: (fill, ink, stroke) = (Theme.primary, Theme.onAccent, .clear)
        case .secondary: (fill, ink, stroke) = (Theme.raised, Theme.text, Theme.edge)
        case .quiet: (fill, ink, stroke) = (.clear, Theme.text2, .clear)
        case .careful: (fill, ink, stroke) = (Theme.redSoft, Theme.red, Theme.red.opacity(0.35))
        }
        return configuration.label
            .font(.system(size: size == .large ? 14 : size == .regular ? 13 : 12, weight: .semibold))
            .foregroundStyle(ink)
            .lineLimit(1)
            .padding(.horizontal, pad)
            .frame(height: height)
            .background(shape.fill(fill))
            .overlay(shape.strokeBorder(stroke, lineWidth: 1))
            .brightness(configuration.isPressed ? -0.08 : 0)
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
                    RadialGradient(colors: [DistroMark.look(distro).0.opacity(0.24), Theme.surface],
                                   center: .center, startRadius: 0, endRadius: g.size.width * 0.62)
                    DistroMark(distro: distro, size: 64)
                }
                if dimmed { Color.black.opacity(0.32) }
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

/// Shared by the library's machine tabs and app preferences. Keep titles
/// outside the cards and let the content decide which rows are visible.
struct SettingsPage<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) { content }
                .padding(.bottom, 12)
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollIndicatorsFlash(onAppear: true)
        .contentMargins(.trailing, -16, for: .scrollIndicators)
        .font(.system(size: 13))
        .foregroundStyle(Theme.text)
        .labeledContentStyle(SettingLabel())
        .toggleStyle(SettingSwitch())
        .buttonStyle(.bordered)
    }
}

struct SettingsGroup<Content: View>: View {
    let title: String
    let note: String?
    let link: String?
    let action: (() -> Void)?
    let content: Content

    init(_ title: String, note: String? = nil, link: String? = nil, action: (() -> Void)? = nil,
         @ViewBuilder content: () -> Content) {
        self.title = title
        self.note = note
        self.link = link
        self.action = action
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title).font(.system(size: 14, weight: .semibold))
                if let link, let action {
                    Spacer()
                    Button(action: action) {
                        HStack(spacing: 4) {
                            Text(link)
                            Image(systemName: "chevron.right").font(.caption)
                        }
                    }.buttonStyle(.plain).foregroundStyle(Theme.accent)
                }
            }
            Card {
                Group(subviews: content) { rows in
                    ForEach(rows) { row in
                        if row.id != rows.first?.id { Rectangle().fill(Theme.line).frame(height: 1) }
                        row.padding(.vertical, 10)
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .padding(.horizontal, 16)
                    }
                }
            }
            if let note {
                Text(note).font(.system(size: 12)).foregroundStyle(Theme.text2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

private struct SettingLabel: LabeledContentStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Group(subviews: configuration.label) { labels in
                    ForEach(labels) { label in
                        if label.id == labels.first?.id { label }
                        else { label.font(.system(size: 12)).foregroundStyle(Theme.text2) }
                    }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            configuration.content
        }
    }
}

private struct SettingSwitch: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        LabeledContent {
            Toggle(configuration).labelsHidden().toggleStyle(.switch).controlSize(.small)
        } label: { configuration.label }
    }
}
