#!/bin/bash
# VM integration check on macOS, using a clone of the freshly built image.
#   guest/tests/arch-image.sh disk.img Image kit
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
base=${1:?disk.img} kernel=${2:?Image} kit=${3:?kit}
bin=${BIN:-$root/target/release}
grep -Fxq 'distro=arch' "$base.conf"
grep -Fxq 'name=Arch Linux ARM' "$base.conf"
args=$(sed -n 's/^arguments=//p' "$base.conf")
[[ $args == 'root=/dev/vda rootfstype=ext4 rootwait' ]]
tmp=$(mktemp -d /tmp/underlay-arch.XXXXXXXX)
cleanup() {
    local rc=$?
    if [[ -n ${pid:-} ]]; then
        kill "$pid" 2>/dev/null || true
        wait "$pid" || true
    fi
    if ((rc)); then tail -30 "$tmp/console" "$tmp/log" >&2 || true; fi
    rm -rf "$tmp"
}
trap cleanup EXIT
cp -c "$base" "$tmp/disk"
export UNDERLAY_EXEC="$tmp/exec.sock"
guest() { "$bin/underlay" -u root -- "$@"; }
boot() {
    "$bin/underlayd" --disk "$tmp/disk" --kernel "$kernel" \
        --cmdline "console=hvc0 $args quiet rw TERM=dumb systemd.firstboot=off" \
        --cpus 4 --memory 4096 --display 1280x720@60 \
        --share-ro "underlay-kit=$kit" --console "$tmp/console" \
        --exec "$UNDERLAY_EXEC" >"$tmp/log" 2>&1 &
    pid=$!
    for _ in {1..60}; do
        kill -0 "$pid" || return 1
        if guest true 2>/dev/null; then return; fi
        sleep 0.5
    done
    echo "Arch agent did not start" >&2
    return 1
}
stop() {
    guest systemctl poweroff || true
    for _ in {1..40}; do
        if ! kill -0 "$pid" 2>/dev/null; then
            wait "$pid"
            pid=
            return
        fi
        sleep 0.5
    done
    echo "Arch did not shut down" >&2
    return 1
}

boot
[[ $(guest uname -r) == "$(cat "$kit/release")" ]]
guest sh -ec '
    test -f /etc/arch-release
    test "$(findmnt -no FSTYPE /)" = ext4
    test "$(findmnt -no SOURCE /)" = /dev/vda
    test ! -e /dev/vda1
    test ! -e /boot/EFI
    test ! -e /etc/underlay/kit-version.tmp
    for unit in underlay-kit.service underlay-firstboot.service underlay-agent.service underlay-shares.service; do
        systemctl is-enabled "$unit"
    done
    systemctl is-active underlay-kit.service
    test -x /usr/lib/underlay/setup-desktop
    test -x /usr/bin/mac-open
    test -r /etc/chromium-flags.conf
    test ! -e /var/lib/underlay/user-created
    # Exercise account creation without requesting a desktop download.
    umask 077
    {
        echo archtest
        echo 0
        echo
        cat /proc/sys/kernel/random/uuid
        echo arch-test
    } >/run/underlay/account.new
    mv /run/underlay/account.new /run/underlay/account
    for i in $(seq 1 50); do
        test -f /var/lib/underlay/user-created && break
        sleep 0.1
    done
    test -f /var/lib/underlay/user-created
    test ! -e /run/underlay/account
    test -d /home/archtest
    id -Gn archtest | grep -qw wheel
    visudo -c
    if id alarm 2>/dev/null || grep -Fqx "[underlay]" /etc/pacman.conf; then exit 1; fi
    for p in underlay-agent underlay-guest linux-underlay linux-aarch64; do
        if pacman -Qq "$p" 2>/dev/null; then exit 1; fi
    done
    pacman -Q mesa vulkan-virtio sudo terminus-font kmod
    echo outdated > /etc/underlay/kit-version
    rm /usr/lib/underlay/setup-desktop
'
guest_disk_bytes() { guest df -B1 --output=size / | tail -1; }
before=$(guest_disk_bytes)
stop
# The app grows a clone by extending its sparse file before the next boot.
python3 - "$tmp/disk" <<'GROW'
import os
import sys
disk = sys.argv[1]
os.truncate(disk, os.path.getsize(disk) + 1024 ** 3)
GROW
boot
(( $(guest_disk_bytes) > before ))
[[ $(guest cat /etc/underlay/kit-version) == "$(cat "$kit/version")" ]]
guest test -x /usr/lib/underlay/setup-desktop
stop
echo "Arch direct boot, first account, disk growth and kit refresh passed"
