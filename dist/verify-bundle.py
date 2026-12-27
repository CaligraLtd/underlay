#!/usr/bin/env python3
"""Read-only integrity check for a built app or a mounted release image."""
import argparse
import hashlib
import json
from pathlib import Path
import plistlib
import ssl
import subprocess
import sys

dist = Path(__file__).resolve().parent


def require(condition, message):
    if not condition:
        sys.exit(message)


def verify(app, host_only, release, dev=False):
    contents = app / "Contents"
    resources = contents / "Resources"
    helpers = contents / "Helpers"
    check = ["codesign", "--verify", "--strict"]
    if release:
        # Apple's code requirement language names certificates by SHA-1.
        cert = ssl.PEM_cert_to_DER_cert((dist / "release-signing.pem").read_text())
        check.append(f'-R=certificate leaf = H"{hashlib.sha1(cert).hexdigest()}"')
    subprocess.run([*check, "--deep", app], check=True)
    for name in ["underlayd", "underlay", "underlay-usb", "gvproxy", "underlay-netd"]:
        subprocess.run([*check, helpers / name], check=True)
    libraries = contents / "Frameworks"
    for name in ["libkrun.dylib", "libvulkan_kosmickrisp.dylib"]:
        require((libraries / name).is_file(), f"missing {name}")
    for library in libraries.glob("*.dylib"):
        subprocess.run([*check, library], check=True)

    info = plistlib.loads((contents / "Info.plist").read_bytes())
    identifier = "io.github.seg6.underlay.dev" if dev else "io.github.seg6.underlay"
    if dev:
        require(info["CFBundleName"] == "underlay-dev", "wrong development app name")
    require(info["CFBundleIdentifier"] == identifier, "wrong application identifier")
    for key in ["NSMicrophoneUsageDescription", "NSCameraUsageDescription", "NSAppleEventsUsageDescription"]:
        require(info.get(key, "").strip(), f"missing {key}")
    entitlements = subprocess.check_output(
        ["codesign", "-d", "--xml", "--entitlements", "-", helpers / "underlayd"], stderr=subprocess.DEVNULL
    )
    expected = plistlib.loads((dist / "underlayd.entitlements").read_bytes())
    require(plistlib.loads(entitlements) == expected, "wrong underlayd entitlements")
    entitlements = subprocess.check_output(
        ["codesign", "-d", "--xml", "--entitlements", "-", helpers / "underlay-netd"], stderr=subprocess.DEVNULL
    )
    expected = plistlib.loads((dist / "underlay-netd.entitlements").read_bytes())
    require(plistlib.loads(entitlements) == expected, "wrong underlay-netd entitlements")
    if host_only:
        return

    builder = resources / "builder"
    for name in ["Image.lzfse", "builder.img", "unlock.img", "build-image.sh", "import-image.sh"]:
        path = builder / name
        require(path.is_file() and path.stat().st_size, f"missing or empty {path}")
    platform = json.loads((resources / "platform.json").read_bytes())
    require(platform["schema"] == 1 and platform["architecture"] == "arm64", "unsupported platform")
    expected = {"builder/Image.lzfse", "builder/unlock.img", "builder/builder.img",
                "kit/release", "kit/install", "kit/version", "kit/modules.tar.gz", "kit/root.tar.gz", "kit/SHA256SUMS"}
    require(set(platform["files"]) == expected, "incomplete platform")
    for path in expected:
        require(hashlib.sha256((resources / path).read_bytes()).hexdigest() == platform["files"][path],
                f"platform mismatch in {path}")
    kit = resources / "kit"
    manifest = subprocess.check_output(
        ["shasum", "-a", "256", "release", "install", "version", "root.tar.gz", "modules.tar.gz"], cwd=kit
    )
    require(manifest == (kit / "SHA256SUMS").read_bytes(), "guest kit manifest mismatch")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("--host-only", action="store_true", help="development bundle without a guest")
    variant = parser.add_mutually_exclusive_group()
    variant.add_argument("--dev", action="store_true", help="local underlay-dev build")
    variant.add_argument("--release", action="store_true", help="require the published release signing certificate")
    args = parser.parse_args()
    try:
        verify(args.app, args.host_only, args.release, args.dev)
    except (OSError, ValueError, TypeError, KeyError, subprocess.CalledProcessError, plistlib.InvalidFileException) as error:
        sys.exit(str(error))
    print(f"verified {args.app}")
