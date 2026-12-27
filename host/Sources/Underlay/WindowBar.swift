// The guest's pixels always occupy the whole content view. Keep the
// window controls in AppKit's title bar, outside the input surface.
import AppKit

/// The same destinations in the title bar, full screen and status menu.
enum GuestAction: String {
    case library, sharing, resources, performance, enterFullScreen, exitFullScreen

    static func presentation(windowed: Bool) -> Self {
        windowed ? .enterFullScreen : .exitFullScreen
    }

    var tab: LibraryModel.Tab? {
        switch self {
        case .library: .overview
        case .sharing: .sharing
        case .resources: .resources
        case .performance, .enterFullScreen, .exitFullScreen: nil
        }
    }

    var label: String {
        if self == .enterFullScreen { return "Enter Full Screen" }
        if self == .exitFullScreen { return "Exit Full Screen" }
        if self == .library { return "Library" }
        return tab?.title ?? "Toggle Frame Statistics"
    }

    var symbol: String {
        switch self {
        case .enterFullScreen: "arrow.up.left.and.arrow.down.right"
        case .exitFullScreen: "arrow.down.right.and.arrow.up.left"
        case .library: "rectangle.grid.2x2"
        case .sharing: "folder"
        case .resources: "slider.horizontal.3"
        case .performance: "gauge.with.dots.needle.67percent"
        }
    }

    var help: String {
        switch self {
        case .enterFullScreen, .exitFullScreen: "\(label) (⌃⌥⌘\(GuestShortcut.window.rawValue))"
        default: label
        }
    }
}

extension App {
    func performGuestAction(_ action: GuestAction) {
        switch action {
        case .enterFullScreen, .exitFullScreen:
            guard action == .presentation(windowed: options.windowed) else { return }
            toggleGuestPresentation()
        case .performance: toggleHUD()
        default: showLibrary(tab: action.tab)
        }
    }
}

final class WindowBar: NSObject, NSToolbarDelegate {
    typealias Action = GuestAction
    private typealias ID = NSToolbarItem.Identifier
    private let identity = ID("machine")
    let managed: Bool
    private let performAction: (Action) -> Void
    private let heading = NSStackView()
    private let title = NSTextField(labelWithString: "")
    private lazy var titleWidth = title.widthAnchor.constraint(lessThanOrEqualToConstant: 168)
    private var detail: NSTextField?

    init(window: NSWindow, name: String, desktop: String?, logo: NSImage?, managed: Bool,
         action: @escaping (Action) -> Void) {
        self.managed = managed
        performAction = action
        super.init()
        heading.orientation = .horizontal
        heading.alignment = .centerY
        heading.spacing = 7
        if let logo {
            let mark = NSImageView(image: logo)
            mark.imageScaling = .scaleProportionallyUpOrDown
            mark.widthAnchor.constraint(equalToConstant: 17).isActive = true
            mark.heightAnchor.constraint(equalToConstant: 17).isActive = true
            mark.setAccessibilityElement(false)
            heading.addArrangedSubview(mark)
        }
        title.stringValue = name
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        title.lineBreakMode = .byTruncatingTail
        titleWidth.isActive = true
        heading.addArrangedSubview(title)
        if let desktop {
            let subtitle = NSTextField(labelWithString: desktop)
            subtitle.font = .systemFont(ofSize: 12)
            subtitle.textColor = .secondaryLabelColor
            heading.addArrangedSubview(subtitle)
            detail = subtitle
        }
        window.title = name
        window.titleVisibility = .hidden
        window.toolbarStyle = .unifiedCompact
        let bar = NSToolbar(identifier: "Guest")
        bar.delegate = self
        bar.displayMode = .iconOnly
        bar.centeredItemIdentifiers = [identity]
        resize(to: window.frame.width)
        window.toolbar = bar
    }

    func rename(_ name: String) {
        title.stringValue = name
    }

    // Leave room either side of the centered title for the traffic
    // lights and native toolbar groups, including the overflow menu.
    func resize(to width: CGFloat) {
        let compact = width < 600
        detail?.isHidden = compact
        titleWidth.constant = min(168, max(44, width - (compact ? 360 : 460)))
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        if managed {
            return [ID(Action.library.rawValue), .flexibleSpace, identity, .flexibleSpace,
                    ID(Action.sharing.rawValue), ID(Action.resources.rawValue), ID(Action.enterFullScreen.rawValue)]
        }
        return [.flexibleSpace, identity, .flexibleSpace, ID(Action.performance.rawValue), ID(Action.enterFullScreen.rawValue)]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: id)
        if id == identity {
            item.view = heading
            item.isBordered = false
            item.autovalidates = false
            item.isEnabled = true
            item.visibilityPriority = .high
            return item
        }
        guard let action = Action(rawValue: id.rawValue) else { return nil }
        item.label = action.label
        item.toolTip = action.help
        if action == .enterFullScreen { item.visibilityPriority = .high }
        item.image = NSImage(systemSymbolName: action.symbol, accessibilityDescription: action.label)
        item.target = self
        item.action = #selector(invoke(_:))
        return item
    }

    @objc private func invoke(_ sender: NSToolbarItem) {
        if let action = Action(rawValue: sender.itemIdentifier.rawValue) { performAction(action) }
    }
}
