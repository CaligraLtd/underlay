"""Observe the test marker without mixing guest and host clocks."""
import ctypes as c
from pathlib import Path
import random
import shlex
import struct
import time
import zlib

io = c.CDLL('/System/Library/Frameworks/IOSurface.framework/IOSurface')
cf = c.CDLL('/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation')
io.IOSurfaceLookupFromMachPort.restype = c.c_void_p
io.IOSurfaceGetBaseAddress.restype = c.c_void_p
for prop in (io.IOSurfaceGetWidth, io.IOSurfaceGetHeight, io.IOSurfaceGetBytesPerRow):
    prop.restype = c.c_size_t


class Reader:
    def __init__(self, motion=False, app=None):
        self.app = app
        self.motion = motion
        self.ring = []

    def reset(self, message=None):
        for surface in self.ring:
            cf.CFRelease(surface)
        self.ring.clear()
        if message is not None:
            count, = struct.unpack_from('<I', message, 24)
            if count != 4:
                raise ValueError(f'Unexpected surface count {count}')
            for i in range(count):
                port, = struct.unpack_from('<I', message, 28 + i * 12)
                surface = c.c_void_p(io.IOSurfaceLookupFromMachPort(port))
                if not surface:
                    raise RuntimeError('Missing surface')
                self.ring.append(surface)

    def sample(self, index):
        surface = self.ring[index]
        if io.IOSurfaceLock(surface, 1, None):
            raise RuntimeError('Cannot read surface')
        try:
            if self.app == 'editor':
                h, w = io.IOSurfaceGetHeight(surface), io.IOSurfaceGetWidth(surface)
                stride = io.IOSurfaceGetBytesPerRow(surface)
                base = io.IOSurfaceGetBaseAddress(surface)
                checksum = 0
                for y in range(h * 4 // 10, h * 6 // 10, 7):
                    checksum = zlib.crc32(c.string_at(base + y * stride + w, w), checksum)
                return checksum
            offset = (io.IOSurfaceGetHeight(surface) // 2 * io.IOSurfaceGetBytesPerRow(surface)
                      + io.IOSurfaceGetWidth(surface) // 2 * 4 - 20 * 4)
            b, g, r = c.string_at(io.IOSurfaceGetBaseAddress(surface) + offset, 3)
            if self.app == 'browser':
                if b > 220 and r > 220 and g < 30:
                    return 'ready'
                if b > 220 and g > 220 and r < 30:
                    return 'done'
            if self.motion:
                return round(g / 17) if max(b, g, r) - min(b, g, r) < 10 else None
            if b > 200 and max(g, r) < 60:
                return 'blue'
            if g > 200 and max(b, r) < 60:
                return 'green'
        finally:
            io.IOSurfaceUnlock(surface, 1, None)
        return None


def measure(guest, wayland, conn, rows, packet, now, out):
    def send(device, *events):
        report = struct.pack('<I', device)
        for event in (*events, (0, 0, 0)):
            report += struct.pack('<HHi', *event)
        conn.sendall(packet(2, report))

    def wait(start, color, seconds=2):
        until = time.monotonic() + seconds
        while time.monotonic() < until:
            if len(rows) > start:
                row = rows[start]
                start += 1
                if row[0] == 'vsync' and row[5] == color:
                    return
            else:
                time.sleep(.001)
        raise TimeoutError(f'No {color} marker after {rows[start-1]}')

    script = Path(__file__).with_name('marker.py').read_text()
    user = 'runuser -u "$(id -nu 1000)" -- env XDG_RUNTIME_DIR=/run/user/1000 '
    log = guest(user + 'mktemp /run/user/1000/draw.XXXXXXXX').stdout.strip()
    start = len(rows)
    guest(user + f'systemd-run --user --quiet --collect --setenv=WAYLAND_DISPLAY={wayland} '
          f'--setenv=GDK_BACKEND=wayland python3 -c {shlex.quote(script)} {shlex.quote(log)}')
    # Keep the software pointer off the test patch.
    send(1, (3, 0, 10000), (3, 1, 10000))
    wait(start, 'blue', 10)
    time.sleep(1)
    rng = random.Random(37)
    color = 'blue'
    for i in range(84):
        for kind in ('key', 'click', 'wheel'):
            time.sleep(rng.uniform(.041, .081))
            color = 'green' if color == 'blue' else 'blue'
            start = len(rows)
            rows.append(['action', now(), kind, i, color])
            if kind == 'wheel':
                send(1, (2, 11, 120))
            else:
                device, code = (0, 57) if kind == 'key' else (1, 272)
                send(device, (1, code, 1))
                send(device, (1, code, 0))
            wait(start, color)
    (out / 'draw.txt').write_text(guest(user + 'cat ' + shlex.quote(log)).stdout)
