#!/bin/bash
# Exercise Core Audio state handling without querying permissions or opening
# hardware. Use the existing vendor object database, never its working tree.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
source_tree=${1:-$root/target/vendor/src/libkrun}
rev=$(sed -n 's/^LIBKRUN_REV=\([0-9a-f]*\).*/\1/p' "$root/vendor/build.sh")
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cd "$tmp"
git -C "$source_tree" archive "$rev" | tar -xf -
for patch in "$root"/patches/libkrun/*.patch; do
    git apply "$patch"
done
# Two old upstream test modules depend on removed vhost-user and Null
# backends. Omit only those tests in this disposable source copy.
d=src/devices/src/virtio/snd
for file in "$d/stream.rs" "$d/audio_backends.rs"; do
    grep -qx 'mod tests {' "$file"
    sed -i '' '/^#\[cfg(test)\]$/,$d' "$file"
done
cargo test --locked -p krun-devices --lib --features snd coreaudio::tests
