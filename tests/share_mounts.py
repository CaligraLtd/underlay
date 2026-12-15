"""Check the real guest's shared-folder status and retry path."""


def check_mounts(conn, guest, bridge, reply):
    def expect(action, nonce, read_state):
        conn.sendall(bridge("shares-v1", nonce, action, "read", "write", "other"))
        result = reply(conn, "shares-v1", nonce).split("\0")
        expected = [read_state, "mounted", "absent"]
        if result != expected:
            raise RuntimeError(f"Mounts after {action}: {result}, expected {expected}")

    expect("status", "mount1", "mounted")
    guest("umount /mnt/mac/read")
    expect("status", "mount2", "missing")
    expect("retry", "mount3", "mounted")
    guest('test "$(cat /mnt/mac/read/input)" = fixture; '
          'if touch /mnt/mac/read/forbidden; then exit 1; fi; '
          'test "$(cat /mnt/mac/write/output)" = written')
    print("Share status, retry and read-only enforcement passed", flush=True)
