#!/bin/bash
# Builds the guest disk image in a VM: boots the kernel with the image
# builder's initramfs (guest/image/make-builder.sh) against a new sparse
# disk; the builder installs Arch Linux ARM and our packages onto it and
# powers off.
#
#   dist/build-image.sh -k Image -i builder.img -p PKGDIR -o disk.img
#                       [-s SIZE] [-c CONFDIR] [-l LOG]
#
# PKGDIR holds the packages to install (linux-underlay, underlay-guest).
# CONFDIR, if given, is copied to the share as it is: image.conf, and
# customize.sh with whatever it needs (see guest/image/build-image.sh).
# An image.conf with DISTRO= makes another distribution's image instead
# (guest/image/import-image.sh), and what the app needs to boot it is
# left beside the disk as disk.img.conf.
# The VM's network comes from gvproxy (GVPROXY, or the one vendor/build.sh
# builds).
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
size=8g conf= log=
while getopts k:i:p:o:s:c:l: o; do
    case $o in
    k) kernel=$OPTARG ;; i) initrd=$OPTARG ;; p) pkgs=$OPTARG ;;
    o) out=$OPTARG ;; s) size=$OPTARG ;; c) conf=$OPTARG ;; l) log=$OPTARG ;;
    *) exit 2 ;;
    esac
done
: "${kernel:?-k}" "${initrd:?-i}" "${pkgs:?-p}" "${out:?-o}"
[ -e "$out" ] && { echo "$out exists" >&2; exit 1; }
gvproxy=${GVPROXY:-$root/target/vendor/prefix/bin/gvproxy}
[ -x "$gvproxy" ] || { echo "no gvproxy at $gvproxy (vendor/build.sh gvproxy, or set GVPROXY)" >&2; exit 1; }
underlayd=${UNDERLAYD:-$root/target/release/underlayd}

work=$(mktemp -d)
trap '[ -z "${gv:-}" ] || kill "$gv" 2>/dev/null || true; rm -rf "$work"' EXIT
mkdir "$work/share" "$work/share/pkgs"
cp "$pkgs"/*.pkg.tar.* "$work/share/pkgs/"
rm -f "$work"/share/pkgs/*-headers-*
[ -n "$conf" ] && cp -R "$conf"/. "$work/share/"
cp "$root/guest/image/build-image.sh" "$root/guest/image/import-image.sh" "$work/share/"
cp -R "$root/guest/image/keys" "$work/share/keys"
"$root/guest/kit/build.sh" "$pkgs" "$work/share/kit" "$kernel" >/dev/null

# No port forwards: the build needs none, and they would clash with a VM
# already running.
"$gvproxy" -listen-vfkit "unixgram://$work/net.sock" -ssh-port -1 \
    > "$work/gvproxy.log" 2>&1 &
gv=$!
for _ in $(seq 50); do [ -S "$work/net.sock" ] && break; sleep 0.1; done
kill -0 $gv 2>/dev/null || { cat "$work/gvproxy.log" >&2; exit 1; }

mkfile -n "$size" "$out"
console=${log:-$work/console.log}
# An earlier build's log would say "done" for this one.
rm -f "$console"
"$underlayd" --kernel "$kernel" --initrd "$initrd" \
    --cmdline "console=hvc0 ${CMDLINE_EXTRA:-quiet}" --disk "$out" \
    --net "$work/net.sock" --share "image=$work/share" \
    --console "$console" --cpus "${CPUS:-4}" --memory "${MEM:-4096}" > "$work/underlayd.log" 2>&1 || true
if ! grep -q "underlay-image: done" "$console" 2>/dev/null; then
    grep "underlay-image" "$console" 2>/dev/null | tail -5 >&2
    tail -5 "$work/underlayd.log" >&2
    echo "build failed; console in $console" >&2
    rm -f "$out"
    exit 1
fi
[ -f "$work/share/machine.conf" ] && cp "$work/share/machine.conf" "$out.conf"
echo "built $out"
