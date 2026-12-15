#!/bin/bash
# Makes the guest kit: what the app shares with a guest that is not Arch
# Linux and boots the app's kernel (see kit-sync beside this file).
#
#   guest/kit/build.sh PKGDIR OUT [Image]
#
# PKGDIR has the packages a release builds (linux-underlay,
# underlay-agent, underlay-guest and optional underlay-camera); the kit is their contents without what
# only Arch uses, and the files here. Needs bsdtar; runs on macOS too.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
pkgs=${1:?PKGDIR} out=${2:?OUT}
mkdir -p "$out"
pkgs=$(cd "$pkgs" && pwd) out=$(cd "$out" && pwd)
fail() { echo "kit: $*" >&2; exit 1; }
# Repo and kit must refer to the same single build of each package.
pick() {
    local name=$1 recipe=$here/../$2/PKGBUILD arch=$3 version info
    version=$(sed -n 's/^pkgver=//p' "$recipe")-$(sed -n 's/^pkgrel=//p' "$recipe")
    set -- "$pkgs/$name-"[0-9]*.pkg.tar.*
    [[ $# == 1 && -f $1 && ${1##*/} == "$name-$version-$arch.pkg.tar."* ]] ||
        fail "expected exactly $name-$version-$arch in $pkgs"
    info=$(bsdtar -xOf "$1" .PKGINFO)
    for field in "pkgname = $name" "pkgver = $version" "arch = $arch"; do
        grep -Fxq "$field" <<< "$info" || fail "$1 lacks $field"
    done
    echo "$1"
}
kernel=$(pick linux-underlay kernel aarch64)
agent=$(pick underlay-agent underlay-agent aarch64)
guest=$(pick underlay-guest underlay-guest any)

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/root" "$tmp/kernel"
export COPYFILE_DISABLE=1
bsdtar -xf "$agent" -C "$tmp/root" usr
bsdtar -xf "$guest" -C "$tmp/root" usr etc
r=$tmp/root
# Arch's own: the pacman repository, the firmware's partition, growing
# the disk through systemd-repart, the initramfs hook, Chromium's launcher.
rm -rf "$r/usr/lib/initcpio" "$r/usr/lib/repart.d" "$r/etc/chromium-flags.conf" \
    "$r/usr/lib/underlay/sync-repo" "$r/usr/lib/systemd/system/underlay-repo.service" \
    "$r/usr/lib/systemd/system/underlay-esp.service"
install -m755 "$here/kit-sync" "$r/usr/lib/underlay/kit-sync"
install -m644 "$here/underlay-kit.service" "$r/usr/lib/systemd/system/underlay-kit.service"
mkdir -p "$r/usr/share/underlay"
install -m644 "$here/underlay.cil" "$r/usr/share/underlay/underlay.cil"

bsdtar -xf "$kernel" -C "$tmp/kernel" usr/lib/modules boot/Image
if [[ -n ${3:-} ]]; then
    cmp -s "$3" "$tmp/kernel/boot/Image" || fail "$3 differs from $kernel"
fi
rm "$tmp/kernel/boot/Image"
if compgen -G "$pkgs/underlay-camera-*.pkg.tar.*" >/dev/null; then
    camera=$(pick underlay-camera underlay-camera aarch64)
    bsdtar -xf "$camera" -C "$tmp/kernel" usr/lib/modules
    [ -f "$tmp"/kernel/usr/lib/modules/*/updates/underlay/v4l2loopback.ko ] || fail "missing camera module"
fi
set -- "$tmp"/kernel/usr/lib/modules/*
[[ $# == 1 && -d $1 ]] || fail "expected one kernel module directory"
release=${1##*/}
package=${kernel##*/}
version=${package#linux-underlay-}
[[ $release == "${version%%-aarch64.pkg.tar.*}-underlay-ARCH" ]] || fail "$release does not match $package"
# The image is booted by the app, not from the disk.
rm -f "$tmp/kernel/usr/lib/modules/$release/vmlinuz"

rm -rf "$out"
mkdir -p "$out"
tarball() { bsdtar -czf "$1" --format gnutar --uid 0 --gid 0 --uname root --gname root -C "$2" "${@:3}"; }
tarball "$out/root.tar.gz" "$r" usr etc
tarball "$out/modules.tar.gz" "$tmp/kernel" usr
echo "$release" > "$out/release"
install -m755 "$here/install" "$out/install"
# Of what the files hold, not of the archives, which carry the time they
# were made.
{
    echo "$(basename "$agent") $(basename "$guest") $release"
    (cd "$tmp" && find root kernel -type f | LC_ALL=C sort | xargs shasum -a 256; shasum -a 256 < "$out/install") |
        shasum -a 256 | cut -d' ' -f1
} > "$out/version"
(cd "$out" && shasum -a 256 release install version root.tar.gz modules.tar.gz > SHA256SUMS)
echo "kit: $(head -1 "$out/version")"
