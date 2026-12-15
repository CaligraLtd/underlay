"""Virtual connector checks. No Mac display, screenshot or compositor needed."""
import time


def preferred_mode(edid):
    """Preferred timing in libkrun's base EDID or DisplayID extension."""
    if len(edid) < 128 or sum(edid[:128]) % 256:
        raise ValueError("Missing or corrupt base EDID")
    if edid[126]:
        if len(edid) != 256 or sum(edid[128:]) % 256 or edid[128] != 0x70 or edid[133] != 3:
            raise ValueError("Missing or corrupt DisplayID timing")
        # Type I detailed timing stores every field minus one.
        d = edid[136:156]
        clock = int.from_bytes(d[:3], "little") + 1
        width, hblank, height, vblank = [int.from_bytes(d[i:i + 2], "little") + 1 for i in [4, 6, 12, 14]]
        hz = round(clock * 10000 / ((width + hblank) * (height + vblank)))
        return width, height, hz
    d = edid[54:72]
    width = d[2] + ((d[4] >> 4) << 8)
    height = d[5] + ((d[7] >> 4) << 8)
    htotal = width + d[3] + ((d[4] & 15) << 8)
    vtotal = height + d[6] + ((d[7] & 15) << 8)
    if not htotal or not vtotal:
        raise ValueError("Invalid detailed timing")
    hz = round(int.from_bytes(d[:2], "little") * 10000 / (htotal * vtotal))
    return width, height, hz


def check_hotplug(conn, guest, display):
    def read_modes():
        out = guest("""for n in 1 2; do
            set -- /sys/class/drm/card*-Virtual-$n
            echo detect > "$1/status"
            if grep -qx connected "$1/status"; then
                od -An -v -tx1 "$1/edid" | tr -d '[:space:]'
            else
                printf off
            fi
            echo
        done""").stdout
        return [None if line == "off" else preferred_mode(bytes.fromhex(line)) for line in out.splitlines()]

    def expect(*want):
        for _ in range(25):
            try:
                got = read_modes()
                if got == list(want):
                    print(f"Virtual connectors: {got}", flush=True)
                    return
            except ValueError as exc:
                got = str(exc)
            time.sleep(0.1)
        raise RuntimeError(f"Expected {want}, last DRM state {got}")

    # Same resolution, different refresh, then a pair with identical timings.
    a, b = (1280, 720, 120), (1600, 900, 60)
    slow, fast = (1280, 720, 60), (1600, 900, 120)
    expect(a, b)
    panel, external = (3024, 1964, 120), (3840, 2160, 60)
    conn.sendall(display(0, *panel) + display(1, *external))
    expect(panel, external)
    conn.sendall(display(0, *a) + display(1, *b))
    expect(a, b)
    conn.sendall(display(0, *slow) + display(1, *fast))
    expect(slow, fast)
    conn.sendall(display(0, *fast))
    expect(fast, fast)
    # A cable pull supersedes a pending resize, even after its timer fires.
    conn.sendall(display(1, *a))
    time.sleep(0.05)
    conn.sendall(display(1, *a, enabled=False))
    time.sleep(0.5)
    expect(fast, None)
    conn.sendall(display(0, *fast, enabled=False))
    expect(None, None)
    conn.sendall(display(1, *b))
    expect(None, b)
    conn.sendall(display(0, *a))
    expect(a, b)
