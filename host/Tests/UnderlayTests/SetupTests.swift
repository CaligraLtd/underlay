import XCTest
@testable import Underlay

final class SetupTests: XCTestCase {
    func testOneWriterEvenWhenRetryingTheSameDisk() throws {
        var setup = LibraryModel.Setup(machine: "linux", source: "Arch", desktop: .plasma, imported: false)
        let first = try XCTUnwrap(setup.beginWrite())
        XCTAssertNil(setup.beginWrite())
        XCTAssertTrue(setup.finishWrite(first))
        setup.phase = .failed("download")
        let retry = try XCTUnwrap(setup.beginWrite())
        XCTAssertFalse(setup.finishWrite(first))
        XCTAssertEqual(setup.writer, retry)
        setup.phase = .cancelling
        XCTAssertNil(setup.beginWrite())
        XCTAssertTrue(setup.finishWrite(retry))
        XCTAssertNil(setup.writer)
        XCTAssertNil(setup.beginWrite())
    }

    func testFirstBootCannotRebuildOrDiscardTheDisk() {
        var setup = LibraryModel.Setup(machine: "linux", source: "Debian", desktop: .gnome, imported: false,
                                       phase: .firstBoot, automatic: false)
        XCTAssertNil(setup.beginWrite())
        let model = LibraryModel()
        model.setup = setup
        model.cancelSetup()
        XCTAssertFalse(model.cancelWriteBeforeQuit { XCTFail() })
        model.setupDone(machine: "previous")
        XCTAssertEqual(model.setup?.phase, .firstBoot)
        XCTAssertEqual(model.setup?.automatic, false)
    }
}

extension SetupTests {
    func testInstallerAlwaysRefreshesTheConsoleWhenVisible() {
        let model = LibraryModel()
        let m = Machine(id: "test-linux", name: "Linux")
        let setup = LibraryModel.Setup(machine: m.id, source: "Arch", desktop: .plasma, imported: false, phase: .firstBoot)
        model.stage([m], selected: m.id, guest: m.id, run: .starting, setup: setup)
        var pictures = 0
        model.onPicture = { pictures += 1 }
        model.refreshPreview()
        model.run = .running
        model.setup?.boot = .installing
        model.refreshPreview()
        XCTAssertEqual(pictures, 2)
        model.showSettings()
        model.refreshPreview()
        model.showMachine()
        model.selected = "another"
        model.refreshPreview()
        XCTAssertEqual(pictures, 2)
    }
}
