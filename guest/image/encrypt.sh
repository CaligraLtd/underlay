#!/bin/sh
# Install an existing, clean Underlay base into a new encrypted volume.
# /dev/vda is a brand new sparse disk. The only other disk is a read-only
# loop over the image share, never a user's installed machine.
set -eu

log() { echo "underlay-encrypt: $*" > /dev/console; }
fail() { log "FAILED: $*"; exit 1; }

uuid=$1
[ -n "$uuid" ] || fail "No volume ID."
# blkid returns 2 for an unrecognized volume, 8 for ambiguous signatures.
rc=0
blkid -p /dev/vda >/dev/null || rc=$?
[ "$rc" = 2 ] || fail "The destination must be a new blank disk."
modprobe loop
modprobe dm-crypt
modprobe vmw_vsock_virtio_transport
mkdir -p /share /src /mnt
mount -t virtiofs -o ro,nosuid,nodev,noexec image /share
loop=$(underlay-loop --find --show --read-only --partscan /share/source.img)
log "Checking the base system"
root=
for dev in "${loop}"p* "$loop"; do
    [ -b "$dev" ] || continue
    type=$(blkid -s TYPE -o value "$dev" 2>/dev/null || true)
    case "$type" in
        ext4) opts=noload ;;
        xfs) opts=norecovery ;;
        btrfs) opts=rescue=nologreplay,subvolid=5 ;;
        *) continue ;;
    esac
    mount -t "$type" -o "ro,nodev,nosuid,noexec,$opts" "$dev" /src || continue
    for sub in "" /root /@ /@rootfs; do
        if [ -f "/src$sub/usr/lib/os-release" ] || [ -f "/src$sub/etc/os-release" ]; then
            root=/src$sub
            break
        fi
    done
    [ -z "$root" ] || break
    umount /src
done
[ -n "$root" ] || fail "No supported base system was found."

log "Creating the LUKS2 volume"
/usr/lib/underlay/underlay-agent disk-create "$uuid" /dev/vda || fail "Could not create or verify both keys."
mkfs.ext4 -q -L root /dev/mapper/root
mount /dev/mapper/root /mnt
log "Copying the system"
# Preserve hard links, capabilities, ACLs and SELinux labels. Do not copy
# raw disk sectors or unallocated data from the base image.
copy() { underlay-copy -a --preserve=xattr "$1/." "$2/"; }
copy "$root" /mnt
# Fedora's separate subvolumes are siblings of /root at the top level.
# Flatten them into the encrypted ext4 filesystem without running the
# source's programs or mounting devices named in its fstab.
if [ "$type" = btrfs ] && [ -f "$root/etc/fstab" ]; then
    while read -r spec dir fs options rest; do
        case "$spec" in '#'*|'') continue ;; esac
        [ "$fs" = btrfs ] && [ "$dir" != / ] || continue
        case "$dir" in /boot|/var|/home|/usr|/opt|/srv) ;; *) fail "Unsupported base subvolume mount." ;; esac
        case ",$options," in
            *,subvol=*,*) sub=${options#*subvol=}; sub=${sub%%,*}; sub=${sub#/} ;;
            *) fail "No base subvolume specified." ;;
        esac
        case "$sub" in ''|*[!A-Za-z0-9_@-]*) fail "Invalid base subvolume." ;; esac
        [ ! -L "/mnt$dir" ] || fail "Invalid base mount point."
        mkdir -p "/mnt$dir"
        copy "/src/$sub" "/mnt$dir"
    done < "$root/etc/fstab"
fi
[ ! -L /mnt/etc ] && [ ! -L /mnt/etc/fstab ] || fail "Invalid base mount table."
echo '/dev/mapper/root / ext4 rw,relatime,x-systemd.growfs 0 1' > /mnt/etc/fstab
sync
umount /mnt
cryptsetup close root
umount /src
underlay-loop -d "$loop"
umount /share
sync
log "done"
