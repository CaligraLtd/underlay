#!/bin/ash
# Install Arch Linux ARM onto the VM's empty disk. The app supplies the
# kernel at boot and refreshes the matching kit before udev starts.
# The builder runs as root in its initramfs. The virtio-fs share holds:
#
#   /share/kit                the guest tools and kernel modules
#   /share/machine.conf       output for the host, as in import-image.sh
#   /share/image.conf         optional: settings below, as shell variables
#   /share/customize.sh       optional: run last, chrooted in the new system,
#                             with the share at /share (development images)
#   /share/import-image.sh    takes over when image.conf has DISTRO= set to
#                             anything but arch (import-image.sh here)
#
# The ALARM build system's key, which signs the tarball, is in the
# initramfs at /etc/underlay/archlinuxarm.gpg (archlinuxarm.asc here).
#
# Settings and their defaults:
#   DISK=/dev/vda  HOSTNAME=  USERNAME=  PASSWORD_HASH=  SSH_KEY=
#   EXTRA_PACKAGES=   from the repositories, for development images
#   ROOT_SSH_KEY=     lets that key log in as root, for development images
#   TARBALL_URL=http://os.archlinuxarm.org/os/ArchLinuxARM-aarch64-latest.tar.gz
# With no HOSTNAME, the tarball's stays. With no USERNAME, no user is made
# (the shipped image has none; underlay-guest makes one on first boot).
# Root stays locked either way. sshd, which the tarball enables, is left
# enabled only when a key is given (a development image); in the shipped
# image it is off, as on a fresh Arch install.
set -eu

log() { echo "underlay-image: $*" > /dev/console; }
die() { trap - EXIT; log "FAILED: $*"; sleep 2; poweroff -f; }
# A command that fails ends the script (set -e): say so on the console,
# where whoever started the build reads how it went, and power off.
trap 'rc=$?; [ "$rc" = 0 ] || die "The installer stopped unexpectedly (status $rc)."' EXIT

DISK=/dev/vda
HOSTNAME=
USERNAME=
PASSWORD_HASH=
SSH_KEY=
arch_url=http://os.archlinuxarm.org/os/ArchLinuxARM-aarch64-latest.tar.gz
TARBALL_URL=$arch_url
EXTRA_PACKAGES=
ROOT_SSH_KEY=

mkdir -p /share
grep -q " /share " /proc/mounts || mount -t virtiofs image /share || die "The installer could not reach the app's files."
# The builder's own copy of this script hands over to the checkout's, which
# dist/build-image.sh puts in the share, so a change here needs no new
# builder.
if [ -z "${UNDERLAY_IMAGE_SCRIPT:-}" ] && [ -f /share/build-image.sh ]; then
    UNDERLAY_IMAGE_SCRIPT=1 exec /bin/sh /share/build-image.sh
fi
[ -f /share/image.conf ] && . /share/image.conf
# Another distribution, or a disk image of the user's: see there.
[ "${DISTRO:-arch}" = arch ] || exec /bin/sh /share/import-image.sh

[ -f /share/kit/install ] || die "Missing guest kit. Rebuild the app with its guest tools."
rm -f /share/machine.conf

# Network: the VMM's network answers DHCP.
for i in /sys/class/net/*; do
    n=${i##*/}; [ "$n" = lo ] && continue
    ip link set "$n" up
    udhcpc -q -n -t 10 -i "$n" -s /usr/share/udhcpc/default.script >/dev/null && break
done

log "partitioning $DISK"
# Direct boot uses the entire virtio disk. kit-sync can grow this filesystem
# on later boots without rewriting a partition table.
mkfs.ext4 -F -q -L root "$DISK"
mkdir -p /mnt
mount "$DISK" /mnt

# Arch Linux ARM's redirector sometimes selects a distant mirror. Sample
# the first 256 KiB from it and a few hosts in the official mirrorlist.
# Only complete range responses qualify. Each successful probe prints
# one URL, giving the caller the candidates in completion order.
probe_arch() {
    reply=$(curl -fsSL --range 0-262143 --max-filesize 262144 --max-time 4 \
        -o /dev/null -w '%{http_code} %{size_download}' "$1" 2>/dev/null) || return 0
    [ "$reply" = "206 262144" ] && echo "$1"
    return 0
}

arch_mirrors() {
    probe_arch "$arch_url" &
    for mirror in de3 fr ca.us tw2; do
        probe_arch "http://$mirror.mirror.archlinuxarm.org/os/${arch_url##*/}" &
    done
    wait
}

