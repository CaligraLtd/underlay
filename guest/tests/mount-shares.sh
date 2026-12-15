#!/bin/bash
# Exercise the packaged shell script without mounts or privileges.
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
sed -e 's|/sys/fs/virtiofs|./devices|g' -e 's|/mnt/mac|./mac|g' \
    underlay-guest/mount-shares > "$tmp/mount-shares"
cd "$tmp"
mkdir -p devices/{0,1,2,3} mac/Existing
echo underlay-kit > devices/0/tag
echo mac-Existing > devices/1/tag
echo mac-Data > devices/2/tag
echo mac-../outside > devices/3/tag
cat > mocks <<'MOCK'
mountpoint() { [[ $2 == ./mac/Existing ]]; }
findmnt() { echo mac-Existing; }
mount() { echo "$*" >> attempts; return "$RESULT"; }
MOCK
run_mounts() { BASH_ENV="$PWD/mocks" RESULT="$1" bash mount-shares; }
if run_mounts 1; then echo "failure hidden"; exit 1; fi
[[ $(cat attempts) == "-t virtiofs -o nodev,nosuid mac-Data ./mac/Data" ]]
if run_mounts 0; then echo "unsafe tag accepted"; exit 1; fi
rm devices/3/tag
run_mounts 0
ln -s Existing mac/Link
echo mac-Link > devices/3/tag
if run_mounts 0; then echo "symlink accepted"; exit 1; fi
[[ $(wc -l < attempts) -eq 4 ]]
echo "mount-shares tests passed"
