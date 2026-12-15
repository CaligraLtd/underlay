#!/bin/bash
# Build the app's unlock-only initramfs on Arch Linux ARM with the
# matching linux-underlay installed. AGENT may point into an unpacked
# package so the build machine need not install the guest's services.
#   guest/unlock/build.sh OUT [AGENT]
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
out=${1:?OUT}
agent=$(realpath "${2:-/usr/lib/underlay/underlay-agent}")
[[ -x $agent ]] || { echo "missing agent at $agent" >&2; exit 1; }
set -- /usr/lib/modules/*-underlay-ARCH
[[ $# == 1 && -d $1 ]] || { echo "expected exactly one Underlay kernel" >&2; exit 1; }
release=${1##*/}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
install -Dm755 "$here/../underlay-agent/initcpio-install" "$tmp/install/underlay-unlock"
install -Dm755 "$here/../underlay-agent/initcpio-hook" "$tmp/hooks/underlay-unlock"
UNDERLAY_UNLOCK_AGENT="$agent" mkinitcpio -D "$tmp" -D /usr/lib/initcpio \
    -c "$here/unlock.conf" -k "$release" -g "$tmp/unlock.img"
lsinitcpio "$tmp/unlock.img" > "$tmp/contents"
for file in usr/lib/underlay/underlay-agent usr/bin/cryptsetup hooks/underlay-unlock \
    "usr/lib/modules/$release/kernel/drivers/md/dm-crypt.ko" \
    "usr/lib/modules/$release/kernel/net/vmw_vsock/vmw_vsock_virtio_transport.ko"; do
    grep -Fq "$file" "$tmp/contents" || { echo "unlock image missing $file" >&2; exit 1; }
done
install -m644 "$tmp/unlock.img" "$out"