fetch_arch() {
    url=$1
    shift
    # Keep the signature and archive together. Start fresh on failover so
    # two mirrors updating at different times can never mix their bytes.
    rm -f "$T" "$T.sig" "$T.hdr"
    curl -fsSL --connect-timeout 8 --max-time 20 "$@" -o "$T.sig" "$url.sig" &&
        curl -fsSL --connect-timeout 8 --max-time 3600 --speed-limit 65536 --speed-time 30 \
            "$@" -D "$T.hdr" -o "$T" "$url"
}

download_arch() {
    if [ "$TARBALL_URL" = "$arch_url" ]; then
        attempts=0
        for candidate in $(arch_mirrors); do
            log "downloading $candidate"
            fetch_arch "$candidate" && return 0
            log "Arch mirror failed or stalled, trying another."
            attempts=$((attempts + 1))
            [ "$attempts" -lt 2 ] || break
        done
        # The redirector also works on networks that block range requests.
        fetch_arch "$arch_url"
    else
        # Custom URLs include local file:// images. Never contact an
        # external mirror on their behalf or expose their URLs in logs.
        fetch_arch "$TARBALL_URL" --retry 2 --retry-max-time 60
    fi
}

log "downloading Arch Linux ARM"
mkdir -p /mnt/var/tmp
T=/mnt/var/tmp/alarm.tar.gz
# Read the response headers from the transfer itself. There is no separate
# HEAD request and no assumption that a mirror supplies Content-Length.
( while sleep 1; do
      [ -f "$T" ] || continue
      bytes=$(stat -c %s "$T" 2>/dev/null) || continue
      total=$(grep -i '^content-length:' "$T.hdr" 2>/dev/null | tail -1 | grep -o '[0-9]*') || total=
      log "downloaded $(( bytes >> 20 )) of $(( ${total:-0} >> 20 )) MiB"
  done ) &
watch=$!
downloaded=0
download_arch && downloaded=1
kill "$watch" 2>/dev/null || true
wait "$watch" 2>/dev/null || true
rm -f "$T.hdr"
[ "$downloaded" = 1 ] || die "Could not download Arch Linux ARM. Check that the Mac is online, then try again."
log "verifying"
gpgv --keyring /etc/underlay/archlinuxarm.gpg "$T.sig" "$T" 2>/dev/null || die "The Arch Linux ARM download has a bad signature, so it was not used."

log "extracting"
# The stock kernel's files in /boot are left out; its package is dropped
# from the database below. The guest has no boot loader.
bsdtar -xpf "$T" -C /mnt --exclude './boot/*' --exclude 'boot/*'
rm -f "$T" "$T.sig"

for d in proc sys dev run; do mount --rbind /$d /mnt/$d; done
mkdir -p /mnt/share && mount --bind /share /mnt/share
resolv=$(readlink /mnt/etc/resolv.conf || true)
rm -f /mnt/etc/resolv.conf
cp /etc/resolv.conf /mnt/etc/resolv.conf
chr() { chroot /mnt /usr/bin/env -i PATH=/usr/bin:/usr/sbin HOME=/root LANG=C.UTF-8 "$@"; }
# The stock list enables only the redirector, so one stalled download
# fails the whole transaction. With the direct mirrors on after it,
# pacman retries the file on the next server.
sed -i 's/^# Server = /Server = /' /mnt/etc/pacman.d/mirrorlist

log "updating"
chr pacman-key --init >/dev/null
chr pacman-key --populate archlinuxarm >/dev/null
# The host supplies the kernel. Leave no package that would reinstall the
# stock kernel and generate an unused initramfs on each upgrade.
if chr pacman -Qq linux-aarch64 >/dev/null 2>&1; then
    kmods=$(chr pacman -Qlq linux-aarch64 | grep -m1 '^/usr/lib/modules/[^/]*/$')
    chr pacman -Rdd --noconfirm --noscriptlet linux-aarch64 >/dev/null 2>&1
    rm -rf "/mnt${kmods:?}"
fi
# Firmware for hardware a virtual machine never has: over a gigabyte, and
# most of what the image would weigh. `pacman -S linux-firmware` brings it
# back for whoever passes a device through.
fw=$(chr pacman -Qq | grep '^linux-firmware' || true)
[ -n "$fw" ] && chr pacman -Rdd --noconfirm $fw >/dev/null
# Keep official system packages in one transaction. The app's kit is
# independent of pacman and includes no repository configuration.
chr pacman -Syu --noconfirm --needed mesa vulkan-virtio sudo terminus-font \
    systemd kmod tar gzip diffutils e2fsprogs $EXTRA_PACKAGES ||
    die "Could not update the system from Arch's mirrors. Try again."
