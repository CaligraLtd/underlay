import Testing
@testable import Underlay

@MainActor @Test func mountStatusCannotChangePathsOrPermissions() {
    let names = ["Data", "Docs"]
    #expect(ShareMounts.decode(["old", "mounted", "mounted"], nonce: "now", names: names) == nil)
    #expect(ShareMounts.decode(["now", "mounted"], nonce: "now", names: names) == nil)
    #expect(ShareMounts.decode(["now", "mounted", "/Users"], nonce: "now", names: names) == nil)
    #expect(ShareMounts.decode(["now", "rw", "missing"], nonce: "now", names: names) == nil)
    #expect(ShareMounts.decode(["now", "mounted", "mounted"], nonce: "now", names: ["A", "A"]) == nil)
    #expect(ShareMounts.decode(["now", "mounted", "missing"], nonce: "now", names: names)
        == ["Data": .mounted, "Docs": .missing])

    let mounts = ShareMounts()
    let started = SharedFolder(path: "/one/Data", name: "Data", readOnly: true)
    var edited = started
    edited.readOnly = false
    #expect(mounts.description(edited, booted: nil) == nil)
    #expect(mounts.description(edited, booted: [started]) == "Mount unconfirmed (read only at startup)")
    edited.path = "/two/Data"
    #expect(mounts.description(edited, booted: [started]) == "Added on next start")
}
