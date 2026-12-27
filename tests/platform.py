"""Run a disposable Linux guest with two virtual displays and private shares.

Run after dist/dev-build.sh on a Mac with a cached base and matching
kernel and guest kit. No physical display, input capture or network required.
"""
import argparse
from contextlib import ExitStack
import hashlib
import os
from pathlib import Path
import socket
import shutil
import struct
import subprocess
import tarfile
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
BIN = Path(os.environ.get("BIN", ROOT / "target/release"))


def frame(kind, payload=b""):
    return struct.pack("<IHH", len(payload), kind, 0) + payload


def display(slot, width, height, hz, enabled=True):
    return frame(5, struct.pack("<IIIIIHH", slot, enabled, width, height, hz, 510, 290))


def bridge(topic, *fields):
    return frame(15, bytes([len(topic)]) + topic.encode() + b"\0".join(f.encode() for f in fields))


def reply(conn, topic, nonce):
    prefix = bridge(topic, nonce)[8:] + b"\0"
    deadline = time.monotonic() + 10
    while time.monotonic() < deadline:
        conn.settimeout(deadline - time.monotonic())
        size, kind, _ = struct.unpack("<IHH", conn.recv(8, socket.MSG_WAITALL))
        payload = conn.recv(size, socket.MSG_WAITALL) if size else b""
        if kind == 15 and payload.startswith(prefix):
            return payload[len(prefix):].decode()
    raise TimeoutError(topic)


