#!/bin/bash
# Pacman may retry downloads, never the system upgrade.
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
sed -e 's|/etc/systemd/system/|./|g' -e '/^say()/,$d' -e 's|/etc/os-release|./os-release|g' underlay-guest/setup-desktop > "$tmp/setup"
cp underlay-guest/desktop/hyprland/first-terminal "$tmp/"
cd "$tmp"
echo ID=archarm > os-release
echo install_packages >> setup
cat > mocks <<'MOCK'
getent() { echo 'demo:x:1000:1000::/home/demo:/bin/bash'; }
sleep() { :; }
pacman() {
    echo "$*" >> calls
    case "$1" in
        -Syuw) [[ $(grep -c -- -Syuw calls) -gt $FAILURES ]] ;;
        -Su) return "$INSTALL" ;;
        *) exit 99 ;;
    esac
}
MOCK
run() { : > calls; BASH_ENV="$PWD/mocks" FAILURES="$1" INSTALL="$2" bash setup plasma demo; }
run 1 0
[[ $(grep -c '^-Syuw .* plasma-desktop ' calls) == 2 ]]
[[ $(grep -c '^-Su .* plasma-desktop ' calls) == 1 ]]
grep -q plasma-login-manager calls
mkdir getty@tty1.service.d
echo "--autologin demo " > getty@tty1.service.d/50-underlay-autologin.conf
run 0 0
if grep -q plasma-login-manager calls; then exit 1; fi
if run 5 0; then exit 1; fi
[[ $(grep -c '^-Syuw ' calls) == 3 && $(wc -l < calls) -eq 3 ]]
if run 0 1; then exit 1; fi
[[ $(wc -l < calls) -eq 2 ]]
# A failed launch must leave the next session able to try again.
mkdir bin
cat >bin/kitty <<'KITTY'
#!/bin/sh
echo launch >> launches
[ -z "$FAIL" ] || exit 1
exec "$@"
KITTY
chmod +x bin/kitty
(
    export PATH="$PWD/bin:$PATH" XDG_STATE_HOME="$PWD/state directory" SHELL=/usr/bin/true
    if FAIL=1 sh first-terminal; then exit 1; fi
    [[ ! -e "$XDG_STATE_HOME/underlay-hello" ]]
    sh first-terminal
    [[ -e "$XDG_STATE_HOME/underlay-hello" ]]
    sh first-terminal
    [[ $(wc -l < launches) -eq 2 ]]
)
echo "Arch desktop setup tests passed"
