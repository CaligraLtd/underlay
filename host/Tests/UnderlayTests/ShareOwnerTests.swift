import XCTest
@testable import Underlay

final class ShareOwnerTests: XCTestCase {
    func testParseAcceptsRegularAndHomedAccountsOnly() {
        XCTAssertEqual(ShareOwner.parse("1000:1000"), "1000:1000")
        XCTAssertEqual(ShareOwner.parse("60091:60091\n"), "60091:60091")
        XCTAssertEqual(ShareOwner.parse("60513:100"), "60513:100")
        for bad in [
            "0:0", "999:999", "1000:0", "1000:60514", "1000:65534", "1000:4294967295",
            "60514:60514", "65534:65534", "1000", "a:b", "",
        ] {
            XCTAssertNil(ShareOwner.parse(bad), bad)
        }
    }
}
