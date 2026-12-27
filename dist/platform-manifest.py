"""Generate the signed boot payload inventory after assembling a standalone bundle."""
import hashlib
import json
from pathlib import Path
import sys
import tarfile


def digest(data):
    return hashlib.sha256(data).hexdigest()


def generate(resources, kernel):
    kit = resources / "kit"
    release = (kit / "release").read_text().strip()
    if f"Linux version {release} ".encode() not in kernel.read_bytes():
        raise ValueError("kernel and module releases differ")
    paths = ["builder/Image.lzfse", "builder/builder.img", "builder/unlock.img"]
    paths += ["kit/" + name for name in ("SHA256SUMS", "install", "modules.tar.gz", "release", "root.tar.gz", "version")]
    with tarfile.open(kit / "root.tar.gz") as root:
        agent = digest(root.extractfile("usr/lib/underlay/underlay-agent").read())
    manifest = dict(schema=1, architecture="arm64", release=release, agent=agent,
                    kernel=digest(kernel.read_bytes()), files={p: digest((resources / p).read_bytes()) for p in paths})
    (resources / "platform.json").write_text(json.dumps(manifest, sort_keys=True, indent=2) + "\n")


if __name__ == "__main__":
    generate(*map(Path, sys.argv[1:]))
