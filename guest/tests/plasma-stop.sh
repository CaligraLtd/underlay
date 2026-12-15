#!/bin/bash
# Exercise the KWin stop helper with no access to real guest processes.
set -euo pipefail
guest=$(cd "$(dirname "$0")/../underlay-guest" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cd "$tmp"
sed -e 's|/proc/self/cgroup|./group|' -e 's|/usr/bin/plasma-keyboard|./keyboard|' "$guest/stop-plasma-keyboard" > stop
ln -s "$(command -v sed)" sed
cat >pkill <<'MOCK'
#!/bin/sh
echo "pkill $*" >> calls
[ -f active ]
MOCK
cat >timeout <<'MOCK'
#!/bin/sh
echo "timeout $*" >> calls
exit 124
MOCK
chmod +x pkill timeout
invoke() { PATH="$tmp" /bin/sh stop; }
group=/user.slice/user-1000.slice/user@1000.service/session.slice/plasma-kwin_wayland.service
echo "0::$group" > group
invoke
touch keyboard
chmod +x keyboard
echo "0::/other.slice/unrelated.service" > group
invoke
echo "1:name=systemd:$group" > group
invoke
test ! -e calls
echo "0::$group" > group
invoke
echo "pkill --cgroup $group -x plasma-keyboard" > expected
cmp expected calls
touch active
: > calls
invoke
echo "timeout 1 pidwait --cgroup $group -x plasma-keyboard" >> expected
cmp expected calls
grep -Fxq 'ExecStop=-/usr/lib/underlay/stop-plasma-keyboard' "$guest/plasma-kwin-stop.conf"
echo "Plasma shutdown checks passed"
