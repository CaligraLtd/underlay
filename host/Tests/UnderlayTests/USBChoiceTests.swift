import Foundation
import Testing
@testable import Underlay

@Test func usbCommandContainsOnlyTheSelectedIDAndQuotedPaths() throws {
    let choice = try #require(USBChoice("1234:abcd@12345678  Reader $(untrusted)"))
    #expect(choice.name == "Reader $(untrusted)")
    let command = choice.command(helper: URL(fileURLWithPath: "/Test's Mac/usb"), socket: URL(fileURLWithPath: "/tmp/vm"))
    #expect(command == "sudo '/Test'\\''s Mac/usb' attach --socket '/tmp/vm' 1234:abcd@12345678")
    #expect(USBChoice("1234:abcd@12345678;  Reader") == nil)
    #expect(USBChoice("1234:abcd  Reader") == nil)
}
