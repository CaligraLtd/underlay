"""Smoke-test encryption with a clone of a cached Underlay base, on macOS.

python3 guest/tests/encrypted-image.py base-debian.img Image builder.img unlock.img kit
Requires target/release/{underlayd,underlay}. No network or user VM needed.
"""
import argparse
from contextlib import contextmanager, ExitStack
import os
from pathlib import Path
import secrets
import socket
import struct
import subprocess
import tempfile
import time
import uuid

BIN = Path(os.environ.get("BIN", Path(__file__).resolve().parents[2] / "target/release"))


@contextmanager
def boot(args, work, stage, credentials, extra):
    console = work / (stage + ".console")
    cmd = [BIN / "underlayd", "--disk", work / "disk", "--kernel", args.kernel,
           "--memory", "4096", "--cpus", "4", "--display", "1280x720@60", "--console", console, *extra]
    # Ephemeral test credentials through anonymous pipes. The file adapter
    # consumes one trailing newline, including for binary keys.
    with ExitStack() as stack:
        fds = []
        if stage == "build":
            read, write = os.pipe()
            stack.callback(os.close, read)
            with os.fdopen(write, "wb") as stream:
                stream.write(credentials["key"] + credentials["pass"])
            vm = subprocess.Popen(cmd, stdin=read)
        else:
            for option, secret in credentials.items():
                read, write = os.pipe()
                stack.callback(os.close, read)
                with os.fdopen(write, "wb") as stream:
                    stream.write(secret + b"\n")
                fds.append(read)
                cmd += [f"--disk-{option}-file", f"/dev/fd/{read}"]
            vm = subprocess.Popen(cmd, pass_fds=fds)
    try:
        yield vm, console
        if vm.wait(timeout=20):
            raise RuntimeError(f"{stage} failed")
    finally:
        if vm.poll() is None:
            vm.kill()
            vm.wait()
        log = console.read_bytes()
        for value in credentials.values():
            if value in log or value.hex().encode() in log:
                raise RuntimeError("Credential leaked to the console")


def unlock_bridge(server, volume, recovery):
    """Answer the same control messages as DiskLock, retrying a wrong key."""
    server.settimeout(15)
    conn, _ = server.accept()

    def send(kind, payload):
        conn.sendall(struct.pack("<IHH", len(payload), kind, 0) + payload)

    try:
        conn.settimeout(25)
        send(1, struct.pack("<II", 11, os.getpid()))
        for attempt, key in enumerate([secrets.token_bytes(64), recovery], start=1):
            while True:
                size, kind, _ = struct.unpack("<IHH", conn.recv(8, socket.MSG_WAITALL))
                data = conn.recv(size, socket.MSG_WAITALL) if size else b""
                if kind == 15 and data.startswith(b"\x04disk"):
                    break
            request, verb, uuid_text, number = data[5:].decode().split("\0")
            if (verb, uuid_text, number) != ("unlock", volume, str(attempt)):
                raise RuntimeError("Unexpected disk request")
            send(15, b"\x09disk-keys" + request.encode() + b"\0" + key.hex().encode())
        return conn
    except Exception:
        conn.close()
        raise


def exercise(args, work):
    share = work / "image"
    share.mkdir()
    subprocess.run(["cp", "-c", args.base, share / "source.img"], check=True)
    metadata = Path(str(args.base) + ".conf").read_text()
    (share / "machine.conf").write_text(metadata)
    disk = work / "disk"
    with disk.open("xb") as stream:
        stream.truncate(16 << 30)
    key = secrets.token_bytes(63) + b"\n"
    recovery = secrets.token_hex(24).encode()
    volume = str(uuid.uuid4())
    create = ["--initrd", args.builder, "--cmdline", f"console=hvc0 quiet underlay_encrypt={volume}",
              "--share-ro", f"image={share}"]
    with boot(args, work, "build", {"key": key, "pass": recovery}, create + ["--create-volume", volume]) as (vm, log):
        vm.wait(timeout=240)
        if b"underlay-encrypt: done" not in log.read_bytes():
            raise RuntimeError("Builder did not complete")
    with disk.open("rb") as stream:
        if stream.read(8) != b"LUKS\xba\xbe\x00\x02":
            raise RuntimeError("Expected LUKS2")
    # Present the encrypted disk to the builder again. It must refuse it
    # before requesting keys or writing any bytes.
    with boot(args, work, "reject", {}, create) as (vm, log):
        vm.wait(timeout=20)
        if b"must be a new blank disk" not in log.read_bytes():
            raise RuntimeError("Builder accepted an existing volume")

    lsm = next((s for s in metadata.split() if s.startswith("lsm=")), "")
    command = (f"console=hvc0 root=/dev/mapper/root rootfstype=ext4 cryptdevice=UUID={volume}:root:allow-discards "
               f"{lsm} quiet rw systemd.firstboot=off")
    for option, secret in [("key", key), ("pass", recovery)]:
        if option == "pass":
            os.truncate(disk, 20 << 30)
        sock = work / f"{option}.sock"
        extra = ["--initrd", args.unlock, "--cmdline", command, "--exec", sock,
                 "--share-ro", f"underlay-kit={args.kit}"]
        with ExitStack() as stack:
            credentials = {option: secret}
            if option == "pass":
                server = stack.enter_context(socket.socket(socket.AF_UNIX))
                server.bind(str(work / "control"))
                server.listen(1)
                extra += ["--control", work / "control", "--unlock-volume", volume]
                credentials = {}
            connections = stack.enter_context(ExitStack())
            vm, console = stack.enter_context(boot(args, work, option, credentials, extra))
            if option == "pass":
                # Keep the application endpoint open until Linux powers off.
                conn = unlock_bridge(server, volume, secret)
                connections.callback(conn.close)

            def guest(script):
                return subprocess.run([BIN / "underlay", "-u", "root", "--", "sh", "-ec", script],
                                      env=dict(os.environ, UNDERLAY_EXEC=str(sock)),
                                      capture_output=True, timeout=10)
            for _ in range(120):
                if vm.poll() is not None:
                    raise RuntimeError("Guest stopped before reporting its root")
                result = guest("dev=$(findmnt -nr -o MAJ:MIN /); cat /sys/dev/block/$dev/dm/uuid")
                if result.returncode == 0:
                    if f"CRYPT-LUKS2-{volume.replace('-', '')}-root" != result.stdout.decode().strip():
                        raise RuntimeError("Unexpected root device")
                    if option == "pass":
                        size = guest("df -B1 --output=size / | tail -1")
                        if int(size.stdout.strip()) < 18 << 30:
                            raise RuntimeError(f"Encrypted filesystem did not grow: {size.stdout!r}")
                    log = console.read_bytes()
                    if secret in log or secret.hex().encode() in log:
                        raise RuntimeError("Disk credential appeared in the console")
                    guest("systemctl poweroff")
                    break
                time.sleep(0.5)
            else:
                raise RuntimeError("Timed out waiting for encrypted root")
        print(f"{args.base.name} unlocked via {option}", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ["base", "kernel", "builder", "unlock", "kit"]:
        parser.add_argument(name, type=lambda s: Path(s).resolve(strict=True))
    with tempfile.TemporaryDirectory(dir="/tmp", prefix="underlay-encryption-") as directory:
        exercise(parser.parse_args(), Path(directory))
