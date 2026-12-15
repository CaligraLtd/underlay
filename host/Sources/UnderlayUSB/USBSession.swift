import Foundation

final class USBSession: @unchecked Sendable {
    private let socket: Int32
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var finish: (() -> Void)?

    init(socket: Int32, queue: DispatchQueue, finish: @escaping () -> Void) {
        self.socket = socket
        self.queue = queue
        self.finish = finish
    }

    static func matches(_ fd: Int32, owner: uid_t, pid: pid_t) -> Bool {
        var uid: uid_t = 0
        var gid: gid_t = 0
        var peer: pid_t = 0
        var size = socklen_t(MemoryLayout.size(ofValue: peer))
        return getpeereid(fd, &uid, &gid) == 0 && uid == owner &&
            getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &peer, &size) == 0 && peer == pid
    }

    // Unplug, a signal and guest disconnect can race. Wake any blocked
    // socket I/O immediately, then release the device on its own queue.
    func stop() {
        let cleanup = lock.withLock {
            defer { finish = nil }
            return finish
        }
        guard let cleanup else { return }
        shutdown(socket, SHUT_RDWR)
        queue.async { cleanup() }
    }
}
