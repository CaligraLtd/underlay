import Foundation
import Testing
@testable import underlay_usb

private func decode(_ header: [UInt8]) -> Wire.Request? {
    let pipe = Pipe()
    pipe.fileHandleForWriting.write(Data(header))
    pipe.fileHandleForWriting.closeFile()
    return Wire.read(from: pipe.fileHandleForReading.fileDescriptor)
}

@Test func controlRequiresMatchingLengthAndDirection() {
    var header = [UInt8](repeating: 0, count: Wire.headerLength)
    header[3] = 1
    header[15] = 1
    header[27] = 8
    header[40] = 0x80
    header[46] = 8
    #expect(decode(header) != nil)
    header[46] = 9
    #expect(decode(header) == nil)
    header[46] = 8
    header[40] = 0
    #expect(decode(header) == nil)
}

@Test func invalidUSBTransfersAreRejected() {
    var header = [UInt8](repeating: 0, count: Wire.headerLength)
    header[3] = 1
    header[15] = 1
    header[19] = 16
    #expect(decode(header) == nil)
    header[19] = 1
    header[24] = 1
    #expect(decode(header) == nil)
    header[24] = 0
    header[27] = 8
    header[15] = 0
    #expect(decode(header) == nil)
}

@Test func xhciSpeedIdsMatchLinuxDeviceSpeeds() {
    #expect((0...7).map { Found.linuxSpeed(for: $0) } == [nil, 2, 1, 3, 5, 6, 6, nil])
}
