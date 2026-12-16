#!/bin/bash
# Signed Hypervisor.framework tests on Apple Silicon. Only the libkrun
# object database is needed. Leave any existing vendor build untouched.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
source_tree=${1:-$root/target/vendor/src/libkrun}
rev=$(sed -n 's/^LIBKRUN_REV=\([0-9a-f]*\).*/\1/p' "$root/vendor/build.sh")
[[ $(uname -sm) == 'Darwin arm64' ]] || { echo "requires Apple Silicon" >&2; exit 1; }
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
git -C "$source_tree" archive "$rev" | tar -xf - -C "$tmp"
cd "$tmp"
git init -q
for patch in "$root"/patches/libkrun/*.patch; do
    git apply "$patch"
done
# The upstream macOS target runner ad-hoc signs each binary. Keep GPU and
# audio out of the test process and measure its memory ledger in isolation.
test_crate() {
    local package=$1
    shift
    cargo test --locked --release --lib -p "$package" --no-default-features --features blk,net -- "$@" --test-threads=1
}
test_crate krun-vmm
test_crate krun-devices virtio::balloon::
test_crate krun-vmm --ignored --nocapture --exact macos::vstate::tests::test_hvf_guest_ram_footprint | tee "$tmp/result"
grep -q 'test result: ok. 1 passed' "$tmp/result"
