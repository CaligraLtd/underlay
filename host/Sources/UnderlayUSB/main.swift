// Adapted from ratchethq/underlay 475bbc57 (Michael Kuehl), GPL-3.0-only.
// underlay-usb: gives the running Linux machine one of the Mac's USB
// devices, until the program ends or the device is unplugged.
//
//   underlay-usb list
//   sudo underlay-usb attach --socket PATH VENDOR:PRODUCT@LOCATION
//
// The guest's kernel has a virtual USB host controller (vhci_hcd), and the
// device reaches it as USB/IP over the socket underlayd made with --usb
// (see underlay_proto::usb). Root, because macOS has drivers of its own on
// most devices and only root may take a device from them (Device.swift).
import Foundation

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("underlay-usb: \(message)\n".utf8))
    exit(1)
}

func say(_ message: String) {
    FileHandle.standardError.write(Data("underlay-usb: \(message)\n".utf8))
}

func hex(_ value: Int, _ digits: Int) -> String {
    let text = String(value, radix: 16)
    return String(repeating: "0", count: max(0, digits - text.count)) + text
}

func usage() -> Never {
    print("""
    usage: underlay-usb list
           sudo underlay-usb attach --socket PATH VENDOR:PRODUCT@LOCATION

    list shows the Mac's USB devices. attach gives one to the running Linux
    machine until the program is stopped (Control-C) or the device is
    unplugged. Copy the command for this session from Sharing.
    """)
    exit(2)
}

func connect(to path: String, owner: uid_t) -> Int32 {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let capacity = MemoryLayout.size(ofValue: address.sun_path)
    guard path.utf8.count < capacity else { fail("\(path): too long for a socket's path") }
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
    let length = socklen_t(MemoryLayout<sockaddr_un>.size)
    let result = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, length) } }
    guard result == 0 else { fail("\(path): \(String(cString: strerror(errno))). Is the machine running, and started with --usb?") }
    var uid: uid_t = 0
    var gid: gid_t = 0
    guard getpeereid(fd, &uid, &gid) == 0, uid == owner else {
        fail("The socket does not belong to the user running sudo.")
    }
    var timeout = timeval(tv_sec: 8, tv_usec: 0)
    for option in [SO_RCVTIMEO, SO_SNDTIMEO] {
        guard setsockopt(fd, SOL_SOCKET, option, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout))) == 0 else {
            fail("Cannot configure the USB connection.")
        }
    }
    return fd
}

var arguments = Array(CommandLine.arguments.dropFirst())
guard let verb = arguments.first else { usage() }
arguments.removeFirst()

func identifier(_ d: Found) -> String {
    "\(hex(d.vendor, 4)):\(hex(d.product, 4))@\(hex(Int(d.location), 8))"
}

switch verb {
case "list":
    for d in Found.all() {
        print("\(identifier(d))  \(d.name)")
    }
case "attach":
    guard arguments.count == 3, arguments[0] == "--socket" else { usage() }
    let path = arguments[1]
    let matches = Found.all().filter { identifier($0) == arguments[2].lowercased() }
    guard matches.count == 1, let found = matches.first else { fail("Select one external device from underlay-usb list.") }
    guard getuid() == 0, let uid = uid_t(ProcessInfo.processInfo.environment["SUDO_UID"] ?? ""),
          uid != 0, let user = getpwuid(uid) else { fail("Run attach with sudo from your Mac account.") }
    let gid = user.pointee.pw_gid
    let login = String(cString: user.pointee.pw_name)
    signal(SIGPIPE, SIG_IGN)
    let fd = connect(to: path, owner: uid)
    var offer = [UInt8]("ULU1".utf8)
    for value in [found.linuxSpeed, UInt32(1) << 16 | 1] {
        offer += [UInt8(value >> 24), UInt8(value >> 16 & 0xff), UInt8(value >> 8 & 0xff), UInt8(value & 0xff)]
    }
    guard Wire.writeAll(fd, Data(offer)), let answer = Wire.readExactly(fd, 1) else {
        fail("the machine's agent did not answer: is it one that knows USB devices?")
    }
    guard answer[0] == 0 else { fail("Linux would not take the device: no free port, or no vhci_hcd in its kernel") }
    // Linux must acknowledge before handing the stream to vhci. If the
    // kernel refuses that handoff, the agent sends REFUSED and closes.
    // Wait for the first USB/IP command before taking the device. Leave
    // the command in the socket for parsing after dropping privileges.
    var first: UInt8 = 0xff
    guard recv(fd, &first, 1, MSG_PEEK) == 1, first == 0 else {
        fail("Linux did not start USB enumeration. Check the guest agent log.")
    }
    var blocking = timeval()
    guard setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &blocking, socklen_t(MemoryLayout.size(ofValue: blocking))) == 0 else {
        fail("Cannot configure the USB connection.")
    }
    let queue = DispatchQueue(label: "underlay-usb.device")
    let device: Device
    do {
        device = try Device(found, queue: queue) {
            say("\(found.name) was unplugged")
            exit(0)
        }
    } catch {
        fail("\(found.name): \(error.localizedDescription)")
    }
    // Retain the already-open device handle only. Process USB/IP requests
    // under the invoking account, including its supplementary groups.
    guard initgroups(login, Int32(bitPattern: gid)) == 0, setgid(gid) == 0, setuid(uid) == 0, getuid() == uid, geteuid() == uid else {
        fail("Cannot drop administrator privileges.")
    }
    say("Connecting \(found.name) to Linux. Press Control-C to release it.")

    // Either way out gives the device back to macOS.
    signal(SIGINT, SIG_IGN)
    signal(SIGTERM, SIG_IGN)
    let stop: () -> Void = {
        // Wake a blocked read or write, even if the guest stopped responding.
        shutdown(fd, SHUT_RDWR)
        queue.async {
            device.close()
            exit(0)
        }
    }
    let sources = [SIGINT, SIGTERM].map { number -> DispatchSourceSignal in
        let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
        source.setEventHandler(handler: stop)
        source.resume()
        return source
    }
    let server = Server(socket: fd, device: device, queue: queue)
    Thread.detachNewThread {
        server.run()
        say("Linux let go of \(found.name)")
        stop()
    }
    withExtendedLifetime(sources) { dispatchMain() }
default:
    usage()
}