# pacman-key leaves a gpg-agent running, which would keep /mnt busy.
chr gpgconf --homedir /etc/pacman.d/gnupg --kill all 2>/dev/null || true

log "installing Underlay's side"
chr sh /share/kit/install /share/kit || die "Could not install Underlay's tools in the system."

# Arch's Chromium launcher reads this path. Preserve administrator changes
# while keeping the default flags in sync with the kit.
if [ ! -e /mnt/etc/chromium-flags.conf ]; then
    ln -s /usr/share/underlay/chromium-flags.conf /mnt/etc/chromium-flags.conf
fi
# Avoid a boot-time wait for machinectl's unused raw image store.
chr systemctl --root=/ mask var-lib-machines.mount >/dev/null 2>&1
grep -qs '^FONT=' /mnt/etc/vconsole.conf || echo 'FONT=ter-v32n' >> /mnt/etc/vconsole.conf
if grep -qsE '^LANG=(C|POSIX)?$' /mnt/etc/locale.conf || [ ! -s /mnt/etc/locale.conf ]; then
    sed -i 's/^#\(en_US\.UTF-8 UTF-8\)/\1/' /mnt/etc/locale.gen
    grep -q '^en_US.UTF-8 UTF-8' /mnt/etc/locale.gen || echo 'en_US.UTF-8 UTF-8' >> /mnt/etc/locale.gen
    chr locale-gen >/dev/null
    echo 'LANG=en_US.UTF-8' > /mnt/etc/locale.conf
fi

# The kernel command line selects the root device. There are no additional
# mounts and a later encrypted copy may have a different filesystem UUID.
: > /mnt/etc/fstab

log "system"
[ -n "$HOSTNAME" ] && echo "$HOSTNAME" > /mnt/etc/hostname
chr passwd -l root >/dev/null
if chr id alarm >/dev/null 2>&1; then
    chr userdel -r alarm || die "Could not remove the distribution's default account."
fi
if [ -n "$USERNAME" ]; then
    chr useradd -m -G wheel,video,input,audio -s /bin/bash "$USERNAME"
    # root is locked: the user administers the system through sudo.
    echo "%wheel ALL=(ALL:ALL) ALL" > /mnt/etc/sudoers.d/10-wheel
    chmod 440 /mnt/etc/sudoers.d/10-wheel
    [ -n "$PASSWORD_HASH" ] && chr usermod -p "$PASSWORD_HASH" "$USERNAME"
    if [ -n "$SSH_KEY" ]; then
        mkdir -p "/mnt/home/$USERNAME/.ssh"
        echo "$SSH_KEY" > "/mnt/home/$USERNAME/.ssh/authorized_keys"
        chr chown -R "$USERNAME:$USERNAME" "/home/$USERNAME/.ssh"
        chmod 700 "/mnt/home/$USERNAME/.ssh"
    fi
fi
if [ -n "$ROOT_SSH_KEY" ]; then
    mkdir -p /mnt/root/.ssh
    echo "$ROOT_SSH_KEY" > /mnt/root/.ssh/authorized_keys
    chmod 700 /mnt/root/.ssh
fi
if [ -n "$SSH_KEY$ROOT_SSH_KEY" ]; then
    chr systemctl enable sshd.service >/dev/null 2>&1
else
    chr systemctl disable sshd.service >/dev/null 2>&1 || true
fi
if [ -x /share/customize.sh ]; then
    log "customizing"
    chr /share/customize.sh
fi
if [ -n "$resolv" ]; then
    rm -f /mnt/etc/resolv.conf
    ln -s "$resolv" /mnt/etc/resolv.conf
fi
# Each clone gets its own identity.
: > /mnt/etc/machine-id

umount /mnt/share
rmdir /mnt/share
# pacman's downloads; `pacman -Scc --noconfirm` answers its own question
# with no and keeps them.
rm -rf /mnt/var/cache/pacman/pkg/*
# Hand freed blocks (the tarball, pacman's downloads) back to the host, so
# the disk file holds only what the system uses and packs small.
fstrim /mnt >/dev/null 2>&1 || true
umount -R /mnt || { log "unmounting lazily"; umount -R -l /mnt; }
cat > /share/machine.conf <<CONF
distro=arch
name=Arch Linux ARM
arguments=root=$DISK rootfstype=ext4 rootwait
CONF
sync
log "done"
