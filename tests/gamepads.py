"""Check the gamepad bridge against Linux evdev, no physical pad needed."""


def check_gamepads(conn, guest, bridge):
    def send(slot, *values):
        conn.sendall(bridge("gamepad-v1", str(slot), *map(str, values)))

    def check(count, buttons=False):
        guest(f"""python3 - <<'PY'
from pathlib import Path
import fcntl, struct, time
for attempt in range(60):
    pads = [p for p in Path('/sys/class/input').glob('event*')
            if (p / 'device/name').read_text().strip() == 'Underlay Gamepad']
    if len(pads) == {count} and all((Path('/dev/input') / p.name).exists() for p in pads):
        break
    time.sleep(.05)
else:
    raise RuntimeError(f'Expected {count} gamepads, got {{pads}}')
for pad in pads:
    with open('/dev/input/' + pad.name, 'rb', buffering=0) as f:
        # EVIOCGKEY and EVIOCGABS on the arm64 test guest.
        keys = int.from_bytes(fcntl.ioctl(f, 0x80604518, bytes(96)), 'little')
        pressed = sum(1 << k for k in (304, 305, 307, 308, 310, 311, 314, 315, 316, 317, 318))
        assert keys == (pressed if {buttons} else 0), keys
        for axis, value in [(0, -32767), (1, 32767), (3, 10), (4, -10),
                            (2, 255), (5, 120), (16, -1), (17, 1)]:
            actual = struct.unpack('6i', fcntl.ioctl(f, 0x80184540 + axis, bytes(24)))[0]
            assert actual == (value if {buttons} else 0), (axis, actual)
PY""")

    guest("test -c /dev/uinput")
    sample = (2047, -32767, 32767, 10, -10, 255, 120, -1, 1)
    send(4, *sample)
    send(0, 2048, *sample[1:])
    check(0)
    for slot in range(4):
        send(slot, *sample)
    check(4, True)
    for slot in range(4):
        send(slot, *([0] * 9))
    check(4)
    for slot in range(4):
        send(slot)
    check(0)
    send(2, *sample)
    check(1, True)
    send(2)
    check(0)
    print("Guest gamepad axes, buttons, focus release and hotplug passed", flush=True)
