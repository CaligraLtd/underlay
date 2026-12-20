import XCTest
@testable import Underlay

final class UpdaterTests: XCTestCase {
    func testConfigurationRequiresBundledAppAndBothSparkleKeys() {
        let valid: [String: Any] = [
            "SUFeedURL": "https://example.com/appcast.xml",
            "SUPublicEDKey": "dGVzdC1wdWJsaWMta2V5",
        ]
        XCTAssertEqual(
            UpdaterConfig.from(bundled: true, background: false, snapshots: false, info: valid),
            UpdaterConfig(feedURL: "https://example.com/appcast.xml",
                          publicEDKey: "dGVzdC1wdWJsaWMta2V5")
        )
        XCTAssertNil(UpdaterConfig.from(bundled: false, background: false, snapshots: false, info: valid))
        XCTAssertNil(UpdaterConfig.from(bundled: true, background: true, snapshots: false, info: valid))
        XCTAssertNil(UpdaterConfig.from(bundled: true, background: false, snapshots: true, info: valid))
        XCTAssertNil(UpdaterConfig.from(bundled: true, background: false, snapshots: false, info: nil))

        XCTAssertNil(UpdaterConfig.from(bundled: true, background: false, snapshots: false, info: [
            "SUFeedURL": "https://example.com/appcast.xml",
        ]))
        XCTAssertNil(UpdaterConfig.from(bundled: true, background: false, snapshots: false, info: [
            "SUFeedURL": "ftp://example.com/appcast.xml",
            "SUPublicEDKey": "abc",
        ]))
        XCTAssertNil(UpdaterConfig.from(bundled: true, background: false, snapshots: false, info: [
            "SUFeedURL": "   ",
            "SUPublicEDKey": "abc",
        ]))
    }

    func testStagingChannelToggleAndGentleReminderSuppression() {
        let policy = UpdaterPolicy(includeStaging: false)
        XCTAssertTrue(policy.allowedChannels.isEmpty)
        policy.includeStaging = true
        XCTAssertEqual(policy.allowedChannels, ["staging"])

        XCTAssertFalse(policy.shouldHandleScheduledUpdate(coveringGuest: true))
        XCTAssertTrue(policy.shouldHandleScheduledUpdate(coveringGuest: false))

        policy.recordDeferredUpdate(version: "0.3.0")
        XCTAssertEqual(policy.pendingUpdateVersion, "0.3.0")
        policy.clearPendingUpdate()
        XCTAssertNil(policy.pendingUpdateVersion)
    }

    func testPostponeRelaunchCoordinatesShutdownAndSuppressesOpenAgain() {
        let policy = UpdaterPolicy()
        XCTAssertFalse(policy.suppressesOpenAgain)

        var invoked = 0
        let postponed = policy.postponeRelaunch(needsShutdown: true) { invoked += 1 }
        XCTAssertTrue(postponed)
        XCTAssertTrue(policy.hasPendingInstall)
        XCTAssertTrue(policy.suppressesOpenAgain)

        let handler = policy.consumePendingInstall()
        XCTAssertNotNil(handler)
        handler?()
        XCTAssertEqual(invoked, 1)
        XCTAssertFalse(policy.hasPendingInstall)
        // Relaunch suppression stays active until process exit.
        XCTAssertTrue(policy.suppressesOpenAgain)
        XCTAssertNil(policy.consumePendingInstall())
    }

    func testImmediateRelaunchAndInstallOnQuitResetOnSkipOrAbort() {
        let immediate = UpdaterPolicy()
        XCTAssertFalse(immediate.postponeRelaunch(needsShutdown: false) {})
        XCTAssertTrue(immediate.suppressesOpenAgain)
        immediate.abortPendingUpdate(clearInstallOnQuit: true)
        XCTAssertFalse(immediate.suppressesOpenAgain)

        let onQuit = UpdaterPolicy()
        XCTAssertFalse(onQuit.suppressesOpenAgain)
        onQuit.markInstallOnQuitArmed()
        XCTAssertTrue(onQuit.suppressesOpenAgain)
        // A "no update" error must not disarm an already-armed install on quit.
        onQuit.abortPendingUpdate(clearInstallOnQuit: false)
        XCTAssertTrue(onQuit.suppressesOpenAgain)
        onQuit.clearInstallOnQuit()
        XCTAssertFalse(onQuit.suppressesOpenAgain)
    }
}