def exercise(vm, conn, work, args, proxy, lan, baseline):
    conn.sendall(frame(1, struct.pack("<II", 11, os.getpid())))
    env = dict(os.environ, UNDERLAY_EXEC=str(work / "exec.sock"))

    def guest(command, check=True):
        result = subprocess.run([BIN / "underlay", "-u", "root", "--", "sh", "-ec", command],
                              capture_output=True, timeout=15, text=True, env=env)
        if check and result.returncode:
            raise RuntimeError(f"Guest command failed: {command}: {result.stderr} {result.stdout}")
        return result

    def await_guest(condition):
        for _ in range(60):
            if vm.poll() is not None:
                raise RuntimeError(f"VM exited with {vm.returncode}")
            result = guest(condition, check=False)
            if result.returncode == 0:
                return
            time.sleep(0.25)
        raise RuntimeError(f"Timed out waiting for {condition}: {result.stderr}")

    await_guest("test -r /mnt/mac/read/input && mountpoint -q /mnt/mac/write")
    guest("test ! -d /sys/firmware/efi")
    if args.data_disks:
        await_guest("test -b /dev/disk/by-id/virtio-work && test -b /dev/disk/by-id/virtio-reference")
        guest("cd /dev/disk/by-id; test $(blockdev --getro virtio-reference) = 1; "
              "test $(blockdev --getro virtio-work) = 0; "
              "test $(head -c 9 virtio-reference) = reference; "
              "printf underlay | dd of=virtio-work conv=fsync; "
              "test $(head -c 8 virtio-work) = underlay")
        print("Writable qcow2 and read-only raw disks passed", flush=True)
    names = guest("cat /sys/class/input/input*/name").stdout.splitlines()
    for name in ("Underlay Pointer", "Underlay Mouse", "Underlay Trackpad"):
        if names.count(name) != 1:
            raise RuntimeError(f"Expected one {name} device, got {names}")
    if "Underlay Mouse Follows the Mac" in names:
        raise RuntimeError("Unexpected second mouse")
    print("One desktop pointer, raw trackpad and mouse verified", flush=True)
    actual = guest('. /etc/os-release; echo "$ID"').stdout.strip()
    if actual != args.distro and not (args.distro == "arch" and actual == "archarm"):
        raise RuntimeError(f"Expected {args.distro}, booted {actual}")
    kit = args.upgrade_from if baseline else args.kit
    if args.check_kit:
        guest("systemctl is-active --quiet underlay-kit.service; "
              "cat /etc/underlay/kit-version > /mnt/mac/write/version")
        if (work / "write/version").read_bytes() != (kit / "version").read_bytes():
            raise RuntimeError(f"Expected installed kit from {kit}")
    if args.upgrade_from:
        with tarfile.open(kit / "root.tar.gz") as root:
            expected = hashlib.sha256(root.extractfile("usr/lib/underlay/underlay-agent").read()).hexdigest()
        actual = guest("sha256sum /proc/$(systemctl show -p MainPID --value underlay-agent)/exe").stdout.split()[0]
        if expected != actual:
            raise RuntimeError(f"Running agent differs from {kit}")
        if baseline:
            guest("cp /etc/underlay/kit-version /root/upgrade-marker; "
                  "echo '# retained-local-setting' >> /etc/environment.d/50-underlay-mesa.conf; sync")
            print("Baseline kit and running agent verified", flush=True)
            return
        guest("cat /root/upgrade-marker > /mnt/mac/write/marker")
        if (work / "write/marker").read_bytes() != (args.upgrade_from / "version").read_bytes():
            raise RuntimeError("Missing or modified data from previous boot")
        guest("grep -qx '# retained-local-setting' /etc/environment.d/50-underlay-mesa.conf; "
              "test -x /opt/underlay/current/usr/lib/underlay/underlay-agent; "
              "test -L /usr/lib/underlay/underlay-agent; "
              "test -x /usr/bin/mac-open; test $(stat -Lc %a /opt/underlay/current) = 755")
        print("Upgrade, running agent and retained guest data verified", flush=True)
    guest('test "$(cat /mnt/mac/read/input)" = fixture; ! touch /mnt/mac/read/forbidden; '
          'echo written > /mnt/mac/write/output')
    if (work / "read/forbidden").exists() or (work / "write/output").read_text() != "written\n":
        raise RuntimeError("Share permissions or writeback failed")
    guest("for module in virtio_balloon usbip-core vhci-hcd uhid; do modprobe $module; done")
    print("Shared folders and guest modules passed", flush=True)

    if (work / "read/agent").exists():
        guest("install -m755 /mnt/mac/read/mount-shares /usr/lib/underlay/mount-shares; "
              "install -m755 /mnt/mac/read/agent /run/test-agent; "
              "mkdir -p /run/systemd/system/underlay-agent.service.d; "
              "printf '[Service]\nExecStart=\nExecStart=/run/test-agent\n' > "
              "/run/systemd/system/underlay-agent.service.d/test.conf; "
              "systemctl daemon-reload; systemd-run --on-active=1 systemctl restart underlay-agent")
        time.sleep(2)
        await_guest('test "$(readlink /proc/$(systemctl show -p MainPID --value underlay-agent)/exe)" = /run/test-agent')
    if args.suspend:
        if args.agent:
            guest("mkdir -p /run/systemd/system/systemd-suspend.service.d; "
                  "printf '[Service]\nExecStart=\nExecStart=/run/test-agent suspend\n' > "
                  "/run/systemd/system/systemd-suspend.service.d/test.conf; systemctl daemon-reload")
        # A quick round trip misses the old two-minute helper timeout.
        for origin, seconds in (("host", 125), ("guest", 1)):
            if origin == "host":
                conn.sendall(frame(12))
            else:
                guest("systemctl suspend --no-block")
            timeout = conn.gettimeout()
            deadline = time.monotonic() + 15
            while True:
                conn.settimeout(max(0.01, deadline - time.monotonic()))
                size, kind, _ = struct.unpack("<IHH", conn.recv(8, socket.MSG_WAITALL))
                if size:
                    conn.recv(size, socket.MSG_WAITALL)
                if kind == 13:
                    break
            conn.settimeout(timeout)
            print(f"Suspended from {origin} ({seconds}s)", flush=True)
            time.sleep(seconds)
            try:
                guest("test $(systemctl show -p MainPID --value systemd-suspend.service) -gt 0")
            finally:
                conn.sendall(frame(6))
            await_guest("systemctl is-active --quiet underlay-agent && "
                        "test $(systemctl show -p MainPID --value systemd-suspend.service) = 0")
            print("Resumed", flush=True)
    if args.check_kit:
        guest("modprobe v4l2loopback; test -e /sys/module/v4l2loopback; "
              "test -x /usr/lib/underlay/webcam; ldd /usr/lib/underlay/webcam")
        if args.distro == "fedora":
            guest('test "$(getenforce)" = Enforcing; '
                  'cmp /etc/underlay/underlay.cil /usr/share/underlay/underlay.cil')
            await_guest("systemctl is-active --quiet underlay-webcam.socket")
        print("Installed guest kit and camera module passed", flush=True)
    if args.agent or args.check_kit:
        conn.sendall(bridge("setup-v1", "test1", "none", "manual"))
        stage = reply(conn, "setup-v1", "test1")
        from usb import check_usb
        check_usb(work, guest)
        from share_mounts import check_mounts
        check_mounts(conn, guest, bridge, reply)
        print("Guest setup stage", stage, flush=True)
        if stage not in ("booting", "account", "ready", "starting"):
            raise RuntimeError(stage)

    if args.pointers:
        from pointers import check_pointers
        check_pointers(conn, guest, frame)
    if args.gamepads:
        from gamepads import check_gamepads
        check_gamepads(conn, guest, bridge)
    # Headless guests have no compositor polling DRM after hotplug.
    def modes():
        return guest("for p in /sys/class/drm/card*-Virtual-*; do "
                     'echo detect > "$p/status"; echo "$p $(cat "$p/status") $(head -1 "$p/modes")"; done').stdout.strip()

    # Send separate control messages within the 300 ms disconnect interval.
    # Require both ports to return, including when reverting to the old modes.
    for i in range(6):
        w, h, x, y = (1440, 900, 1920, 1080) if i % 2 == 0 else (1280, 720, 1600, 900)
        conn.sendall(display(0, w, h, 120))
        if i % 3:
            time.sleep(0.05)
        conn.sendall(display(1, x, y, 60))
        time.sleep(0.6)
        for _ in range(20):
            result = modes()
            if f"Virtual-1 connected {w}x{h}" in result and f"Virtual-2 connected {x}x{y}" in result:
                break
            time.sleep(0.2)
        else:
            raise RuntimeError(f"Overlapping display changes failed at step {i + 1}: {result}")
        print(result, flush=True)
    from display_hotplug import check_hotplug
    check_hotplug(conn, guest, display)
    if args.nested:
        guest("test -c /dev/kvm; test -r /dev/kvm; test -w /dev/kvm")
        print("Guest KVM present", flush=True)
        if args.kvm_probe:
            print(guest("install -m755 /mnt/mac/read/kvm-probe /run/kvm-probe; /run/kvm-probe").stdout.strip(), flush=True)
    if args.native_bridge:
        await_guest("grep -Eq '^[^[:space:]]+[[:space:]]+00000000[[:space:]]' /proc/net/route")
        print("Native vmnet bridge acquired a guest default route", flush=True)
    if lan:
        lan.verify(guest, await_guest, conn, bridge)
    if proxy:
        proxy.verify(guest, await_guest, conn, bridge)
    if args.memory:
        def footprint(stage):
            report = subprocess.check_output(["vmmap", "-summary", str(vm.pid)], text=True)
            print(stage, next(line for line in report.splitlines() if line.startswith("Physical footprint:")), flush=True)

        time.sleep(3)
        footprint("Before")
        for cycle in range(3):
            start = time.monotonic()
            guest("dd if=/dev/zero of=/dev/shm/load bs=1M count=1024 status=none")
            print(f"Write {cycle + 1} including guest command: {time.monotonic() - start:.3f}s", flush=True)
            footprint("Holding 1 GiB")
            guest("unlink /dev/shm/load")
            time.sleep(9)
            footprint("After 9 seconds")


