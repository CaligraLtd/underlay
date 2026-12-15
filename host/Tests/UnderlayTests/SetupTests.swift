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
