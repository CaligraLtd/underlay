"""Exercise the actual app against a disposable APFS clone, with isolated defaults."""
import argparse
import json
import os
from pathlib import Path
import plistlib
import signal
import subprocess
import tempfile
import time
import uuid


def launch(binary, support, folder, condition, timeout=60):
    fifo = support / "control"
    state_path = folder / "platform-state.json"
    proc = subprocess.Popen([binary, "--start", "--background", "--windowed"],
                            env=dict(os.environ, UNDERLAY_SUPPORT=str(support), UNDERLAY_UI=str(fifo)))
    try:
        until = time.monotonic() + timeout
        while time.monotonic() < until and proc.poll() is None:
            if state_path.exists():
                state = json.loads(state_path.read_bytes())
                if condition(state):
                    return state
            time.sleep(.25)
        for log in ["app", "underlayd", "console"]:
            path = support / "Logs" / (log + ".log")
            if path.exists():
                print(path.read_text(errors="replace")[-1400:])
        raise RuntimeError(f"boot failed or timed out, exit={proc.poll()}")
    finally:
        if proc.poll() is None:
            proc.send_signal(signal.SIGTERM)
            proc.wait(timeout=30)


def test(app, base, work):
    bundle = work / "Test.app"
    subprocess.run(["cp", "-cR", app, bundle], check=True)
    contents = bundle / "Contents"
    binary = contents / "MacOS/Underlay"
    plist = contents / "Info.plist"
    info = plistlib.loads(plist.read_bytes())
    identifier = "io.github.seg6.underlay.test." + uuid.uuid4().hex
    info["CFBundleIdentifier"] = identifier
    plist.write_bytes(plistlib.dumps(info))
    support = work / "support"
    folder = support / "machines/fixture"
    folder.mkdir(parents=True)
    os.mkfifo(support / "control")
    config = dict(line.split("=", 1) for line in Path(str(base) + ".conf").read_text().splitlines() if "=" in line)
    machine = dict(id="fixture", name="Fixture", cpus=3, memoryMiB=3072, diskGiB=12, shares=[],
                   created="2026-01-01T00:00:00Z", kernelArguments=config["arguments"], distro=config["distro"])
    reference = work / "reference.raw"
    marker = b"underlay-reference".ljust(1 << 20, b"\0")
    reference.write_bytes(marker)
    machine["disks"] = [dict(path=str(reference), name="reference", format="raw", readOnly=True)]
    (folder / "machine.json").write_text(json.dumps(machine))
    disk = folder / "disk.img"
    subprocess.run(["cp", "-c", base, disk], check=True)
    subprocess.run(["defaults", "write", identifier, "machine", "fixture"], check=True)

    def sign():
        subprocess.run(["codesign", "-f", "-s", "-", bundle], check=True)

    try:
        # A previous build allowed disabling previews. The old value must
        # neither block a fresh capture nor delete it on the next launch.
        subprocess.run(["defaults", "write", identifier, "previews", "-bool", "false"], check=True)
        sign()
        before = disk.stat().st_ino
        state = launch(binary, support, folder, lambda s: s.get("active") and not s.get("pending"))
        assert disk.stat().st_ino != before and len(list((folder / "snapshots").glob("*.img"))) == 1
        preview = folder / "preview.png"
        saved = preview.read_bytes()
        assert saved.startswith(b"\x89PNG\r\n\x1a\n")
        log = support / "Logs/app.log"
        log.unlink(missing_ok=True)
        library = subprocess.Popen([binary, "--background"],
                                   env=dict(os.environ, UNDERLAY_SUPPORT=str(support),
                                            UNDERLAY_UI=str(support / "control")))
        try:
            until = time.monotonic() + 20
            while time.monotonic() < until and library.poll() is None:
                if log.exists() and "the library shows" in log.read_text(errors="replace"):
                    break
                time.sleep(.1)
            else:
                raise RuntimeError("library did not reopen")
            assert preview.read_bytes() == saved
            print("Preview saved and retained across library reopen with legacy previews=false", flush=True)
        finally:
            if library.poll() is None:
                library.terminate()
            library.wait(timeout=10)
        print("Existing disk upgraded and snapshot retained", state["active"], flush=True)
        # A new, internally consistent platform with an agent digest that
        # can never match triggers the real health timeout and fallback.
        manifest = contents / "Resources/platform.json"
        data = json.loads(manifest.read_bytes())
        data["agent"] = "0" * 64
        manifest.write_text(json.dumps(data))
        sign()
        prior = disk.stat().st_ino
        def working_again(state):
            if not state.get("failed") or state.get("pending"):
                return False
            # Verify the replacement VM actually connected after the reboot.
            log = (support / "Logs/app.log").read_text(errors="replace")
            return ("returning to the saved platform" in log and log.count("display channel: scanout") >= 2
                    and "agent: connected, protocol" in (support / "Logs/underlayd.log").read_text(errors="replace"))
        recovered = launch(binary, support, folder, working_again, 180)
        assert recovered["pinned"] == recovered["active"] == state["active"]
        assert disk.stat().st_ino == prior
        assert reference.read_bytes() == marker
        print("Failed update retained the original disk and pinned the previous platform", flush=True)
    finally:
        subprocess.run(["defaults", "delete", identifier], check=False)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("base", type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(dir="/tmp", prefix="ul-boot-") as tmp:
        test(args.app.resolve(), args.base.resolve(), Path(tmp))