def run(args, reclaim):
    base = args.support / f"base-{args.distro}.img"
    cmdline = next(line.split("=", 1)[1] for line in base.with_suffix(".img.conf").read_text().splitlines()
                   if line.startswith("arguments="))
    with tempfile.TemporaryDirectory(dir="/tmp", prefix="underlay-disk-") as tmp:
        disk = Path(tmp) / "test.img"
        subprocess.run(["cp", "-c", base, disk], check=True)
        if args.upgrade_from:
            boot(args, reclaim, disk, cmdline, baseline=True)
        boot(args, reclaim, disk, cmdline, baseline=False)


def boot(args, reclaim, disk, cmdline, baseline):
    kit = args.upgrade_from if baseline else args.kit
    kernel = args.upgrade_kernel if baseline and args.upgrade_kernel else args.kernel
    with tempfile.TemporaryDirectory(dir="/tmp", prefix="underlay-") as tmp, socket.socket(socket.AF_UNIX) as server, ExitStack() as cleanup:
        work = Path(tmp)
        for folder in ["read", "write"]:
            (work / folder).mkdir()
        if args.agent:
            shutil.copyfile(ROOT / "guest/underlay-guest/mount-shares", work / "read/mount-shares")
            shutil.copyfile(args.agent, work / "read/agent")
        (work / "read/input").write_text("fixture")
        server.bind(str(work / "control"))
        server.settimeout(15)
        server.listen(1)
        cmd = [args.vmm, "--disk", disk, "--kernel", kernel or args.support / "kernel/Image",
               "--cmdline", f"console=hvc0 {cmdline} rw quiet systemd.firstboot=off",
               "--cpus", "4", "--memory", "4096", "--display", "1280x720@120", "--display", "1600x900@60",
               "--control", work / "control", "--exec", work / "exec.sock", "--console", work / "console",
               "--share-ro", f"underlay-kit={kit}", "--share-ro", f"mac-read={work}/read",
               "--share", f"mac-write={work}/write"]
        cmd += ["--touchpad", "14000x8000"]
        if args.agent or args.check_kit:
            cmd += ["--usb", work / "usb.sock"]
        if args.data_disks:
            # Generate both images here. Never use a caller's disk for write tests.
            source = (ROOT / "host/Sources/Underlay/Disks.swift").read_text()
            script = work / "create.swift"
            script.write_text(source + '\ntry DiskImage.createQcow2(at: URL(fileURLWithPath: CommandLine.arguments[1]), bytes: 1 << 30)\n')
            subprocess.run(["swift", script, work / "work.qcow2"], check=True)
            (work / "reference.raw").write_bytes(b"reference".ljust(1 << 20, b"\0"))
            cmd += ["--data-disk", f"work=qcow2:{work}/work.qcow2",
                    "--data-disk-ro", f"reference=raw:{work}/reference.raw"]
        if args.kvm_probe:
            shutil.copyfile(args.kvm_probe, work / "read/kvm-probe")
        lan = None
        if args.native_bridge:
            helper = subprocess.Popen([args.native_helper, "--socket", work / "vmnet.sock",
                                       "--interface", args.native_bridge])
            def stop_helper():
                helper.terminate()
                try:
                    helper.wait(timeout=15)
                except subprocess.TimeoutExpired:
                    helper.kill()
                    helper.wait()
                    raise
            cleanup.callback(stop_helper)
            deadline = time.monotonic() + 35
            while not (work / "vmnet.sock").exists():
                if helper.poll() is not None or time.monotonic() >= deadline:
                    raise RuntimeError("The vmnet helper did not start")
                time.sleep(0.05)
            cmd += ["--bridge-socket", work / "vmnet.sock"]
        if args.bridge:
            from bridge import Bridge
            lan = Bridge(work / "bridge.sock")
            cleanup.callback(lan.stop)
            cmd += ["--bridge-socket", lan.path]
        proxy = None
        if args.network:
            from proxy import Proxy
            # A packaged VM should exercise the proxy that ships with it.
            bundled = args.vmm.with_name("gvproxy")
            proxy = Proxy(work, bundled if bundled.is_file() else ROOT / "target/vendor/prefix/bin/gvproxy")
            cleanup.callback(proxy.stop)
            proxy.start()
            cmd += ["--net", proxy.net, "--forward", proxy.api]
        if args.nested:
            cmd.append("--nested")
        if not reclaim:
            cmd.append("--no-reclaim-memory")
        print(f"Memory reclamation: {reclaim}", flush=True)
        with subprocess.Popen(cmd, env=dict(os.environ, RUST_LOG="warn")) as vm:
            try:
                with server.accept()[0] as conn:
                    try:
                        exercise(vm, conn, work, args, proxy, lan, baseline)
                    finally:
                        conn.sendall(frame(4))
            finally:
                try:
                    vm.wait(timeout=20)
                except subprocess.TimeoutExpired:
                    vm.kill()
                    raise
            if vm.returncode:
                raise RuntimeError(f"VM exited with {vm.returncode}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--distro", choices=("arch", "debian", "fedora", "ubuntu"), default="debian")
    parser.add_argument("--support", type=Path, default=Path.home() / "Library/Application Support/Underlay")
    parser.add_argument("--kit", type=Path, default=Path("/Applications/Underlay.app/Contents/Resources/kit"))
    parser.add_argument("--vmm", type=Path, default=BIN / "underlayd")
    parser.add_argument("--kernel", type=Path, help="override cached kernel with the kit’s matching Image")
    parser.add_argument("--upgrade-from", type=Path, help="first boot the disposable disk with this previous kit")
    parser.add_argument("--upgrade-kernel", type=Path, help="kernel for the previous kit if different")
    parser.add_argument("--check-kit", action="store_true", help="check the installed guest kit and virtual devices")
    parser.add_argument("--suspend", action="store_true", help="hold Linux suspend past two minutes, resume and repeat")
    parser.add_argument("--pointers", action="store_true", help="check pointer and DRM state on a guest with Python 3")
    parser.add_argument("--gamepads", action="store_true", help="exercise virtual pads on a guest with Python 3")
    parser.add_argument("--agent", type=Path, help="exercise a replacement Linux agent in the temporary guest")
    network = parser.add_mutually_exclusive_group()
    network.add_argument("--native-bridge", metavar="INTERFACE", help="connect the temporary guest to the LAN via vmnet")
    parser.add_argument("--native-helper", type=Path, default=BIN / "underlay-netd", help="signed vmnet helper")
    network.add_argument("--bridge", action="store_true", help="test DHCP, DNS, restart and localhost isolation over a private Unix socket")
    network.add_argument("--network", action="store_true", help="restart a temporary gvproxy and test port replay")
    parser.add_argument("--data-disks", action="store_true", help="attach and verify two disposable data disks")
    parser.add_argument("--nested", action="store_true", help="start Linux at EL2 and verify KVM")
    parser.add_argument("--kvm-probe", type=Path, help="run a Linux arm64 KVM test executable inside the nested guest")
    parser.add_argument("--memory", action="store_true", help="compare physical footprint with and without reclamation")
    options = parser.parse_args()
    if options.upgrade_kernel and not options.upgrade_from:
        parser.error("--upgrade-kernel requires --upgrade-from")
    if options.upgrade_from:
        if options.agent:
            parser.error("--upgrade-from must use the packaged agent")
        if (options.upgrade_from / "version").read_bytes() == (options.kit / "version").read_bytes():
            parser.error("upgrade kits must have distinct versions")
        options.check_kit = True
    if options.kvm_probe:
        options.nested = True
    run(options, True)
    if options.memory:
        run(options, False)
