#!/bin/bash
# Make a small test-only LUKS2 root inside a disposable Arch ARM builder
# VM. The two fixed credentials are deliberately public fixtures.
set -euo pipefail
out=${1:?output fixture path}
[[ ! -e $out ]] || { echo "output already exists" >&2; exit 1; }
tmp=$(mktemp -d)
mapping=underlay-fixture-$$
cleanup() {
    if mountpoint -q "$tmp/root"; then umount "$tmp/root" || return; fi
    if [[ -n ${opened:-} ]]; then cryptsetup close "$mapping" || return; fi
    rm -rf "$tmp"
}
trap cleanup EXIT
truncate -s 96M "$tmp/image"
echo -n sample-passphrase > "$tmp/passphrase"
echo -n sample-key > "$tmp/key"
opts=(--pbkdf pbkdf2 --pbkdf-force-iterations 1000 --batch-mode --key-file "$tmp/key")
cryptsetup luksFormat --type luks2 --uuid 11111111-2222-3333-4444-555555555555 "${opts[@]}" "$tmp/image"
cryptsetup luksAddKey "${opts[@]}" "$tmp/image" "$tmp/passphrase"
cryptsetup open --key-file "$tmp/key" "$tmp/image" "$mapping"
opened=yes
mkfs.ext4 -q "/dev/mapper/$mapping"
mkdir "$tmp/root"
mount "/dev/mapper/$mapping" "$tmp/root"
(
    cd "$tmp/root"
    mkdir dev proc sys run bin sbin lib usr
    ln -s ../lib usr/lib
    cp -L /usr/lib/initcpio/busybox bin/
    cp -L /usr/lib/{ld-linux-aarch64.so.1,libcrypt.so.2,libc.so.6} lib/
    ln -s busybox bin/sh
    cat > sbin/init <<'INIT'
#!/bin/sh
echo "TEST-UNLOCK-SUCCESS" >/dev/console
/bin/busybox poweroff -f
INIT
    chmod +x sbin/init
)
umount "$tmp/root"
cryptsetup close "$mapping"
opened=
cp "$tmp/image" "$out"
