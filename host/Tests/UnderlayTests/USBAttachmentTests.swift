import Foundation
import Testing
@testable import Underlay

private let id = "1234:abcd@12345678-0000000100001234"
private let helper = "/Jon's Apps/Underlay.app/Contents/Helpers/underlay-usb"
private let boot = USBAttachments.Boot(socket: "/tmp/with space/usb-this-boot", pid: 42)

@Test @MainActor func usbMenuIgnoresStaleBootBeforeDiscovery() async {
    let app = App(options: Options())
    let attachments = USBAttachments()
    if let choice = USBChoice("\(id) Reader"[...]) {
        await attachments.copyCommand(choice, in: boot, app: app)
        #expect(!attachments.busy)
    }
    await attachments.detach(in: boot, app: app)
    #expect(!attachments.busy)
}

@Test func usbMenuMatchesOnlyTheDroppedHelperForThisBoot() {
    let args = "attach --socket \(boot.socket) --pid \(boot.pid) \(id)"
    func match(_ line: String) -> (String, pid_t)? {
        USBAttachments.attachment(line[...], uid: 501, helper: helper, boot: boot)
    }
    let actual = match("  501   100 \(helper) \(args)")
    #expect(actual?.0 == id)
    #expect(actual?.1 == 100)
    #expect(match("0 100 \(helper) \(args)") == nil)
    #expect(match("502 100 \(helper) \(args)") == nil)
    #expect(match("501 0 \(helper) \(args)") == nil)
    #expect(match("501 100 /usr/bin/sudo \(helper) \(args)") == nil)
    #expect(match("501 100 /bin/launchctl asuser 501 \(helper) \(args)") == nil)
    #expect(match("501 100 \(helper) \(args) trailing") == nil)
    #expect(match("501 100 \(helper) attach --socket \(boot.socket) --pid 43 \(id)") == nil)
    #expect(match("501 100 \(helper) attach --socket \(boot.socket)-old --pid 42 \(id)") == nil)
    #expect(match("501 100 \(helper) attach --socket \(boot.socket) --pid 42 1234:abcd@12345678") == nil)
}
