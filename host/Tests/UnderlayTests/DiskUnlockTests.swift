import Foundation
import LocalAuthentication
import Testing
@testable import Underlay

// No system keychain, authentication, UI, app defaults or guest required.
private final class UnlockFixture {
    let volume = UUID().uuidString.lowercased()
    var saved: Data? = Data(repeating: 42, count: 64)
    var pending: ((DiskUnlock.Authentication) -> Void)?
    var live = true
    var reads = 0
    var recovery: Data? = Data("a disk passphrase".utf8)
    var attempts: [Int] = []
    var wrong: [Bool] = []
    var answers: [Data?] = []

    func boot(firstKey: Data? = nil) -> DiskUnlock {
        DiskUnlock(volume: volume, firstKey: firstKey, hasKey: { self.saved != nil },
                   authenticate: { self.pending = $0 },
                   readKey: { self.reads += 1; return self.saved },
                   recover: { again, remaining in
                       self.attempts.append(remaining)
                       self.wrong.append(again)
                       return self.recovery
                   }, reply: { _, key in self.answers.append(key) })
    }

    func ask(_ session: DiskUnlock, _ attempt: Int) {
        session.ask(["42", "unlock", volume, String(attempt)]) { self.live }
    }

    func authenticate(_ result: DiskUnlock.Authentication) throws {
        let callback = try #require(pending)
        pending = nil
        callback(result)
    }
}

@Test func firstBootUsesFreshKeyOnlyOnce() throws {
    let fixture = UnlockFixture()
    let fresh = Data(repeating: 1, count: 64)
    let session = fixture.boot(firstKey: fresh)
    fixture.ask(session, 1)
    fixture.ask(session, 1)
    #expect(fixture.answers == [fresh])
    #expect(fixture.pending == nil)
    session.end()
    let next = fixture.boot()
    fixture.ask(next, 1)
    fixture.ask(next, 2)
    #expect(fixture.answers == [fresh])
    #expect(fixture.reads == 0)
    try fixture.authenticate(.approved)
    #expect(fixture.answers == [fresh, fixture.saved])
    #expect(fixture.reads == 1)
    // If cryptsetup rejects a stale key, allow recovery without blaming
    // the user for entering the wrong passphrase.
    fixture.ask(next, 2)
    #expect(fixture.answers == [fresh, fixture.saved, fixture.recovery])
    #expect(fixture.wrong == [false])
}

@Test func cancellationIsTerminal() throws {
    for cancelTouch in [true, false] {
        let fixture = UnlockFixture()
        fixture.recovery = nil
        let session = fixture.boot()
        fixture.ask(session, 1)
        try fixture.authenticate(cancelTouch ? .cancel : .recover)
        fixture.ask(session, 2)
        #expect(fixture.answers == [nil])
        #expect(fixture.attempts == (cancelTouch ? [] : [5]))
        #expect(fixture.reads == 0)
    }
}

@Test func unavailableCredentialsUseRecovery() throws {
    for mode in ["denied", "removed", "invalid"] {
        let fixture = UnlockFixture()
        let session = fixture.boot()
        fixture.ask(session, 1)
        fixture.saved = mode == "removed" ? nil : Data([1])
        try fixture.authenticate(mode == "denied" ? .recover : .approved)
        #expect(fixture.answers == [fixture.recovery])
        #expect(fixture.reads == (mode == "denied" ? 0 : 1))
    }
}

@Test func lateAuthenticationNeverUnlocksAnotherBoot() throws {
    for ended in [true, false] {
        let fixture = UnlockFixture()
        let old = fixture.boot()
        fixture.ask(old, 1)
        if ended { old.end() } else { fixture.live = false }
        try fixture.authenticate(.approved)
        #expect(fixture.reads == 0)
        #expect(fixture.answers.isEmpty)
        fixture.live = true
        let next = fixture.boot()
        fixture.ask(next, 1)
        #expect(fixture.answers.isEmpty)
        try fixture.authenticate(.approved)
        #expect(fixture.answers == [fixture.saved])
    }
}

@Test func onlyMatchingSequentialAttemptsAreAnswered() {
    let fixture = UnlockFixture()
    fixture.saved = nil
    let boot = fixture.boot()
    boot.ask(["1", "unlock", UUID().uuidString, "1"]) { true }
    boot.ask(["1", "encrypt", fixture.volume, "1"]) { true }
    boot.ask(["", "unlock", fixture.volume, "1"]) { true }
    boot.ask(["1", "unlock", fixture.volume, "1"]) { false }
    fixture.ask(boot, 2)
    #expect(fixture.answers.isEmpty)
    for i in 1...6 { fixture.ask(boot, i) }
    #expect(fixture.attempts == [5, 4, 3, 2, 1])
    #expect(fixture.wrong == [false, true, true, true, true])
    #expect(fixture.answers.count == 5)
}

@Test func lastEncryptedCopyOwnsTheSavedKey() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let volume = UUID().uuidString.lowercased()
    let fm = FileManager.default
    defer { try? fm.removeItem(at: directory) }
    for id in ["first", "copy", "other"] {
        let folder = directory.appendingPathComponent(id)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        var machine = Machine(id: id, name: id)
        machine.encryptedVolume = id == "other" ? UUID().uuidString : volume
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(machine).write(to: folder.appendingPathComponent("machine.json"))
        try Data().write(to: folder.appendingPathComponent("disk.img"))
    }
    var removed: [String] = []
    try Machines.remove("first", in: directory) { removed.append($0) }
    #expect(removed.isEmpty)
    try Machines.remove("copy", in: directory) { removed.append($0) }
    #expect(removed == [volume])
    let unknown = directory.appendingPathComponent("unknown")
    try fm.createDirectory(at: unknown, withIntermediateDirectories: true)
    try Data().write(to: unknown.appendingPathComponent("disk.img"))
    try Machines.remove("other", in: directory) { removed.append($0) }
    #expect(removed == [volume])
}

@Test func touchIdOutcomesDistinguishCancelFromRecovery() {
    typealias Auth = DiskUnlock.Authentication
    for code in [LAError.Code.userCancel, .appCancel, .systemCancel] {
        #expect(Auth.outcome(success: false, error: code) == .cancel)
    }
    for code in [LAError.Code.userFallback, .authenticationFailed, .biometryLockout, .biometryNotAvailable, .biometryNotEnrolled] {
        #expect(Auth.outcome(success: false, error: code) == .recover)
    }
    #expect(Auth.outcome(success: false, error: nil) == .recover)
    #expect(Auth.outcome(success: true, error: nil) == .approved)
}
