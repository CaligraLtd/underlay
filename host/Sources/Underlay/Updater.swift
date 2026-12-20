// Sparkle 2 app updater, isolated from upstream files so rebases stay small.
// Activates only in bundled builds whose Info.plist supplies both SUFeedURL
// and SUPublicEDKey.
import AppKit
import Foundation
import Sparkle
import SwiftUI

struct UpdaterConfig: Equatable {
    let feedURL: String
    let publicEDKey: String

    static func from(bundled: Bool, background: Bool, snapshots: Bool,
                     info: [String: Any]?) -> UpdaterConfig? {
        guard bundled, !background, !snapshots, let info else { return nil }
        guard let rawFeed = info["SUFeedURL"] as? String,
              let rawKey = info["SUPublicEDKey"] as? String else { return nil }
        let feed = rawFeed.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !feed.isEmpty, !key.isEmpty,
              let url = URL(string: feed),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              url.host != nil else { return nil }
        return UpdaterConfig(feedURL: feed, publicEDKey: key)
    }
}

/// Pure policy and shutdown coordination state for Sparkle updates.
/// Kept separate from SPUStandardUpdaterController so unit tests can exercise
/// every transition without a live bundle or network.
final class UpdaterPolicy {
    static let stagingChannel = "staging"

    var includeStaging: Bool
    private(set) var pendingUpdateVersion: String?
    private(set) var installOnQuitArmed = false
    private(set) var relaunchingForUpdate = false
    private var pendingInstall: (() -> Void)?

    init(includeStaging: Bool = false) {
        self.includeStaging = includeStaging
    }

    var allowedChannels: Set<String> {
        includeStaging ? [Self.stagingChannel] : []
    }

    var hasPendingInstall: Bool { pendingInstall != nil }

    /// Any update installation (relaunch or install-on-quit) owns process exit
    /// so Underlay's own `open -n` relaunch shell must not run alongside it.
    var suppressesOpenAgain: Bool {
        pendingInstall != nil || installOnQuitArmed || relaunchingForUpdate
    }

    func shouldHandleScheduledUpdate(coveringGuest: Bool) -> Bool {
        !coveringGuest
    }

    func recordDeferredUpdate(version: String) {
        pendingUpdateVersion = version
    }

    func clearPendingUpdate() {
        pendingUpdateVersion = nil
    }

    func postponeRelaunch(needsShutdown: Bool, handler: @escaping () -> Void) -> Bool {
        if needsShutdown {
            pendingInstall = handler
            return true
        }
        relaunchingForUpdate = true
        return false
    }

    func consumePendingInstall() -> (() -> Void)? {
        guard let handler = pendingInstall else { return nil }
        pendingInstall = nil
        relaunchingForUpdate = true
        return handler
    }

    func markRelaunching() {
        relaunchingForUpdate = true
    }

    func markInstallOnQuitArmed() {
        installOnQuitArmed = true
    }

    func clearInstallOnQuit() {
        installOnQuitArmed = false
    }

    func abortPendingUpdate(clearInstallOnQuit: Bool) {
        pendingInstall = nil
        relaunchingForUpdate = false
        if clearInstallOnQuit {
            installOnQuitArmed = false
        }
    }
}

final class Updater: NSObject, ObservableObject, SPUUpdaterDelegate, SPUStandardUserDriverDelegate {
    static let shared = Updater()
    private static let stagingDefaultsKey = "includeStagingUpdates"

    private let policy: UpdaterPolicy
    private var controller: SPUStandardUpdaterController?
    private var canCheckObservation: NSKeyValueObservation?
    private var autoCheckObservation: NSKeyValueObservation?

    var isCoveringGuest: () -> Bool = { false }
    var revealForUpdateUI: () -> Void = {}
    var needsShutdownBeforeUpdate: () -> Bool = { false }
    var beginShutdownForUpdate: (@escaping () -> Void) -> Void = { $0() }
    var onRelaunchPrepared: () -> Void = {}

    @Published private(set) var isEnabled = false
    @Published private(set) var canCheckForUpdates = false
    @Published private(set) var pendingUpdateVersion: String?
    @Published var automaticallyChecksForUpdates = true {
        didSet {
            guard let updater = controller?.updater,
                  updater.automaticallyChecksForUpdates != automaticallyChecksForUpdates else { return }
            updater.automaticallyChecksForUpdates = automaticallyChecksForUpdates
        }
    }
    @Published var includeStagingUpdates: Bool {
        didSet {
            policy.includeStaging = includeStagingUpdates
            UserDefaults.standard.set(includeStagingUpdates, forKey: Self.stagingDefaultsKey)
        }
    }

    var hasPendingInstall: Bool { policy.hasPendingInstall }
    var suppressesOpenAgain: Bool { policy.suppressesOpenAgain }

    private var previewVersionDisplay: String?

