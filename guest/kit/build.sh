#!/bin/bash
# Makes the guest kit: what the app shares with a guest that is not Arch
# Linux and boots the app's kernel (see kit-sync beside this file).
#
#   guest/kit/build.sh PKGDIR OUT
#
# PKGDIR has the three packages a release builds (linux-underlay,
# underlay-agent, underlay-guest); the kit is their contents without what
# only Arch uses, and the files here. Needs bsdtar; runs on macOS too.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
pkgs=${1:?PKGDIR} out=${2:?OUT}
mkdir -p "$out"
pkgs=$(cd "$pkgs" && pwd) out=$(cd "$out" && pwd)
pick() { ls "$pkgs"/$1 2>/dev/null | grep -v -- -headers- | sort -V | tail -1; }
kernel=$(pick 'linux-underlay-[0-9]*.pkg.tar.*')
agent=$(pick 'underlay-agent-*.pkg.tar.*')
guest=$(pick 'underlay-guest-*.pkg.tar.*')
[ -n "$kernel" ] && [ -n "$agent" ] && [ -n "$guest" ] || { echo "kit: $pkgs lacks a package" >&2; exit 1; }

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
install -Dm644 "$here/underlay.cil" "$r/usr/share/underlay/underlay.cil"

bsdtar -xf "$kernel" -C "$tmp/kernel" usr/lib/modules
release=$(basename "$tmp"/kernel/usr/lib/modules/*)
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
echo "kit: $(head -1 "$out/version")"
