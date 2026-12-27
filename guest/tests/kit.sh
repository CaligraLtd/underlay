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
echo binary >usr/lib/underlay/agent
chmod +x usr/lib/underlay/agent
mkdir -p etc/environment.d
echo packaged >etc/environment.d/50-underlay.conf
package underlay-agent underlay-agent aarch64 usr
package underlay-guest underlay-guest any usr etc
modules=usr/lib/modules/$release
mkdir -p boot "$modules/kernel"
echo driver > "$modules/kernel/driver.ko"
echo image > boot/Image
build() { "$guest/kit/build.sh" pkgs kit "$1"; }
repack() {
    echo "$1" > "usr/lib/modules/$release/test.ko"
    package linux-underlay kernel aarch64 usr/lib/modules boot
    build boot/Image
}
repack one
kernel=(pkgs/linux-underlay-*.gz)
# Build the conflicting names inside the archive so this also exercises
# case-insensitive hosts. Both file contents must affect the kit version.
case_pair() {
    echo "$1" > "$modules/kernel/upper.ko"
    echo lower > "$modules/kernel/xt_dscp.ko"
    bsdtar -czf "${kernel[0]}" -s ',upper\.ko$,xt_DSCP.ko,' .PKGINFO usr/lib/modules boot
    build boot/Image
    [[ $(bsdtar -xOf kit/modules.tar.gz "$modules/kernel/xt_DSCP.ko") == "$1" ]]
    [[ $(bsdtar -xOf kit/modules.tar.gz "$modules/kernel/xt_dscp.ko") == lower ]]
}
case_pair upper
cp kit/version previous
case_pair changed
if cmp -s previous kit/version; then echo "ignored a mixed-case module update"; exit 1; fi
bsdtar -czf "${kernel[0]}" -s ',upper\.ko$,xt_dscp.ko,' .PKGINFO usr/lib/modules boot
if build boot/Image; then echo "accepted duplicate module"; exit 1; fi
bsdtar -czf "${kernel[0]}" -s ',underlay-ARCH,wrong-ARCH,' .PKGINFO usr/lib/modules boot
if build boot/Image; then echo "accepted mismatched module release"; exit 1; fi
rm "$modules/kernel/upper.ko" "$modules/kernel/xt_dscp.ko"
repack one
if build /dev/null; then echo "accepted mismatched image"; exit 1; fi
cp pkgs/underlay-agent-*.gz pkgs/underlay-agent-0-old.pkg.tar.gz
if build boot/Image; then echo "accepted two agents"; exit 1; fi
rm pkgs/underlay-agent-0-old.pkg.tar.gz

