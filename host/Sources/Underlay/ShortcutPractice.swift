import AppKit
import Carbon.HIToolbox
import SwiftUI

/// The first run has no guest or global hot key yet. A replay from
/// Shortcuts can have both, so both paths feed the same exercise.
final class ShortcutPractice: ObservableObject {
    static let preference = "practicedSwitchShortcut"
    static let modifiers: NSEvent.ModifierFlags = [.control, .option, .command]

    struct State: Equatable {
        var held: NSEvent.ModifierFlags = []
        var recognized = false

        var released: Bool { recognized && held.isEmpty }

        mutating func update(_ flags: NSEvent.ModifierFlags, key: UInt16? = nil, repeating: Bool = false) {
            held = flags.intersection(ShortcutPractice.modifiers)
            if !repeating, key == UInt16(kVK_ANSI_H), held == ShortcutPractice.modifiers,
               flags.intersection([.shift, .function]).isEmpty {
                recognized = true
            }
        }
    }

    let replay: Bool
    @Published var state = State()
    private var monitor: Any?
    private weak var window: NSWindow?

    init(replay: Bool) { self.replay = replay }

    var active: Bool { NSApp.isActive && window?.isKeyWindow == true }

    func begin(in window: NSWindow) {
        guard monitor == nil else { return }
        self.window = window
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
            guard let self, active, event.window == nil || event.window === self.window else { return event }
            if event.type == .flagsChanged {
                state.update(event.modifierFlags)
            } else if event.keyCode == kVK_ANSI_H {
                state.update(event.modifierFlags, key: event.keyCode, repeating: event.isARepeat)
                return nil
            } else if event.modifierFlags.isSuperset(of: Self.modifiers) {
                // A mistyped exercise must never restart or power off Linux.
                return nil
            }
            return event
        }
    }

    func end() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        window = nil
    }

    deinit { end() }
}

struct ShortcutPracticePage: View {
    @ObservedObject var practice: ShortcutPractice
    let window: NSWindow
    let finish: (Bool) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private func key(_ symbol: String, _ label: String, _ flag: NSEvent.ModifierFlags? = nil) -> some View {
        let active = practice.state.recognized || (flag.map { practice.state.held.contains($0) } ?? false)
        let frame = RoundedRectangle(cornerRadius: 10, style: .continuous)
        return Group {
            if flag != nil {
                VStack(alignment: .trailing, spacing: 0) {
                    Text(symbol).font(.system(size: 24, weight: .medium))
                    Spacer()
                    Text(label).font(.system(size: 12, weight: .medium))
                }
                .padding(.horizontal, 12).padding(.vertical, 9)
                .frame(width: 98, height: 78, alignment: .trailing)
            } else {
                Text(symbol).font(.system(size: 26, weight: .medium)).frame(width: 78, height: 78)
            }
        }
        .foregroundStyle(active ? Theme.accent : Theme.text)
        .background(frame.fill(active ? Theme.accentSoft : Theme.raised))
        .overlay(frame.strokeBorder(active ? Theme.accent : Theme.edge))
        .background(frame.fill(active ? Theme.accentLine : Theme.edge).offset(y: active ? 0 : 3))
        .offset(y: active ? 3 : 0)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.1), value: active)
    }

    private var instruction: String {
        if practice.state.released { return practice.replay ? "Returning to Shortcuts…" : "Opening the distribution picker…" }
        if practice.state.recognized { return "Release the keys to continue" }
        if practice.state.held == ShortcutPractice.modifiers { return "Now press H" }
        return "Hold Control, Option and Command, then press H"
    }

    var body: some View {
        VStack(spacing: 0) {
            Mark(size: 62)
            Text("Switch back to macOS")
                .font(.system(size: 28, weight: .bold)).foregroundStyle(Theme.text).padding(.top, 14)
            Text("Linux keeps running when you switch. Use the same shortcut to return.")
                .font(.system(size: 14)).foregroundStyle(Theme.text2).padding(.top, 9)
            Card {
                VStack(spacing: 24) {
                    Text(instruction).font(.system(size: 17, weight: .semibold)).foregroundStyle(Theme.text)
                    HStack(spacing: 10) {
                        key("⌃", "control", .control)
                        key("⌥", "option", .option)
                        key("⌘", "command", .command)
                        key("H", "")
                    }
                    Text(practice.state.recognized ? "Shortcut recognized" :
                         practice.replay ? "Practice here without leaving Underlay." : "Press the shortcut now to continue.")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(practice.state.recognized ? Theme.accent : Theme.text2)
                }
                .frame(maxWidth: .infinity).padding(.vertical, 28)
            }
            .padding(.top, 28)
            if practice.replay {
                Button("Cancel") { finish(false) }.ubutton(.secondary).keyboardShortcut(.cancelAction).padding(.top, 18)
            }
        }
        .frame(width: 550)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.ink)
        .onAppear { practice.begin(in: window) }
        .onDisappear { practice.end() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification, object: window)) { _ in
            practice.state = .init()
        }
        .task(id: practice.state.released) {
            guard practice.state.released else { return }
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            if practice.active && practice.state.released { finish(true) }
        }
    }
}
