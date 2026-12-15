#!/bin/sh
# Run in a disposable, idle Fedora guest with camera sharing off.
# Probe VMADDR_CID_LOCAL, never the host. A local client must be rejected
# without loading the camera module or taking down the socket on accept.
set -eu
test "$(getenforce)" = Enforcing
test ! -d /sys/module/v4l2loopback
property() { systemctl show --value --property="$1" underlay-webcam.socket; }
test "$(property SubState)" = listening
before=$(property NAccepted)
python3 - <<'PY'
import socket

with socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM) as peer:
    peer.settimeout(3)
    peer.connect((1, 905))
    if peer.recv(1):
        raise SystemExit("unexpected webcam data")
PY
# EOF can arrive before systemd has reaped the receiver.
for i in 1 2 3 4 5 6 7 8 9 10; do
    test "$(property NConnections)" = 0 && break
    sleep 0.1
done
test "$(property NConnections)" = 0
test "$(property NAccepted)" -eq "$((before + 1))"
test "$(property SubState)" = listening
test ! -d /sys/module/v4l2loopback
