#!/bin/bash
# Verify a standalone build, then inject failures only in a temporary copy.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
app=${1:-$root/target/Underlay.app}
verify=(python3 "$root/dist/verify-bundle.py")
if [[ ${2:-} == --dev ]]; then verify+=(--dev); fi
initrd=$root/guest/unlock/verify.py
resources=$app/Contents/Resources
"${verify[@]}" "$app"
python3 "$initrd" "$resources/kit" "$resources/builder/"{builder,unlock}.img

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
copy=$tmp/Test.app
cp -R "$app" "$copy"
kit=$copy/Contents/Resources/kit
echo damage >> "$kit/root.tar.gz"
if "${verify[@]}" "$copy"; then echo "accepted a corrupted signed resource"; exit 1; fi
cp "$resources/kit/root.tar.gz" "$kit/"
"${verify[@]}" "$copy"
echo damage >> "$copy/Contents/Helpers/underlay-usb"
if "${verify[@]}" "$copy"; then echo "accepted a corrupted helper"; exit 1; fi

# Keep the release and path unchanged, and recompute the kit manifest.
# Only comparing module content with the boot image can catch this.
mkdir "$tmp/modules"
bsdtar -xzf "$kit/modules.tar.gz" -C "$tmp/modules"
module=usr/lib/modules/$(cat "$kit/release")/kernel/drivers/block/loop.ko
test -s "$tmp/modules/$module"
echo damage >> "$tmp/modules/$module"
bsdtar -czf "$kit/modules.tar.gz" -C "$tmp/modules" usr
(cd "$kit" && shasum -a 256 release install version root.tar.gz modules.tar.gz > SHA256SUMS)
if python3 "$initrd" "$kit" "$resources/builder/"{builder,unlock}.img 2>"$tmp/error"; then
    echo "accepted a mismatched initramfs module"
    exit 1
fi
grep -F "$module differs from the guest kit" "$tmp/error"
echo "bundle tests passed"
