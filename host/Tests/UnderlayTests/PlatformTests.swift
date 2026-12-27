import Darwin
import Foundation
import Testing
@testable import Underlay

private final class PlatformFixture {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var resources: URL { dir.appendingPathComponent("Resources") }
    var cache: URL { dir.appendingPathComponent("platforms") }
    var disk: URL { dir.appendingPathComponent("disk.img") }
    var state: PlatformState { get throws { try PlatformState.read(dir) } }

    init() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        try Data("personal files".utf8).write(to: disk)
        try bundle("one")
    }

    deinit { try? FileManager.default.removeItem(at: dir) }

    func bundle(_ version: String) throws {
        let kernel = dir.appendingPathComponent("original")
        let bytes = Data("kernel \(version)".utf8)
        try bytes.write(to: kernel)
        var files: [String: String] = [:]
        for name in BootPlatform.files {
            let url = resources.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if name == "builder/Image.lzfse" {
                try ImagePack.pack(kernel, to: url)
            } else {
                try Data(version.utf8).write(to: url)
            }
            files[name] = try BootPlatform.digest(Data(contentsOf: url))
        }
        let manifest = BootPlatform.Manifest(schema: 1, architecture: "arm64", release: version,
                                             agent: BootPlatform.digest(bytes), kernel: BootPlatform.digest(bytes), files: files)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        try encoder.encode(manifest).write(to: resources.appendingPathComponent("platform.json"))
    }

    func boot() throws -> PlatformBoot { try PlatformBoot(folder: dir, cache: cache, resources: resources) }
}

@Test func existingDiskOnlyChangesAfterHealthyTrial() throws {
    let f = try PlatformFixture()
    let first = try f.boot()
    #expect(first.trial)
    #expect(throws: Error.self) { try f.boot() }
    let handle = try FileHandle(forWritingTo: first.disk)
    try handle.write(contentsOf: Data("updated".utf8))
    #expect(try String(contentsOf: f.disk, encoding: .utf8) == "personal files")
    try first.commit()
    try handle.write(contentsOf: Data(" after activation".utf8))
    try handle.close()
    #expect(try String(contentsOf: f.disk, encoding: .utf8) == "updated after activation")
    let snapshots = try FileManager.default.contentsOfDirectory(at: f.dir.appendingPathComponent("snapshots"), includingPropertiesForKeys: nil)
    let before = try #require(snapshots.first { $0.pathExtension == "img" })
    #expect(try String(contentsOf: before, encoding: .utf8) == "personal files")
    #expect(try !f.boot().trial)
}

@Test func updateRollbackAndPinKeepUsingMatchedArtifacts() throws {
    let f = try PlatformFixture()
    let first = try f.boot()
    try first.commit()
    try f.bundle("two")
    let second = try f.boot()
    try second.commit()
    var state = try f.state
    #expect(state.previous == first.platform.id)
    state.pinned = state.previous
    try state.save(f.dir)
    let rollback = try f.boot()
    #expect(try String(contentsOf: rollback.platform.unlock, encoding: .utf8) == "one")
    try rollback.commit()
    #expect(try f.state.previous == second.platform.id)
    #expect(try !f.boot().trial)
    try f.bundle("three")
    #expect(try f.boot().platform.id == first.platform.id)
}

@Test func interruptionBeforeAndAfterPublish() throws {
    let f = try PlatformFixture()
    let stable = try f.boot()
    try stable.commit()
    try f.bundle("two")
    var trial: PlatformBoot? = try f.boot()
    let failed = try #require(trial?.platform.id)
    trial = nil
    let fallback = try f.boot()
    #expect(fallback.platform.id == stable.platform.id)
    #expect(try f.state.failed == failed)
    var state = try f.state
    state.pinned = nil
    try state.save(f.dir)
    trial = try f.boot()
    let source = try #require(trial?.disk)
    #expect(rename(source.path, f.disk.path) == 0)
    trial = nil
    #expect(try !f.boot().trial)
    #expect(try f.state.active == failed)
    #expect(try f.state.previous == stable.platform.id)
}

@Test func damagedUnlockCannotReplaceWorkingPlatform() throws {
    let f = try PlatformFixture()
    let stable = try f.boot()
    try stable.commit()
    try f.bundle("two")
    try Data().write(to: f.resources.appendingPathComponent("builder/unlock.img"))
    let fallback = try f.boot()
    #expect(fallback.platform.id == stable.platform.id)
    #expect(!fallback.trial)
    try Data().write(to: stable.platform.image)
    #expect(throws: Error.self) { try f.boot() }
}

@Test func cancelledLegacyMigrationKeepsOriginalAndRetryable() throws {
    let f = try PlatformFixture()
    let trial = try f.boot()
    try trial.cancel()
    #expect(try f.state.active == nil)
    #expect(try String(contentsOf: f.disk, encoding: .utf8) == "personal files")
    #expect(try f.boot().trial)
}

@Test func unknownPlatformAndCorruptStateDoNotTouchLegacyDisk() throws {
    let f = try PlatformFixture()
    let path = f.resources.appendingPathComponent("platform.json")
    var json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: Any])
    json["schema"] = 99
    try JSONSerialization.data(withJSONObject: json).write(to: path)
    #expect(throws: Error.self) { try f.boot() }
    #expect(try f.state.pending == nil)
    try f.bundle("fixed")
    try Data("invalid".utf8).write(to: f.dir.appendingPathComponent("platform-state.json"))
    #expect(throws: Error.self) { try f.boot() }
    #expect(try String(contentsOf: f.disk, encoding: .utf8) == "personal files")
}

@Test func orphanedTrialIsPreservedBeforeAnotherAttempt() throws {
    let f = try PlatformFixture()
    try Data("orphan".utf8).write(to: f.dir.appendingPathComponent("platform-trial.img"))
    let boot = try f.boot()
    #expect(boot.trial)
    let snapshots = try FileManager.default.contentsOfDirectory(at: f.dir.appendingPathComponent("snapshots"), includingPropertiesForKeys: nil)
    let saved = try #require(snapshots.first { $0.pathExtension == "img" })
    #expect(try String(contentsOf: saved, encoding: .utf8) == "orphan")
    #expect(try String(contentsOf: boot.disk, encoding: .utf8) == "personal files")
}
