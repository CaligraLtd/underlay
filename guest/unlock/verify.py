#!/usr/bin/env python3
"""Check both mkinitcpio images against the guest kit before signing."""
from pathlib import Path
import subprocess
import sys


def check(path, release, agent, builder):
    image = path.read_bytes()
    # mkinitcpio may prepend an uncompressed early CPIO archive. bsdtar
    # stops at its trailer, leaving the actual initramfs unread.
    if image.startswith(b"070701"):
        _, trailer, image = image.partition(b"TRAILER!!!\0")
        if not trailer:
            sys.exit(f"{path}: broken early archive")
        image = image.lstrip(b"\0")
    if not image.startswith(b"\x28\xb5\x2f\xfd"):
        sys.exit(f"{path}: expected a zstd-compressed initramfs")

    def read(name):
        return subprocess.check_output(["bsdtar", "-xOf", "-", name], input=image)

    files = set(subprocess.check_output(["bsdtar", "-tf", "-"], input=image).decode().splitlines())
    directory = f"usr/lib/modules/{release}/kernel/"
    required = {
        "init", "config", "usr/bin/cryptsetup", "usr/lib/underlay/underlay-agent",
        directory + "drivers/md/dm-crypt.ko",
        directory + "net/vmw_vsock/vmw_vsock_virtio_transport.ko",
    }
    if builder:
        hooks = 'HOOKS="underlay-image"'
        required.update({
            "hooks/underlay-image", "usr/bin/underlay-image", "usr/bin/underlay-encrypt",
            "usr/bin/underlay-loop", "usr/bin/underlay-copy",
            directory + "drivers/net/virtio_net.ko", directory + "drivers/block/loop.ko",
        })
    else:
        hooks = 'HOOKS="udev underlay-unlock"'
        required.update({"hooks/udev", "hooks/underlay-unlock"})
    if missing := required - files:
        sys.exit(f"{path}: missing {', '.join(sorted(missing))}")
    if hooks not in read("config").decode().splitlines():
        sys.exit(f"{path}: expected {hooks}")
    if read("usr/lib/underlay/underlay-agent") != agent:
        sys.exit(f"{path}: agent differs from the guest kit")


if __name__ == "__main__":
    kit, builder, unlock = map(Path, sys.argv[1:])
    release = (kit / "release").read_text().strip()
    agent = subprocess.check_output(["bsdtar", "-xOf", kit / "root.tar.gz", "usr/lib/underlay/underlay-agent"])
    check(builder, release, agent, True)
    check(unlock, release, agent, False)
