#!/bin/bash
# Build tiny Arch packages and exercise updates without a VM or privileges.
set -euo pipefail
guest=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cd "$tmp"
mkdir pkgs
package() {
    local name=$1 recipe=$guest/$2/PKGBUILD arch=$3 ver
    ver=$(sed -n 's/^pkgver=//p' "$recipe")-$(sed -n 's/^pkgrel=//p' "$recipe")
    printf 'pkgname = %s\npkgver = %s\narch = %s\n' "$name" "$ver" "$arch" > .PKGINFO
    shift 3
    bsdtar -czf "pkgs/$name-$ver-$arch.pkg.tar.gz" .PKGINFO "$@"
}
recipe=$guest/kernel/PKGBUILD
release=$(sed -n 's/^pkgver=//p' "$recipe")-$(sed -n 's/^pkgrel=//p' "$recipe")-underlay-ARCH
mkdir -p etc usr/lib/underlay usr/lib/systemd/system
touch usr/lib/underlay/agent
package underlay-agent underlay-agent aarch64 usr
package underlay-guest underlay-guest any usr etc
mkdir -p boot "usr/lib/modules/$release"
echo image > boot/Image
build() { "$guest/kit/build.sh" pkgs kit "$1"; }
repack() {
    echo "$1" > "usr/lib/modules/$release/test.ko"
    package linux-underlay kernel aarch64 usr/lib/modules boot
    build boot/Image
}
repack one
if build /dev/null; then echo "accepted mismatched image"; exit 1; fi
cp pkgs/underlay-agent-*.gz pkgs/underlay-agent-0-old.pkg.tar.gz
if build boot/Image; then echo "accepted two agents"; exit 1; fi
rm pkgs/underlay-agent-0-old.pkg.tar.gz

# Redirect absolute paths, stub the Linux tools and record extraction.
sed -e 's|/etc/|./etc/|g' -e 's|/usr/|./disk/usr/|g' kit/install > install
cat > mocks <<'MOCK'
sha256sum() { shasum -a 256 "$@"; }
tar() {
    echo "$2" >> operations
    if [[ $2 == */root.tar.gz && -f fail ]]; then return 1; fi
    bsdtar -xzf "$2" -C disk
}
depmod() { touch "disk/usr/lib/modules/$1/modules.dep"; }
systemctl() { return 0; }
MOCK
mkdir disk
boot_guest() { BASH_ENV="$PWD/mocks" bash install kit; }
boot_guest
boot_guest
[[ $(wc -l < operations) == 2 ]]
# Include the optional, separately built camera module on an existing release.
mkdir -p "usr/lib/modules/$release/updates/underlay"
touch "usr/lib/modules/$release/updates/underlay/v4l2loopback.ko"
package underlay-camera underlay-camera aarch64 "usr/lib/modules/$release/updates"
rm -r "usr/lib/modules/$release/updates"
repack two
touch fail
if boot_guest; then echo "ignored failed extraction"; exit 1; fi
[[ ! -e etc/underlay/kit-version ]]
[[ -f "disk/usr/lib/modules/$release/updates/underlay/v4l2loopback.ko" ]]
rm fail
boot_guest
cmp etc/underlay/kit-version kit/version
[[ $(cat "disk/usr/lib/modules/$release/test.ko") == two ]]
repack three
echo corrupt >> kit/root.tar.gz
if boot_guest; then echo "accepted corrupt kit"; exit 1; fi
[[ $(cat "disk/usr/lib/modules/$release/test.ko") == two ]]
rm pkgs/underlay-camera-*.gz
repack one
boot_guest
[[ ! -e "disk/usr/lib/modules/$release/updates/underlay/v4l2loopback.ko" ]]
[[ $(cat "disk/usr/lib/modules/$release/test.ko") == one ]]
echo "kit tests passed"
