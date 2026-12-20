"""Exercise both sides of live sharing on a disposable copy of a base image.

python3 tests/live_shares.py path/to/base-arch.img Image kit [--vmm path/to/underlayd]
"""
import argparse
import os
from pathlib import Path
import runpy
import socket
import struct
import subprocess
import tempfile
import time

protocol = runpy.run_path(str(Path(__file__).with_name("platform.py")))
frame, bridge, reply = (protocol[k] for k in ("frame", "bridge", "reply"))
BIN = protocol["BIN"]


def run_guest(options, work, reboot):
    cmdline = next(line.partition("=")[2] for line in Path(str(options.base) + ".conf").read_text().splitlines()
                   if line.startswith("arguments="))
    cmd = [options.vmm, "--disk", work / "disk", "--kernel", options.kernel,
           "--cmdline", f"console=hvc0 {cmdline} rw quiet systemd.show_status=yes systemd.firstboot=off",
           "--cpus", "3", "--memory", "3072", "--display", "1280x720@60", "--live-shares",
           "--control", work / "control", "--exec", work / "exec.sock", "--console", work / "console",
           "--share-ro", f"underlay-kit={options.kit}"]
    if reboot:
        cmd += ["--share-ro", f"mac-added={work}/added"]
    else:
        cmd += ["--share", f"mac-data={work}/data"]

    def guest(command, check=True):
        return subprocess.run([BIN / "underlay", "-u", "root", "--", "sh", "-ec", command],
                              env=dict(os.environ, UNDERLAY_EXEC=str(work / "exec.sock")),
                              check=check, timeout=10, stdout=subprocess.PIPE, stderr=None if check else subprocess.DEVNULL, text=True)

    def update(name, mode, effective, status="ok", *extra):
        nonce = str(time.monotonic_ns())
        conn.sendall(bridge("share-live-v1", nonce, name, mode, *extra))
        response = reply(conn, "share-live-v1", nonce).split("\0")
        if response != [name, effective, status]:
            raise RuntimeError(f"{name} {mode}: {response}, expected {effective} {status}")

    with socket.socket(socket.AF_UNIX) as server:
        (work / "control").unlink(missing_ok=True)
        server.bind(str(work / "control"))
        server.listen(1)
        server.settimeout(10)
        vm = subprocess.Popen(cmd)
        try:
            with server.accept()[0] as conn:
                conn.sendall(frame(1, struct.pack("<II", 11, os.getpid())))
                for _ in range(120):
                    if vm.poll() is not None:
                        raise RuntimeError(f"VM exited with {vm.returncode}")
                    if guest("systemctl is-active --quiet underlay-shares", False).returncode == 0:
                        break
                    time.sleep(.25)
                else:
                    raise RuntimeError("guest startup timed out")
                if options.legacy:
                    update("data", "ro", "rw", "unavailable")
                    update("added", "ro", "off", "unavailable", str(work / "added"))
                    guest("echo kept >/mnt/mac/data/kept; test ! -e /mnt/mac/added/input")
                elif reboot:
                    update("data", "query", "off")
                    update("added", "query", "ro")
                    guest("if mountpoint -q /mnt/mac/data; then exit 1; fi; cat /mnt/mac/added/input; "
                          "test ! -e /run/underlay-shares/underlay-slot-0")
                else:
                    update("data", "query", "rw")
                    guest("systemd-run --quiet --unit=hold-share sh -ec "
                          "'exec 9>/mnt/mac/data/held; echo held >&9; exec sleep 60'; "
                          "for _ in $(seq 1 50); do test -s /mnt/mac/data/held && exit 0; sleep .1; done; exit 1")
                    update("data", "off", "rw", "busy")
                    update("data", "ro", "rw", "busy")
                    guest("systemctl stop hold-share; echo still-writable >/mnt/mac/data/kept")
                    update("data", "ro", "ro")
                    # Mount from scratch without -o ro. The host still rejects writes.
                    guest("umount /mnt/mac/data; mount -t virtiofs mac-data /mnt/mac/data; "
                          "if touch /mnt/mac/data/bad 2>/dev/null; then exit 1; fi")
                    update("data", "rw", "rw")
                    guest("echo written >/mnt/mac/data/output")
                    if (work / "data/output").read_text() != "written\n" or (work / "data/bad").exists():
                        raise RuntimeError("host permissions differ from guest observation")
                    # A second mount holds the FUSE session even after the first
                    # unmount. Host-side draining must reject the permission swap.
                    guest("mkdir /run/bind; mount --bind /mnt/mac/data /run/bind")
                    update("data", "off", "rw", "busy")
                    guest("umount /run/bind; mountpoint -q /mnt/mac/data")
                    # Make the remount fail after a successful downgrade.
                    guest("umount /mnt/mac/data; rmdir /mnt/mac/data; touch /mnt/mac/data")
                    update("data", "ro", "ro", "unmounted")
                    guest("rm /mnt/mac/data; systemctl restart underlay-shares; "
                          "mountpoint -q /mnt/mac/data; if touch /mnt/mac/data/bad 2>/dev/null; then exit 1; fi")
                    update("data", "off", "off")
                    update("data", "rw", "off", "unavailable")
                    # virtiofs may return from mount before FUSE_INIT comes back.
                    # Even a manually mounted, revoked tag must serve no files.
                    guest("systemctl restart underlay-shares; "
                          "if mountpoint -q /mnt/mac/data; then exit 1; fi; "
                          "if mount -t virtiofs mac-data /mnt/mac/data 2>/dev/null; then "
                          "if cat /mnt/mac/data/output 2>/dev/null || touch /mnt/mac/data/bad 2>/dev/null; then exit 1; fi; "
                          "umount /mnt/mac/data; fi")
                    guest("mkdir /mnt/mac/added; touch /mnt/mac/added/keep")
                    update("added", "ro", "off", "conflict", str(work / "added"))
                    guest("rm /mnt/mac/added/keep")
                    update("added", "ro", "ro", "ok", str(work / "added"))
                    guest("test \"$(cat /mnt/mac/added/input)\" = fixture")
                    nonce = "verify"
                    conn.sendall(bridge("shares-v1", nonce, "status", "added"))
                    if reply(conn, "shares-v1", nonce) != "mounted":
                        raise RuntimeError("live mount unconfirmed")
                    listing = (work / "exec.sock.shares").read_text()
                    if listing != f"added\t{work}/added\n":
                        raise RuntimeError(f"stale CLI listing: {listing}")
                    for i in range(4):
                        path = work / f"slot{i}"
                        path.mkdir()
                        update(path.name, "rw", "rw" if i < 3 else "off",
                               "ok" if i < 3 else "unavailable", str(path))
                conn.sendall(frame(4))
                # The temporary directory is removed on exit. Keep the final
                # service messages if shutdown stalls on either boot.
                try:
                    status = vm.wait(timeout=20)
                except subprocess.TimeoutExpired:
                    status = "timed out"
                if status:
                    phase = "reboot" if reboot else "initial boot"
                    console = work / "console"
                    tail = console.read_text(errors="replace")[-4096:] if console.exists() else ""
                    raise RuntimeError(f"guest shutdown after {phase} failed ({status})\n{tail}")
        finally:
            if vm.poll() is None:
                vm.kill()
                vm.wait()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("base", type=Path)
    parser.add_argument("kernel", type=Path)
    parser.add_argument("kit", type=Path)
    parser.add_argument("--vmm", type=Path, default=BIN / "underlayd")
    parser.add_argument("--legacy", action="store_true", help="expect static shares with an older guest kit")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(dir="/tmp", prefix="underlay-live-") as directory:
        work = Path(directory)
        subprocess.run(["cp", "-c", args.base, work / "disk"], check=True)
        for folder in ["data", "added"]:
            (work / folder).mkdir()
        (work / "added/input").write_text("fixture")
        run_guest(args, work, False)
        if args.legacy:
            print("Earlier guest retained its boot shares and rejected live edits")
        else:
            run_guest(args, work, True)
            print("Live share permissions, open files, remount recovery, additions and reboot passed")