# Redirect absolute paths, stub the Linux tools and record extraction.
sed -e 's|prefix=/opt/underlay|prefix=$PWD/disk/opt/underlay|' -e 's|dest=/\$path|dest=$PWD/disk/$path|' -e 's|/sys/fs/|./sys/fs/|g' -e 's|/run/|./run/|g' -e 's|/etc/|./etc/|g' -e 's|/usr/|./disk/usr/|g' kit/install > install
cat > mocks <<'MOCK'
sha256sum() { shasum -a 256 "$@"; }
tar() {
    echo "$2" >> operations
    if [[ $2 == */root.tar.gz && -f fail ]]; then return 1; fi
    if [[ $2 == */root.tar.gz ]]; then bsdtar -xzf "$2" -C "$4"; else bsdtar -xzf "$2" -C disk; fi
}
depmod() {
    touch "disk/usr/lib/modules/$1/modules.dep"
    [[ ! -f fail-depmod ]]
}
mv() {
    if [[ -f interrupt && ${3:-} == */kit-version ]]; then
        # The simulated guest is its own process. Interrupt after writing
        # kit-version.tmp but before publishing the installation marker.
        exit 137
    fi
    command mv "$@"
}
restorecon() { :; }
findmnt() {
    case "$*" in
        *FSTYPE*) echo btrfs ;;
        *OPTIONS*) echo compress=zstd:1,subvol=var ;;
        *SOURCE*) echo /dev/fixture ;;
        *) return 1 ;;
    esac
}
mountpoint() { [[ -f var-mounted ]]; }
mount() {
    [[ $* == "-t btrfs -o subvol=var /dev/fixture "* ]] || return 1
    mkdir -p "${!#}/lib/selinux/targeted/active/modules"
}
umount() { rmdir "$1"/lib/selinux/targeted/active/modules "$1"/lib/selinux/targeted/active "$1"/lib/selinux/targeted "$1"/lib/selinux "$1"/lib; }
semodule() {
    echo "$*" >> policy-operations
    cmp "${!#}" "$policy" && [[ ! -f fail-policy ]]
}
systemctl() {
    echo "$*" >> units
    [[ ! -f fail-unit || $* != *underlay-agent.service ]]
}
MOCK
mkdir -p disk/usr/lib/underlay disk/etc/environment.d disk/usr/lib/modules/old-underlay
echo original >disk/usr/lib/underlay/agent
echo custom >disk/etc/environment.d/50-underlay.conf
touch disk/usr/lib/modules/old-underlay/keep
boot_guest() { BASH_ENV="$PWD/mocks" bash install kit; }
boot_guest
[[ -L disk/usr/lib/underlay/agent && -x disk/usr/lib/underlay/agent ]]
grep -qx binary disk/usr/lib/underlay/agent
grep -qx original disk/opt/underlay/legacy/agent
grep -qx custom disk/etc/environment.d/50-underlay.conf
[[ -e disk/usr/lib/modules/old-underlay/keep ]]
[[ $(stat -Lc %a disk/opt/underlay/current) == 755 ]]
boot_guest
[[ $(wc -l < operations) -eq 2 ]]
grep -q underlay-firstboot.service units
grep -q underlay-kit.service units
if grep -Eq 'underlay-(repo|esp).service' units; then echo "enabled obsolete units"; exit 1; fi
# Simulate a missing marker with a matching kit and modules.dep. If
# depmod fails after writing its index, both markers must remain invalid.
rm etc/underlay/modules-version
touch fail-depmod
if boot_guest; then echo "ignored depmod failure"; exit 1; fi
[[ ! -e etc/underlay/modules-version && ! -e etc/underlay/kit-version ]]
rm fail-depmod
touch interrupt
if boot_guest; then echo "ignored interruption"; exit 1; else [[ $? == 137 ]]; fi
[[ ! -e etc/underlay/kit-version && -e etc/underlay/kit-version.tmp ]]
grep -Fxq "$(cat etc/underlay/modules-version)" kit/SHA256SUMS
rm interrupt
# The module update finished. A retry should only reinstall the root.
before=$(grep -c modules.tar.gz operations)
boot_guest
[[ $(grep -c modules.tar.gz operations) -eq $before ]]
cmp etc/underlay/kit-version kit/version
# A different module digest invalidates the fast path too.
echo stale > etc/underlay/modules-version
boot_guest
[[ $(grep -c modules.tar.gz operations) -eq $((before+1)) ]]
grep -Fxq "$(cat etc/underlay/modules-version)" kit/SHA256SUMS
# If systemd rejected a mandatory boot unit, retry on the next boot.
echo old > etc/underlay/kit-version
touch fail-unit
if boot_guest; then echo "ignored agent enable failure"; exit 1; fi
[[ ! -e etc/underlay/kit-version ]]
rm fail-unit
boot_guest
cmp etc/underlay/kit-version kit/version
# Fedora policy updates must survive a failed load and retry at next boot.
export policy="$guest/kit/underlay.cil"
mkdir -p etc/selinux/targeted/contexts/files
echo old > etc/underlay/kit-version
touch fail-policy
if boot_guest; then echo "ignored policy load failure"; exit 1; fi
[[ ! -e etc/underlay/kit-version && ! -e etc/underlay/underlay.cil ]]
rm fail-policy
grep -q '^-n -i ' policy-operations
# An update during early boot must use the unmounted Fedora var store
# and release it even when the policy compiler returns an error.
mkdir -p sys/fs/selinux run
touch sys/fs/selinux/enforce fail-policy
if boot_guest; then echo "ignored early policy failure"; exit 1; fi
grep -q '^-S ./run/underlay-var.*lib/selinux -i ' policy-operations
[[ ! -e etc/underlay/kit-version && -z $(ls -A run) ]]
rm fail-policy
boot_guest
[[ -z $(ls -A run) ]]
touch var-mounted
mkdir -p run/systemd/system disk/usr/lib/systemd/system
touch disk/usr/lib/systemd/system/underlay-webcam.socket
rm etc/underlay/{kit-version,underlay.cil}
boot_guest
tail -1 policy-operations | grep -q '^-i '
grep -qx 'start --no-block underlay-webcam.socket' units
cmp etc/underlay/underlay.cil "$policy"
cmp etc/underlay/kit-version kit/version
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
cp kit/SHA256SUMS original
for archive in modules root; do
    grep -v "  $archive.tar.gz$" original > kit/SHA256SUMS
    if boot_guest; then echo "accepted missing $archive hash"; exit 1; fi
    [[ -s etc/underlay/kit-version && -s etc/underlay/modules-version ]]
done
cp original kit/SHA256SUMS
cp kit/modules.tar.gz modules-backup
echo corrupt >> kit/modules.tar.gz
if boot_guest; then echo "accepted corrupt modules"; exit 1; fi
[[ $(cat "disk/usr/lib/modules/$release/test.ko") == two ]]
cp modules-backup kit/modules.tar.gz
echo corrupt >> kit/root.tar.gz
if boot_guest; then echo "accepted corrupt kit"; exit 1; fi
[[ $(cat "disk/usr/lib/modules/$release/test.ko") == two ]]
rm pkgs/underlay-camera-*.gz
repack one
boot_guest
[[ ! -e "disk/usr/lib/modules/$release/updates/underlay/v4l2loopback.ko" ]]
[[ $(cat "disk/usr/lib/modules/$release/test.ko") == one ]]
# Simulate the guest's absolute links on an offline disk.
cd disk
current=$(readlink opt/underlay/current)
ln -sfn "/opt/underlay/releases/${current##*/}" opt/underlay/current
ln -sfn /opt/underlay/current/usr/lib/underlay/agent usr/lib/underlay/agent
"$guest/kit/remove" "$PWD" >/dev/null
[[ -L usr/lib/underlay/agent ]]
"$guest/kit/remove" "$PWD" --apply >/dev/null
[[ ! -L usr/lib/underlay/agent && ! -L opt/underlay/current ]]
grep -qx custom etc/environment.d/50-underlay.conf
[[ -e usr/lib/modules/old-underlay/keep ]]
echo "kit tests passed"
