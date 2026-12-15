// The control socket: the app listens, underlayd connects once per boot.
import Foundation

final class Control {
    let path: String
    private var listenFD: Int32 = -1
    private var fd: Int32 = -1
    private let lock = NSLock()
    // Serialise frames separately so a stuck writer cannot exclude stop.
    private let writer = NSLock()
    private var stopping = false

    private static var boots = 0

    init() throws {
        // One path per boot: the previous socket's deinit unlinks its own.
        Control.boots += 1
        path = (NSTemporaryDirectory() as NSString).appendingPathComponent("underlay-\(getpid())-\(Control.boots).sock")
        unlink(path)
        listenFD = socket(AF_UNIX, SOCK_STREAM, 0)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else {
            throw NSError(domain: "Underlay", code: 1, userInfo: [NSLocalizedDescriptionKey: "socket path too long: \(path)"])
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listenFD, $0, len) == 0 && listen(listenFD, 1) == 0 }
        }
        if !ok {
            throw NSError(domain: "Underlay", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "listening on \(path): \(String(cString: strerror(errno)))"])
        }
    }

    deinit { unlink(path) }

    /// Accepts underlayd and reads until it goes away, on a thread of its own.
    /// `onOpen` runs on the main queue once underlayd is connected; `onFrame`
    /// gets each frame underlayd sends (kind and payload) on the reading
    /// thread.
    func serve(onOpen: @escaping () -> Void = {}, onFrame: @escaping (UInt16, Data) -> Void = { _, _ in },
               onClose: @escaping () -> Void) {
        Thread.detachNewThread { [self] in
            let c = accept(listenFD, nil, nil)
            close(listenFD)
            unlink(path)
            guard c >= 0 else { onClose(); return }
            var one: Int32 = 1
            setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            lock.lock()
            fd = c
            writeFrame(Proto.hello(), to: c, waitForSpace: false)
            if stopping {
                writeFrame(Proto.stop(), to: c, waitForSpace: false)
            } else {
                DispatchQueue.main.async(execute: onOpen)
            }
            lock.unlock()
            var buf = [UInt8](repeating: 0, count: 64 * 1024)
            var pending = Data()
            while true {
                let n = read(c, &buf, buf.count)
                if n <= 0 { break }
                pending.append(contentsOf: buf[0..<n])
                var at = pending.startIndex
                while pending.endIndex - at >= Proto.headerLength {
                    let h = [UInt8](pending[at..<at + Proto.headerLength])
                    let len = Int(h[0]) | Int(h[1]) << 8 | Int(h[2]) << 16 | Int(h[3]) << 24
                    let kind = UInt16(h[4]) | UInt16(h[5]) << 8
                    guard len <= Proto.maxPayload else { at = pending.endIndex; break }
                    guard pending.endIndex - at >= Proto.headerLength + len else { break }
                    let start = at + Proto.headerLength
                    onFrame(kind, pending.subdata(in: start..<start + len))
                    at = start + len
                }
                pending.removeSubrange(pending.startIndex..<at)
            }
            lock.lock()
            fd = -1
            shutdown(c, SHUT_RDWR)
            lock.unlock()
            // Don't recycle a descriptor still borrowed by a writer.
            writer.lock()
            close(c)
            writer.unlock()
            onClose()
        }
    }

    /// Remember a stop before accept. Once sent, the daemon no longer
    /// reads this socket, so no more frames may compete for buffer space.
    func requestStop() {
        lock.lock()
        defer { lock.unlock() }
        guard !stopping else { return }
        stopping = true
        guard fd >= 0 else { return }
        if writer.try() {
            writeFrame(Proto.stop(), to: fd, waitForSpace: false)
            writer.unlock()
        } else {
            // An in-flight frame cannot be interrupted with a Stop.
            // EOF has the same meaning and releases the blocked writer.
            shutdown(fd, SHUT_WR)
        }
    }

    func send(_ data: Data) {
        writer.lock()
        defer { writer.unlock() }
        lock.lock()
        let current = stopping ? -1 : fd
        lock.unlock()
        if current >= 0 { writeFrame(data, to: current) }
    }

    private func writeFrame(_ data: Data, to socket: Int32, waitForSpace: Bool = true) {
        data.withUnsafeBytes { raw in
            var off = 0
            while off < raw.count {
                let n = Darwin.send(socket, raw.baseAddress! + off, raw.count - off, MSG_DONTWAIT)
                if n < 0 && errno == EINTR { continue }
                if n < 0 && errno == EAGAIN && waitForSpace {
                    // A blocking send can sleep across shutdown on Darwin.
                    // Retry while the connection is still wanted.
                    var p = pollfd(fd: socket, events: Int16(POLLOUT), revents: 0)
                    _ = poll(&p, 1, 100)
                    lock.lock()
                    let active = !stopping && fd == socket
                    lock.unlock()
                    if active { continue }
                }
                if n <= 0 {
                    // A partial frame cannot be followed by another one.
                    // EOF asks underlayd for an orderly shutdown.
                    shutdown(socket, SHUT_WR)
                    return
                }
                off += n
            }
        }
    }
}
