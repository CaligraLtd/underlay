#!/bin/bash
# Build the matching tools and modules the app shares with every guest
# booted on its kernel (see kit-sync beside this file).
#
#   guest/kit/build.sh PKGDIR OUT [Image]
#
# PKGDIR has the packages a release builds (linux-underlay,
# underlay-agent, underlay-guest and optional underlay-camera); the kit is their contents without what
# only Arch uses, and the files here. Needs bsdtar and Python 3.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
pkgs=${1:?PKGDIR} out=${2:?OUT}
mkdir -p "$out"
pkgs=$(cd "$pkgs" && pwd) out=$(cd "$out" && pwd)
fail() { echo "kit: $*" >&2; exit 1; }
# Require a single matching build of each package.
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
mkdir -p "$tmp/root"
export COPYFILE_DISABLE=1
bsdtar -xf "$agent" -C "$tmp/root" usr
bsdtar -xf "$guest" -C "$tmp/root" usr etc
r=$tmp/root
# Direct boot does not use a guest-generated initramfs.
rm -rf "$r/usr/lib/initcpio"
install -m755 "$here/kit-sync" "$r/usr/lib/underlay/kit-sync"
install -m644 "$here/underlay-kit.service" "$r/usr/lib/systemd/system/underlay-kit.service"
mkdir -p "$r/usr/share/underlay"
install -m644 "$here/underlay.cil" "$r/usr/share/underlay/underlay.cil"

bsdtar -xOf "$kernel" boot/Image > "$tmp/Image"
if [[ -n ${3:-} ]]; then
    cmp -s "$3" "$tmp/Image" || fail "$3 differs from $kernel"
fi
package=${kernel##*/}
version=${package#linux-underlay-}
release=${version%%-aarch64.pkg.tar.*}-underlay-ARCH
archives=("@$kernel")
if compgen -G "$pkgs/underlay-camera-*.pkg.tar.*" >/dev/null; then
    camera=$(pick underlay-camera underlay-camera aarch64)
    archives+=("@$camera")
fi
# Repack directly. Extracting to a default macOS volume silently merges
# distinct Linux modules such as xt_DSCP.ko and xt_dscp.ko.
bsdtar -czf "$tmp/modules.tar.gz" --format gnutar --uid 0 --gid 0 --uname root --gname root \
    --include 'usr/lib/modules/*' --exclude 'usr/lib/modules/*/vmlinuz' "${archives[@]}"
python3 - "$tmp/modules.tar.gz" "$release" "${#archives[@]}" > "$tmp/module-hashes" <<'PY'
import hashlib
import sys
import tarfile

archive, release, packages = sys.argv[1:]
prefix = f"usr/lib/modules/{release}/"
hashes = {}
with tarfile.open(archive, "r|gz") as modules:
    for member in modules:
        name = member.name
        if member.isdir() and name == "usr/lib/modules":
            continue
        if not (name + "/").startswith(prefix) or ".." in name.split("/"):
            sys.exit(f"kit: unexpected path for {release}: {name}")
        if member.isdir():
            continue
        if not member.isfile() or name in hashes:
            sys.exit(f"kit: invalid or duplicate module file: {name}")
        hashes[name] = hashlib.sha256(modules.extractfile(member).read()).hexdigest()
if not any(name.startswith(prefix + "kernel/") and name.endswith(".ko") for name in hashes):
    sys.exit(f"kit: missing kernel modules for {release}")
if packages == "2" and prefix + "updates/underlay/v4l2loopback.ko" not in hashes:
    sys.exit("kit: missing camera module")
for name in sorted(hashes):
    print(f"{hashes[name]}  kernel/{name}")
PY

rm -rf "$out"
mkdir -p "$out"
tarball() { bsdtar -czf "$1" --format gnutar --uid 0 --gid 0 --uname root --gname root -C "$2" "${@:3}"; }
tarball "$out/root.tar.gz" "$r" usr etc
mv "$tmp/modules.tar.gz" "$out/"
echo "$release" > "$out/release"
install -m755 "$here/install" "$out/install"
# Preserve the content hash order (kernel, root, installer) independently
# of archive timestamps and the host file system's case sensitivity.
{
    echo "$(basename "$agent") $(basename "$guest") $release"
    {
        cat "$tmp/module-hashes"
        (cd "$tmp" && find root -type f | LC_ALL=C sort | xargs shasum -a 256)
        shasum -a 256 < "$out/install"
    } | shasum -a 256 | cut -d' ' -f1
} > "$out/version"
(cd "$out" && shasum -a 256 release install version root.tar.gz modules.tar.gz > SHA256SUMS)
echo "kit: $(head -1 "$out/version")"