    var currentVersionDisplay: String {
        if let previewVersionDisplay { return previewVersionDisplay }
        let info = Bundle.main.infoDictionary
        let short = (info?["CFBundleShortVersionString"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let build = (info?["CFBundleVersion"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !short.isEmpty, !build.isEmpty, short != build {
            return "\(short) (\(build))"
        }
        return short.isEmpty ? build : short
    }

    override init() {
        let staging = UserDefaults.standard.bool(forKey: Self.stagingDefaultsKey)
        self.policy = UpdaterPolicy(includeStaging: staging)
        self.includeStagingUpdates = staging
        super.init()
    }

    func stageForPreview(enabled: Bool, canCheck: Bool = true,
                         pendingVersion: String? = nil, versionDisplay: String? = nil) {
        isEnabled = enabled
        canCheckForUpdates = canCheck
        pendingUpdateVersion = pendingVersion
        previewVersionDisplay = versionDisplay
    }

    func start(options: Options) {
        guard controller == nil else { return }
        guard let config = UpdaterConfig.from(
            bundled: options.bundled,
            background: options.background,
            snapshots: options.snapshots != nil,
            info: Bundle.main.infoDictionary
        ) else { return }

        let c = SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: self,
            userDriverDelegate: self
        )
        controller = c
        isEnabled = true
        canCheckForUpdates = c.updater.canCheckForUpdates
        automaticallyChecksForUpdates = c.updater.automaticallyChecksForUpdates
        canCheckObservation = c.updater.observe(\.canCheckForUpdates, options: [.new]) { [weak self] updater, _ in
            DispatchQueue.main.async { self?.canCheckForUpdates = updater.canCheckForUpdates }
        }
        autoCheckObservation = c.updater.observe(\.automaticallyChecksForUpdates, options: [.new]) { [weak self] updater, _ in
            DispatchQueue.main.async {
                guard let self, self.automaticallyChecksForUpdates != updater.automaticallyChecksForUpdates else { return }
                self.automaticallyChecksForUpdates = updater.automaticallyChecksForUpdates
            }
        }
        NSLog("Underlay: Sparkle updater active (%@)", config.feedURL)
    }

    func checkForUpdates() {
        guard let controller else { return }
        if isCoveringGuest() { revealForUpdateUI() }
        NSApp.activate(ignoringOtherApps: true)
        controller.checkForUpdates(nil)
    }

    @discardableResult
    func completePostponedInstall() -> Bool {
        guard let install = policy.consumePendingInstall() else { return false }
        onRelaunchPrepared()
        install()
        return true
    }

    // MARK: - SPUUpdaterDelegate

    func allowedChannels(for updater: SPUUpdater) -> Set<String> {
        policy.allowedChannels
    }

    func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem,
                 untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        onRelaunchPrepared()
        if policy.postponeRelaunch(needsShutdown: needsShutdownBeforeUpdate(), handler: installHandler) {
            beginShutdownForUpdate { [weak self] in
                self?.completePostponedInstall()
            }
            return true
        }
        return false
    }

    func updaterWillRelaunchApplication(_ updater: SPUUpdater) {
        policy.markRelaunching()
        onRelaunchPrepared()
    }

    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
                 immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        policy.markInstallOnQuitArmed()
        onRelaunchPrepared()
        return false
    }

    func updater(_ updater: SPUUpdater, userDidMake choice: SPUUserUpdateChoice,
                 forUpdate updateItem: SUAppcastItem, state: SPUUserUpdateState) {
        guard state.stage == .installing else { return }
        switch choice {
        case .dismiss:
            policy.markInstallOnQuitArmed()
            onRelaunchPrepared()
        case .skip:
            policy.clearInstallOnQuit()
        case .install:
            break
        @unknown default:
            break
        }
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: Error) {
        let nsError = error as NSError
        let isNoUpdate = nsError.domain == SUSparkleErrorDomain && nsError.code == SUError.noUpdateError.rawValue
        policy.abortPendingUpdate(clearInstallOnQuit: !isNoUpdate)
    }

    // MARK: - SPUStandardUserDriverDelegate

    var supportsGentleScheduledUpdateReminders: Bool { true }

    func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem,
                                                              andInImmediateFocus immediateFocus: Bool) -> Bool {
        policy.shouldHandleScheduledUpdate(coveringGuest: isCoveringGuest())
    }

    func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool,
                                                   forUpdate update: SUAppcastItem,
                                                   state: SPUUserUpdateState) {
        if !handleShowingUpdate {
            policy.recordDeferredUpdate(version: update.displayVersionString)
            pendingUpdateVersion = policy.pendingUpdateVersion
        } else if isCoveringGuest() {
            revealForUpdateUI()
        }
    }

    func standardUserDriverWillShowModalAlert() {
        if isCoveringGuest() { revealForUpdateUI() }
    }

    func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) {
        policy.clearPendingUpdate()
        pendingUpdateVersion = nil
    }

    func standardUserDriverWillFinishUpdateSession() {
        policy.clearPendingUpdate()
        pendingUpdateVersion = nil
    }
}
