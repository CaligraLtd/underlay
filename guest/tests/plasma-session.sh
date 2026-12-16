#!/bin/bash
# Source the login hook in a disposable home with a fake session launcher.
set -euo pipefail
guest=$(cd "$(dirname "$0")/../underlay-guest" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cd "$tmp"
export HOME=$tmp XDG_VTNR=1
unset WAYLAND_DISPLAY DISPLAY UNDERLAY_SESSION KWIN_USE_BUFFER_AGE
sed -e 's|/etc/underlay/session|./session|g' -e 's|/etc/os-release|./os-release|' \
    -e 's|$(id -u)|1000|' "$guest/underlay-session.sh" > login
cat > launch <<'MOCK'
#!/bin/sh
echo "$UNDERLAY_SESSION $1 ${KWIN_USE_BUFFER_AGE-unset}" > called
MOCK
chmod +x launch

check() {
    printf 'ID=%s\nVERSION_ID="%s"\n' "$1" "$2" > os-release
    echo "./launch /usr/bin/$3" > session
    sh -ec '. ./login; test -z "${UNDERLAY_SESSION+x}" && test "${KWIN_USE_BUFFER_AGE-unset}" = "$1"' sh "${KWIN_USE_BUFFER_AGE-unset}"
    grep -Fxq "1 /usr/bin/$3 $4" called
    rm called
}
check debian 13 startplasma-wayland 0
check debian 14 startplasma-wayland unset
check fedora 44 startplasma-wayland unset
check debian 13 start-hyprland unset
export KWIN_USE_BUFFER_AGE=1
check debian 13 startplasma-wayland 1
echo "Plasma session checks passed"
