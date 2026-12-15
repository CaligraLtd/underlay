#!/bin/bash
# Offline by default. With a makepkg source cache, also replay the
# patch series in a scratch directory against the pinned upstream tree.
set -euo pipefail
cache=${1:+$(cd "$1" && pwd)}
cd "$(dirname "$0")/../kernel"
source ./PKGBUILD
fail() { echo "kernel: $*" >&2; exit 1; }
digest() {
    if command -v sha256sum >/dev/null; then sha256sum < "$1"; else shasum -a 256 < "$1"; fi | cut -d' ' -f1
}
[[ ${#source[@]} == ${#sha256sums[@]} ]] || fail "source/checksum count differs"
patches=()
for i in "${!source[@]}"; do
    file=${source[i]}
    [[ ${sha256sums[i]} =~ ^[a-f0-9]{64}$ ]] || fail "invalid digest for $file"
    case "$file" in
        https://*) [[ -n $cache ]] || continue; file=$cache/${file##*/} ;;
        *.patch) patches+=("$file") ;;
    esac
    [[ -f $file && $(digest "$file") == "${sha256sums[i]}" ]] || fail "missing or changed $file"
done
series=$(printf '%s\n' "${patches[@]}")
[[ $series == "$(printf '%s\n' *.patch | LC_ALL=C sort)" ]] || fail "unlisted or misordered patch"
[[ $series == "$(sed -n 's|^ *git apply \.\./\(.*\.patch\)$|\1|p' PKGBUILD)" ]] || fail "prepare order differs from source"
grep -Fxq "_kernel=$pkgver-$pkgrel" ../underlay-camera/PKGBUILD || fail "update the camera module recipe and pkgrel"
echo "kernel: $pkgver-$pkgrel, ${#patches[@]} patches, recipe verified"
[[ -n $cache ]] || exit 0

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
tar -xf "$cache/$_srcname.tar.xz" -C "$tmp"
recipe=$PWD
cd "$tmp/$_srcname"
xz -dc "$cache/patch-$pkgver.xz" | git apply --whitespace=nowarn -
for patch in "${patches[@]}"; do git apply "$recipe/$patch"; done
echo "kernel: applied to $pkgver"
