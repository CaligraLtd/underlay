#!/bin/bash
# Exercise the Debian and Ubuntu package paths with no apt, VM or privileges.
set -euo pipefail
guest=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cd "$tmp"
mkdir -p etc/apt/sources.list.d usr/sbin run var/lib/dpkg/updates
# Keep the real distro/package selection and stop before service configuration.
sed -e '/^say()/,$d' -e 's|/etc/|./etc/|g' -e 's|/usr/sbin/|./usr/sbin/|g' \
    -e 's|/run/|./run/|g' -e 's|/var/lib/|./var/lib/|g' \
    "$guest/underlay-guest/setup-desktop" > setup
echo install_packages >> setup
cat > mocks <<'MOCK'
getent() { echo 'demo:x:1000:1000::/home/demo:/bin/bash'; }
systemctl() { echo "$*" >> calls; }
flock() { [[ $SCENARIO != busy ]]; }
sleep() { :; }
dpkg() {
    echo "dpkg $*" >> calls
    if [[ $1 == --audit && $SCENARIO == unpacked ]]; then echo "Unconfigured packages"; fi
    [[ $SCENARIO != broken && $SCENARIO != unrepairable ]]
}
apt-cache() {
    [[ $SCENARIO == configured ]] && echo 'release o=Debian Backports,n=trixie-backports,l=Debian Backports'
}
apt-get() {
    echo "$*" >> calls
    [[ $DEBIAN_FRONTEND == noninteractive && $* == *DPkg::Lock::Timeout=* ]] || return 91
    if [[ $SCENARIO != admin ]]; then
        ./usr/sbin/policy-rc.d
        [[ $? == 101 ]] || return 92
        cp ./usr/sbin/policy-rc.d saved
    fi
    if [[ ${!#} == update ]]; then
        [[ $* == *APT::Update::Error-Mode=any* ]] || return 93
        [[ $SCENARIO != offline ]] || return 100
        if [[ $SCENARIO == retry && ! -f retried ]]; then touch retried; return 100; fi
    elif [[ $SCENARIO == interrupted ]]; then
        bash -c 'kill -TERM "$PPID"'
    elif [[ $SCENARIO == unrepairable || $SCENARIO == failed ]]; then
        return 100
    elif [[ $SCENARIO == mesa && $* == *trixie-backports* ]]; then
        return 100
    fi
    return 0
}
MOCK
policy=usr/sbin/policy-rc.d
source_file=etc/apt/sources.list.d/underlay-backports.list
run_setup() {
    printf 'ID=%s\nVERSION_CODENAME=%s\n' "$1" "${4:-trixie}" >etc/os-release
    : >calls
    BASH_ENV="$PWD/mocks" SCENARIO="$2" bash setup "$3" demo
}
expect_failure() {
    if run_setup "$@"; then echo "Ignored failure in $2" >&2; exit 1; fi
    [[ ! -e $policy ]]
}

expect_failure ubuntu busy gnome
[[ ! -s calls ]]
expect_failure ubuntu offline gnome
[[ $(grep -c ' update$' calls) == 3 && $(grep -c ' install ' calls) == 0 ]]
expect_failure ubuntu failed plasma
grep -q kubuntu-desktop calls
expect_failure ubuntu interrupted gnome
grep -q daemon-reload calls

# Simulate a hard reset. A policy left on disk allows ordinary service
# starts and is cleaned up when setup resumes.
cp saved "$policy"
"./$policy"
touch var/lib/dpkg/updates/0000
run_setup ubuntu retry gnome
[[ ! -e $policy && $(grep -c ' update$' calls) == 2 ]]
grep -q '^dpkg .*--configure -a' calls
grep -q ubuntu-desktop-minimal calls
run_setup ubuntu broken plasma
grep -q -- '--fix-broken --no-remove' calls
expect_failure ubuntu unrepairable gnome
[[ $(grep -c ubuntu-desktop-minimal calls) == 0 ]]
rm var/lib/dpkg/updates/0000
run_setup debian unpacked plasma
grep -q '^dpkg .*--configure -a' calls
rm "$source_file"

# Neither existing service policies nor third-party sources belong to us.
echo custom > owner
ln -s ../../owner "$policy"
run_setup ubuntu admin gnome
[[ -L $policy && $(cat "$policy") == custom ]]
rm "$policy"
echo custom > etc/apt/sources.list.d/backports.list
run_setup debian configured gnome
[[ ! -f $source_file && $(grep -c ' update$' calls) == 1 ]]
grep -q gnome-core calls
grep -q -- '-t trixie-backports' calls
expect_failure debian mesa plasma
[[ $(grep -c ' update$' calls) == 2 ]]
grep -q kde-plasma-desktop calls
grep -q trixie-backports "$source_file"
[[ $(cat etc/apt/sources.list.d/backports.list) == custom ]]
run_setup debian current gnome sid
[[ $(grep -c trixie-backports calls) == 0 ]]
echo "apt desktop setup tests passed"
