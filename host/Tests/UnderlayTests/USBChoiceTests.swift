import Foundation
import Testing
@testable import Underlay

@Test func usbCommandContainsOnlyTheSelectedIDAndQuotedPaths() throws {
    let choice = try #require(USBChoice("1234:abcd@12345678-0000000100001234  Reader $(untrusted)"))
    #expect(choice.name == "Reader $(untrusted)")
    let command = choice.command(helper: URL(fileURLWithPath: "/Test's Mac/usb"), socket: URL(fileURLWithPath: "/tmp/vm"), pid: 123)
    #expect(command == "sudo '/Test'\\''s Mac/usb' attach --socket '/tmp/vm' --pid 123 1234:abcd@12345678-0000000100001234")
    #expect(USBChoice("1234:abcd@12345678-0000000100001234;  Reader") == nil)
    #expect(USBChoice("1234:abcd@12345678  Reader") == nil)
    #expect(USBChoice("1234:abcd  Reader") == nil)
}

@Test func usbRefreshNeverRetargetsAReconnectedDevice() throws {
    let selected = try #require(USBChoice("1234:abcd@12345678-0000000100001234  Reader"))
    let replacement = try #require(USBChoice("1234:abcd@12345678-0000000100001235  Reader"))
    let identical = try #require(USBChoice("1234:abcd@12345679-0000000100001236  Reader"))
    #expect(selected.current(in: []) == nil)
    #expect(selected.current(in: [replacement, identical]) == nil)
    #expect(selected.current(in: [identical, selected])?.id == selected.id)
}
