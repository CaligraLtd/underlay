import Foundation
import Testing
@testable import Underlay

private let docs = SharedFolder(path: "/one/Data", name: "Data", readOnly: false)
private let read = SharedFolder(path: "/one/Data", name: "Data", readOnly: true)

@Test func busyDetachIsNeverReportedAsRevoked() throws {
    let queue = LiveShares([docs]) { _ in }
    queue.update([])
    let first = try #require(queue.pending)
    #expect(first.fields == [first.id, "Data", "off"])
    queue.receive([first.id, "other", "off", "ok"])
    #expect(queue.pending == first)
    queue.receive([first.id, "Data", "rw", "busy"])
    #expect(queue.canRetry("Data"))
    #expect(queue.effective == [docs])
    queue.retry("Data")
    let next = try #require(queue.pending)
    queue.receive([first.id, "Data", "off", "ok"])
    #expect(queue.effective == [docs])
    queue.receive([next.id, "Data", "off", "ok"])
    #expect(queue.effective.isEmpty)
    #expect(queue.messages.isEmpty)
}

@Test func rapidEditsApplyOnlyTheLastRequestedPermission() throws {
    let queue = LiveShares([docs]) { _ in }
    queue.update([read])
    let first = try #require(queue.pending)
    queue.update([docs])
    #expect(queue.pending == first)
    queue.receive([first.id, "Data", "ro", "ok"])
    let next = try #require(queue.pending)
    #expect(queue.effective == [read])
    #expect(next.mode == "rw")
    queue.receive([next.id, "Data", "rw", "ok"])
    #expect(queue.effective == [docs])
    #expect(queue.pending == nil)
}

@Test func lostAddReplyQueriesBeforeRemoving() throws {
    let queue = LiveShares([]) { _ in }
    queue.update([read])
    let add = try #require(queue.pending)
    #expect(add.fields == [add.id, "Data", "ro", "/one/Data"])
    queue.update([])
    queue.timeout(add.id)
    let query = try #require(queue.pending)
    #expect(query.fields == [query.id, "Data", "query"])
    queue.timeout(query.id)
    #expect(queue.unconfirmed == [read])
    #expect(queue.canRetry("Data"))
    queue.retry("Data")
    let current = try #require(queue.pending)
    queue.receive([current.id, "Data", "ro", "ok"])
    #expect(queue.effective == [read])
    #expect(queue.unconfirmed.isEmpty)
    #expect(queue.pending?.mode == "off")
}

@Test func reusingANameNeverRedirectsAnAttachedDevice() throws {
    let queue = LiveShares([docs]) { _ in }
    queue.update([SharedFolder(path: "/two/Data", name: "Data", readOnly: false)])
    let request = try #require(queue.pending)
    #expect(request.mode == "off")
    queue.receive([request.id, "Data", "off", "ok"])
    #expect(queue.effective.isEmpty)
    #expect(queue.pending == nil)
}

@Test func retryFailedMountEvenAfterThePermissionChangeSucceeded() throws {
    let queue = LiveShares([docs]) { _ in }
    queue.update([read])
    let pending = try #require(queue.pending)
    queue.receive([pending.id, "Data", "ro", "unmounted"])
    #expect(queue.effective == [read])
    #expect(queue.canRetry("Data"))
    queue.retry("Data")
    let retry = try #require(queue.pending)
    #expect(retry.mode == "ro")
    queue.receive([retry.id, "Data", "ro", "ok"])
    #expect(queue.pending == nil)
    #expect(queue.messages.isEmpty)
}
