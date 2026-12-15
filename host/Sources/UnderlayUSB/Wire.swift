// Adapted from ratchethq/underlay 475bbc57 (Michael Kuehl), GPL-3.0-only.
// USB/IP as the guest's kernel speaks it once a device is attached
// (drivers/usb/usbip, usbip_common.h): each request and each answer is a
// header of 48 bytes, big-endian, and then the transfer's bytes when there
// are any in that direction.
import Foundation

enum Wire {
    static let headerLength = 48

    static let submit: UInt32 = 1
    static let unlink: UInt32 = 2
    static let submitted: UInt32 = 3
    static let unlinked: UInt32 = 4

    /// Linux's error numbers, which is what a status is: zero or minus one
    /// of these.
    enum Errno: Int32 {
        case noEntry = 2, noDevice = 19, invalid = 22, stalled = 32, notImplemented = 38
        case protocolError = 71, overflow = 75, reset = 104, timedOut = 110
    }

    /// One transfer the guest asks for.
    struct Submit {
        var sequence: UInt32
        /// The endpoint's number, without its direction.
        var endpoint: UInt8
        var isIn: Bool
        var length: Int
        /// How many packets an isochronous transfer has; none for the others.
        var packets: Int
        var setup: [UInt8]
        /// What goes to the device.
        var payload: Data
    }

    enum Request {
        case submit(Submit)
        /// Take back the transfer with this sequence number.
        case unlink(sequence: UInt32, target: UInt32)
    }

    static func word(_ bytes: [UInt8], _ at: Int) -> UInt32 {
        UInt32(bytes[at]) << 24 | UInt32(bytes[at + 1]) << 16 | UInt32(bytes[at + 2]) << 8 | UInt32(bytes[at + 3])
    }

    /// Reads the next request, or nil when the guest has let go of the
    /// device (or sent what is no request).
    static func read(from fd: Int32) -> Request? {
        guard let h = readExactly(fd, headerLength) else { return nil }
        let sequence = word(h, 4)
        switch word(h, 0) {
        case submit:
            let isIn = word(h, 12) == 1
            let length = Int(word(h, 24))
            let count = word(h, 32)
            // Not isochronous: the kernel writes -1, or 0 from before it did.
            let packets = count == 0xffff_ffff ? 0 : Int(count)
            guard word(h, 12) <= 1, word(h, 16) <= 15, length <= 4 << 20, packets <= 1024 else { return nil }
            if word(h, 16) == 0 {
                let setupLength = Int(h[46]) | Int(h[47]) << 8
                guard setupLength == length, packets == 0,
                      length == 0 || (h[40] & 0x80 != 0) == isIn else { return nil }
            }
            var payload = Data()
            if !isIn, length > 0 {
                guard let bytes = readExactly(fd, length) else { return nil }
                payload = Data(bytes)
            }
            // Each packet's place in the buffer follows, 16 bytes a packet.
            if packets > 0, readExactly(fd, packets * 16) == nil { return nil }
            return .submit(Submit(sequence: sequence, endpoint: UInt8(word(h, 16) & 0x0f), isIn: isIn, length: length,
                                  packets: packets, setup: Array(h[40..<48]), payload: payload))
        case unlink:
            return .unlink(sequence: sequence, target: word(h, 20))
        default:
            return nil
        }
    }

    private static func answer(_ command: UInt32, _ sequence: UInt32, status: Int32, length: Int) -> Data {
        var b = [UInt8](repeating: 0, count: headerLength)
        func put(_ value: UInt32, _ at: Int) {
            b[at] = UInt8(value >> 24); b[at + 1] = UInt8(value >> 16 & 0xff)
            b[at + 2] = UInt8(value >> 8 & 0xff); b[at + 3] = UInt8(value & 0xff)
        }
        put(command, 0)
        put(sequence, 4)
        put(UInt32(bitPattern: status), 20)
        put(UInt32(length), 24)
        return Data(b)
    }

    /// The answer to a transfer: its status, and what came from the device.
    static func submitted(_ sequence: UInt32, status: Int32, received: Data = Data(), sent: Int = 0) -> Data {
        answer(submitted, sequence, status: status, length: received.isEmpty ? sent : received.count) + received
    }

    static func unlinked(_ sequence: UInt32, status: Int32) -> Data {
        answer(unlinked, sequence, status: status, length: 0)
    }

    static func readExactly(_ fd: Int32, _ count: Int) -> [UInt8]? {
        var bytes = [UInt8](repeating: 0, count: count)
        var done = 0
        while done < count {
            let n = bytes.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress! + done, count - done) }
            if n < 0, errno == EINTR { continue }
            if n <= 0 { return nil }
            done += n
        }
        return bytes
    }

    static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            var done = 0
            while done < raw.count {
                let n = Darwin.write(fd, raw.baseAddress! + done, raw.count - done)
                if n < 0, errno == EINTR { continue }
                if n <= 0 { return false }
                done += n
            }
            return true
        }
    }
}
