"""Simulate a vendor-specific USB device with no driver, hardware or privileges."""
import socket
import struct
import time


# USB 2.0, 64 byte EP0, a single configuration with one vendor interface.
DEVICE = bytes.fromhex("12 01 00 02 00 00 00 40 55 f0 4c 55 00 01 00 00 00 01")
CONFIG = bytes.fromhex("09 02 12 00 01 01 00 80 01 09 04 00 00 00 ff 00 00 00")
STATUS = "/sys/devices/platform/vhci_hcd.0/status"


def receive(conn, length):
    data = b""
    while len(data) < length:
        chunk = conn.recv(length - len(data))
        if not chunk:
            raise RuntimeError(f"USB stream ended after {len(data)} of {length} bytes")
        data += chunk
    return data


def enumerate_device(conn):
    deadline = time.monotonic() + 10
    while time.monotonic() < deadline:
        header = receive(conn, 48)
        cmd, seq, _, direction, endpoint, _, length = struct.unpack_from(">7I", header)
        if cmd != 1 or endpoint or length > 65535:
            raise RuntimeError(f"Unexpected USB/IP transfer {header.hex()}")
        request_type, request, value, _, size = struct.unpack_from("<BBHHH", header, 40)
        if length != size:
            raise RuntimeError(f"Unexpected setup length {header.hex()}")
        if not direction and length:
            receive(conn, length)
        # A stall for unimplemented requests is valid USB behavior.
        payload, status = b"", -32
        if request_type == 0x80 and request == 6 and value >> 8 in (1, 2):
            payload = (DEVICE if value >> 8 == 1 else CONFIG)[:size]
            status = 0
        if request_type == 0 and request in (5, 9):
            status = 0
        conn.sendall(struct.pack(">II12xiI20x", 3, seq, status, len(payload)) + payload)
        if request_type == 0 and request == 9 and value == 1:
            return
    raise TimeoutError("Linux did not select the test device configuration")


def check_usb(work, guest):
    # The disposable guest starts without any USB/IP devices.
    empty = f"""awk '($1=="hs" || $1=="ss") {{n++; if ($3 != 4) bad=1}} END {{exit (!n || bad)}}' {STATUS}"""
    guest(empty)
    connected = """
        for d in /sys/bus/usb/devices/*; do
            test -f "$d/idVendor" || continue
            test "$(cat "$d/idVendor")" = f055 || continue
            test "$(cat "$d/idProduct")" = 554c || continue
            test "$(cat "$d/bConfigurationValue")" = 1 && exit 0
        done
        exit 1
    """
    for cycle in range(2):
        with socket.socket(socket.AF_UNIX) as conn:
            conn.settimeout(8)
            conn.connect(str(work / "usb.sock"))
            conn.sendall(struct.pack(">4sII", b"ULU1", 3, 0x10001))
            if receive(conn, 1) != b"\0":
                raise RuntimeError("The guest refused the simulated USB device")
            enumerate_device(conn)
            guest(connected)
        # Closing the stream must return the VHCI port before the next attach.
        guest(f'for i in $(seq 1 50); do if {empty}; then exit 0; fi; sleep 0.1; done; cat {STATUS}; exit 1')
        print(f"Virtual USB enumeration and release passed ({cycle + 1}/2)", flush=True)
