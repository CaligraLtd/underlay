import Foundation
import Testing
@testable import Underlay

@Test func diagnosticReportOmitsFreeFormGuestContent() {
    var machine = Machine(id: "secret-id", name: "secret-name", distro: "debian",
                          system: "secret-host", desktop: "plasma", kernelArguments: "secret-root",
                          encryptedVolume: "secret-uuid", mesa: "26.1.6")
    let normal = Diagnostics.guest(machine)
    #expect(normal.contains("Debian") && normal.contains("KDE Plasma") && normal.contains("26.1.6"))
    #expect(!normal.contains("secret"))
    machine.distro = "secret-distro"
    machine.desktop = "secret-desktop"
    machine.mesa = "26.1.6\nsecret"
    #expect(!Diagnostics.guest(machine).contains("secret"))
}

@Test func diagnosticReportOnlyCountsKnownErrorsInTail() throws {
    let log = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: log) }
    #expect(Diagnostics.failures(in: log) == ["VM log unavailable"])
    var data = Data("VK_ERROR_DEVICE_LOST\n".utf8)
    data.append(Data(repeating: 0xff, count: 512 * 1024))
    data.append(Data("""
    \n/home/private-name: Metal copy failed
    Metal copy failed 0xDEADBEEF
    kk: render pipeline compilation failed at first use
    """.utf8))
    try data.write(to: log)
    #expect(Diagnostics.failures(in: log) == ["Pipeline compilation  1", "Metal copy  2"])
}

@Test @MainActor func diagnosticReportUsesMeasuredFrames() {
    let meter = Stutter.Meter(scanout: 0)
    let mode = ScreenMode(width: 1920, height: 1080, hz: 60, widthMM: 301, heightMM: 196)
    #expect(Diagnostics.display(mode, meter, dropped: 0).count == 3)
    for i in 1...20 {
        let n = UInt64(i)
        let at = n * 100_000_000
        let times = Stutter.Times(released: 0, why: 0, flush: at - n * 1_000_000, received: at, applied: at)
        meter.frame(vsync: at, period: 16_666_667, seq: n, history: [(n, times)])
    }
    let report = Diagnostics.display(mode, meter, dropped: 3).joined(separator: "\n")
    #expect(report.contains("Surface drops  3"))
    #expect(report.contains("Transport 19.00"))
    #expect(report.contains("1920 × 1080 at 60 Hz"))
}
