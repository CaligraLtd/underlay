#!/bin/bash
# On macOS, boot only temporary copies of test-image.sh's disposable root.
#   guest/unlock/test.sh fixture Image unlock.img
set -euo pipefail
fixture=${1:?fixture} image=${2:?Image} initrd=${3:?unlock.img}
bin=${BIN:-$(cd "$(dirname "$0")/../.." && pwd)/target/release}
tmp=$(mktemp -d /tmp/underlay-unlock.XXXXXXXX)
cleanup() {
    if [[ -n ${pid:-} ]]; then kill "$pid" 2>/dev/null || true; wait "$pid" || true; fi
    rm -rf "$tmp"
}
trap cleanup EXIT
id=11111111-2222-3333-4444-555555555555
echo sample-key > "$tmp/key"
echo sample-passphrase > "$tmp/pass"
echo wrong > "$tmp/wrong"
: > "$tmp/empty"
run() {
    local mode=$1 volume=$2
    shift 2
    cp "$fixture" "$tmp/$mode.img"
    "$bin/underlayd" --disk "$tmp/$mode.img" --kernel "$image" --initrd "$initrd" \
        --cmdline "console=hvc0 cryptdevice=UUID=$volume:root:allow-discards root=/dev/mapper/root rootfstype=ext4 rw" \
        --cpus 2 --memory 2048 --display 1280x720@60 --console "$tmp/$mode.console" "$@" >"$tmp/log" 2>&1 &
    pid=$!
    for _ in {1..120}; do
        if ! kill -0 "$pid" 2>/dev/null; then break; fi
        sleep 0.2
    done
    if kill -0 "$pid" 2>/dev/null || ! wait "$pid"; then
        tail -n 25 "$tmp/$mode.console" "$tmp/log" >&2
        exit 1
    fi
    pid=
    if [[ $mode == good-* ]]; then
        grep -q TEST-UNLOCK-SUCCESS "$tmp/$mode.console"
    else
        grep -q 'unlock cancelled or failed' "$tmp/$mode.console"
        if grep -q TEST-UNLOCK-SUCCESS "$tmp/$mode.console"; then exit 1; fi
    fi
    echo "$mode passed"
}
run good-key "$id" --disk-key-file "$tmp/key"
run good-pass "$id" --disk-key-file "$tmp/wrong" --disk-pass-file "$tmp/pass"
run cancelled "$id" --disk-key-file "$tmp/empty"
run denied "$id" --disk-key-file "$tmp/wrong"
run mismatch 22222222-2222-3333-4444-555555555555 --disk-key-file "$tmp/key"
