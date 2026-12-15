import Foundation
import Testing
@testable import Underlay

private func withCommand(_ run: (TerminalCommand) throws -> Void) throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    try run(TerminalCommand(executable: URL(fileURLWithPath: "/usr/bin/true"), link: dir.appendingPathComponent("underlay")))
}

@Test func terminalCommandCanBeInstalledTwice() throws {
    try withCommand { command in
        #expect(command.status == .available)
        #expect(command.install() == nil)
        #expect(command.status == .installed)
        #expect(command.install() == nil)
        let target = try FileManager.default.destinationOfSymbolicLink(atPath: command.link.path)
        #expect(target == command.executable.path)
    }
}

@Test func terminalCommandPreservesExistingFilesAndDanglingLinks() throws {
    try withCommand { command in
        try "keep".write(to: command.link, atomically: true, encoding: .utf8)
        #expect(command.status == .occupied)
        #expect(command.install() != nil)
        let contents = try String(contentsOf: command.link, encoding: .utf8)
        #expect(contents == "keep")
        let fm = FileManager.default
        try fm.removeItem(at: command.link)
        try fm.createSymbolicLink(atPath: command.link.path, withDestinationPath: "elsewhere")
        #expect(command.status == .occupied)
        #expect(command.install() != nil)
        let other = try fm.destinationOfSymbolicLink(atPath: command.link.path)
        #expect(other == "elsewhere")
    }
}

@Test func terminalOfferIsOnlyForAnUnoccupiedPathDuringFirstMachineSetup() {
    var setup = LibraryModel.Setup(machine: "linux", source: "Arch", desktop: .plasma, imported: false)
    #expect(setup.offersTerminal(machineCount: 1, status: .available))
    #expect(!setup.offersTerminal(machineCount: 1, status: .installed))
    #expect(!setup.offersTerminal(machineCount: 1, status: .occupied))
    #expect(!setup.offersTerminal(machineCount: 2, status: .available))
    setup.phase = .firstBoot
    setup.boot = .installing
    #expect(setup.offersTerminal(machineCount: 1, status: .available))
    setup.boot = .interrupted
    #expect(!setup.offersTerminal(machineCount: 1, status: .available))
    setup.phase = .failed("download")
    #expect(!setup.offersTerminal(machineCount: 1, status: .available))
    setup.phase = .cancelling
    #expect(!setup.offersTerminal(machineCount: 1, status: .available))
}
