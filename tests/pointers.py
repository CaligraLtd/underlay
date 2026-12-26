"""Check actual Linux input state and cursor capabilities on a disposable guest."""
import struct


def check_pointers(conn, guest, frame):
    def send(device, kind, code, value):
        conn.sendall(frame(2, struct.pack("<IHHIHHI", device, kind, code, value, 0, 0, 0)))

    # Query the state after SYN_REPORT, without a desktop consuming any events.
    def check(x, y, pressed):
        guest(f"""python3 - <<'PY'
import fcntl, struct, time
from pathlib import Path
devices = {{(p / "device/name").read_text().strip(): "/dev/input/" + p.name
           for p in Path("/sys/class/input").glob("event*")}}
with open(devices["Underlay Trackpad Follows the Mac"], "rb") as pointer, \\
     open(devices["Underlay Mouse"], "rb") as raw, \\
     open(devices["Underlay Mouse Follows the Mac"], "rb") as mac:
    def button(dev):
        return bool(int.from_bytes(fcntl.ioctl(dev, 0x80604518, bytes(96)), "little") & (1 << 272))
    def axis(code):
        return struct.unpack("6i", fcntl.ioctl(pointer, 0x80184540 + code, bytes(24)))[0]
    for _ in range(100):
        state = (axis(0), axis(1), button(raw), button(mac))
        if state == ({x}, {y}, False, {pressed}):
            break
        time.sleep(.02)
    else:
        raise RuntimeError(state)
with open("/dev/dri/card0", "rb+") as drm:
    for cap in (8, 9):
        result = fcntl.ioctl(drm, 0xc010640c, struct.pack("QQ", cap, 0))
        assert struct.unpack("QQ", result)[1] == 128, "Expected 128-pixel DRM cursor plane"
PY""")

    send(1, 3, 0, 1234)
    send(2, 3, 1, 5678)
    send(0x42, 1, 272, 1)
    try:
        check(1234, 5678, True)
    finally:
        send(0x42, 1, 272, 0)
    send(2, 3, 0, 6789)
    check(6789, 5678, False)
    print("Cross-display pointer, independent Mac mouse and 128-pixel DRM cursor passed", flush=True)
