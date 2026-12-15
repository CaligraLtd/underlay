#!/bin/bash
# Builds the Linux side of a release in an Arch Linux ARM container: the
# kernel package, the guest packages, and the image builder with the
# kernel it boots. For a machine that is not Arch Linux ARM itself, a
# release runner for one.
#
#   guest/build.sh container           # on the host: makes the image "alarm"
#   guest/build.sh kernel|packages     # inside it, as root
#
# Inside, the checkout is at /src (read only is enough) and results go to
# /out:
#
#   docker run --rm -v "$PWD":/src:ro -v "$PWD/out":/out alarm /src/guest/build.sh kernel
#   docker run --rm -v "$PWD":/src:ro -v "$PWD/out":/out alarm /src/guest/build.sh packages
#
# kernel writes /out/kernel/linux-underlay-*.pkg.tar.*, and does nothing if
# one is there. packages needs it, and writes /out/pkgs/ (what the app
# uses for its kit), /out/Image, /out/builder.img and /out/unlock.img.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
TARBALL_URL=${TARBALL_URL:-http://os.archlinuxarm.org/os/ArchLinuxARM-aarch64-latest.tar.gz}

container() {
    local tmp
    tmp=$(mktemp -d)
    curl -fsSL -o "$tmp/root.tar.gz" "$TARBALL_URL"
    curl -fsSL -o "$tmp/root.tar.gz.sig" "$TARBALL_URL.sig"
    gpg --dearmor < "$here/image/archlinuxarm.asc" > "$tmp/key.gpg"
    gpgv --keyring "$tmp/key.gpg" "$tmp/root.tar.gz.sig" "$tmp/root.tar.gz"
    docker import "$tmp/root.tar.gz" alarm
    rm -rf "$tmp"
}

# The container as a build machine: current packages, the tools, and the
# sources where the unprivileged user makepkg insists on can write.
setup() {
    # pacman's own sandbox and its free space check need more of the
    # kernel than a container gives.
    sed -i -e 's/^CheckSpace/#CheckSpace/' -e '/^\[options\]/a DisableSandbox' /etc/pacman.conf
    pacman-key --init
    pacman-key --populate archlinuxarm
    # The stock kernel and its firmware are nothing to a container, and
    # linux-underlay takes the kernel's place.
    pacman -Rdd --noconfirm linux-aarch64 linux-firmware 2>/dev/null || true
    pacman -Syu --noconfirm --needed base-devel git rust bc kmod inetutils python xmlto docbook-xsl \
        mkinitcpio cryptsetup e2fsprogs gnupg libarchive curl iproute2 util-linux zstd qemu-img
    echo "MAKEFLAGS=\"-j$(nproc)\"" >> /etc/makepkg.conf
    mkdir -p /build /out
    (cd /src && cp -r Cargo.toml Cargo.lock rustfmt.toml crates guest /build/)
    chown -R alarm: /build
}

kernel_package() {
    local recipe=$here/kernel/PKGBUILD version
    version=$(sed -n 's/^pkgver=//p' "$recipe")-$(sed -n 's/^pkgrel=//p' "$recipe")
    set -- /out/kernel/linux-underlay-"$version"-aarch64.pkg.tar.*
    [[ $# == 1 && -f $1 ]] || { echo "expected one kernel $version" >&2; return 1; }
    echo "$1"
}

kernel() {
    mkdir -p /out/kernel
    local k
    if k=$(kernel_package 2>/dev/null) && [[ -f ${k/linux-underlay-/linux-underlay-headers-} ]]; then
        echo "kernel: already built"
        return
    fi
    setup
    (cd /build/guest/kernel && runuser -u alarm -- makepkg --noconfirm)
    cp /build/guest/kernel/linux-underlay-*.pkg.tar.* /out/kernel/
}

packages() {
    local k headers
    k=$(kernel_package)
    headers=${k/linux-underlay-/linux-underlay-headers-}
    [[ -f $headers ]] || { echo "missing $headers" >&2; exit 1; }
    setup
    (cd /build/guest/underlay-agent && runuser -u alarm -- makepkg --noconfirm)
    # Files only: what it depends on is for the guest to have, not the builder.
    (cd /build/guest/underlay-guest && runuser -u alarm -- makepkg --noconfirm --nodeps)
    # Build against the exact kernel that will be shipped. Extract its
    # headers privately so the build host needs no kernel packages.
    (
        cd /build/guest/underlay-camera
        bsdtar -xf "$headers" usr/lib/modules
        set -- "$PWD"/usr/lib/modules/*/build
        [[ $# == 1 && -d $1 ]]
        runuser -u alarm -- env KDIR="$1" makepkg --noconfirm --nodeps
    )
    rm -rf /out/pkgs && mkdir -p /out/pkgs
    cp "$k" /build/guest/underlay-{agent,guest,camera}/*.pkg.tar.* /out/pkgs/
    # The builder's initramfs holds this kernel's modules.
    pacman -U --noconfirm "$k"
    bsdtar -xf /out/pkgs/underlay-agent-*.pkg.tar.* -C / usr/lib/underlay/underlay-agent
    /build/guest/image/make-builder.sh /out/builder.img
    /build/guest/unlock/build.sh /out/unlock.img
    bsdtar -xOf "$k" boot/Image > /out/Image
    (cd /out && sha256sum Image builder.img unlock.img pkgs/*.pkg.tar.* > SHA256SUMS)
    ls -la /out /out/pkgs
}

case "${1:-}" in
    container | kernel | packages) "$1" ;;
    *) sed -n '2,18p' "$0" >&2; exit 2 ;;
esac
