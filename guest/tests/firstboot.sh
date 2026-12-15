#!/bin/bash
# Exercise the packaged firstboot with account and package operations
# replaced. No privileges or Linux VM required.
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
sed -e 's|/run/underlay|./run|g' -e 's|/var/lib/underlay|./state|g' \
    -e 's|/usr/lib/underlay/setup-desktop|mock_desktop|g' \
    -e 's|/proc/cmdline|./cmdline|g' -e 's|/etc/|./etc/|g' underlay-guest/firstboot > "$tmp/firstboot"
cd "$tmp"
mkdir run etc
touch etc/passwd
cat > mocks <<'MOCK'
getent() { return 1; }
useradd() { echo "$*" >> accounts; }
chpasswd() { cat >/dev/null; }
install() { return 0; }
clear() { return 0; }
mock_desktop() { echo "$*" >> attempts; echo "package error $RESULT" >&2; return "$RESULT"; }
MOCK
boot() { BASH_ENV="$PWD/mocks" RESULT="$1" bash firstboot </dev/null; }
printf 'demo\n0\nplasma\nsecret\n\n' > run/account
if boot 1; then echo "installer failure was lost"; exit 1; fi
[[ ! -e run/account && -f state/user-created && $(cat run/setup-stage) == failed ]]
[[ $(cat state/pending-desktop) == "plasma demo" ]]
[[ $(cat state/setup-desktop.log) == "package error 1" ]]
[[ $(ls -l state/setup-desktop.log) == -rw-------* ]]
if boot 2; then echo "failed retry reported success"; exit 1; fi
[[ $(cat state/setup-desktop.log) == "package error 2" ]]
boot 0
[[ ! -e state/setup-desktop.log && ! -e state/pending-desktop && $(cat run/setup-stage) == installed ]]
[[ $(wc -l < accounts) -eq 1 && $(grep -c '^plasma demo$' attempts) -eq 3 ]]
rm state/user-created
printf 'console\n0\n\nsecret\n\n' > run/account
boot 0
[[ -e state/user-created && $(wc -l < attempts) -eq 3 ]]
# A fresh process cannot replay the password. Re-entering the account
# must still install the chosen desktop, ignoring invalid options.
echo "underlay.setup=gnome-0 underlay.setup=bad-1" >cmdline
echo 'sleep() { :; }' >>mocks
rm state/user-created
BASH_ENV="$PWD/mocks" RESULT=0 bash firstboot <<'INPUT'
again
pw
pw
INPUT
[[ $(tail -1 attempts) == "gnome again" && -e state/user-created && ! -e run/account ]]
echo "firstboot tests passed"
