#!/bin/sh
# Exercise the builder's download and verification path without a VM or network.
set -eu
builder=$(cd "$(dirname "$0")/.." && pwd)/image/build-image.sh
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cd "$tmp"
cat > run <<'MOCK'
set -eu
log() { echo "$*" >> console; }
die() { log "$*"; exit 1; }
curl() {
    echo "$*" >> calls
    range= output= speed= seconds= limit= timeout=
    while [ "$#" -gt 1 ]; do
        case $1 in
            --range) range=$2; shift ;;
            --max-filesize) limit=$2; shift ;;
            --max-time) timeout=$2; shift ;;
            --speed-time) seconds=$2; shift ;;
            --speed-limit) speed=$2; shift ;;
            -o) output=$2; shift ;;
        esac
        shift
    done
    [ -n "$timeout" ] || return 1
    if [ -n "$range" ]; then
        [ "$range" = 0-262143 ] && [ "$limit" = 262144 ] && [ "$timeout" -le 5 ] || return 1
        [ "$scenario" != blocked ] || return 22
        case $1 in
            *ca.us.*) echo '200 262144' ;; # Server ignored Range.
            *tw2.*) echo '206 123' ;;      # Partial response.
            *de3.*) sleep 0.05; echo '206 262144' ;;
            *fr.*) sleep 0.2; echo '206 262144' ;;
            *) return 28 ;;
        esac
        return 0
    fi
    case "$1" in
        *.sig)
            echo "${1%.sig}" >"$output"
            if [ "$scenario" = missing ] && echo "$1" | grep -q de3; then return 22; fi ;;
        *)
            [ -n "$seconds" ] && [ -n "$speed" ] || return 1
            if [ "$scenario" = offline ] || { [ "$scenario" = stalled ] && echo "$1" | grep -q de3; }; then
                echo partial >"$output"
                return 28
            fi
            echo "$1" >>"$output" ;;
    esac
}
gpgv() {
    echo checked >> calls
    [ "$1" = --keyring ] && [ "$2" = /etc/underlay/archlinuxarm.gpg ] &&
        cmp -s "$3" "$4" && [ "$scenario" != invalid ]
}
MOCK
sed -n '/^arch_url=/p; /^TARBALL_URL=/p' "$builder" >> run
echo '[ -z "${custom:-}" ] || TARBALL_URL=$custom' >> run
sed -n '/^probe_arch()/,/^gpgv --keyring/p' "$builder" | sed 's@/mnt/@@g' >> run
echo 'echo extracted >> calls' >> run
attempt() {
    : >calls
    : >console
    scenario="$1" custom="${2:-}" "${TEST_SHELL:-sh}" run
}
archive=var/tmp/alarm.tar.gz
attempt fast
grep -q 'de3.mirror' "$archive"
grep -q checked calls
grep -q extracted calls
for failure in stalled missing; do
    attempt "$failure"
    grep -q 'fr.mirror' "$archive"
    [ "$(wc -l < "$archive")" -eq 1 ]
done
attempt blocked
grep -q 'os.archlinuxarm.org' "$archive"
if attempt offline; then echo "Ignored exhausted retries"; exit 1; fi
[ "$(grep -c -- '--speed-time' calls)" -eq 3 ]
if grep -qE 'checked|extracted' calls; then exit 1; fi
if attempt invalid; then echo "Accepted invalid signature"; exit 1; fi
grep -q checked calls
if grep -q extracted calls; then exit 1; fi
url='file:///share/local image.tar.gz'
attempt custom "$url"
[ "$(cat "$archive")" = "$url" ]
if grep -qE 'archlinuxarm.org|--range' calls || grep -q 'local image' console; then exit 1; fi
if attempt offline "$url"; then echo "Ignored custom URL failure"; exit 1; fi
if grep -q 'archlinuxarm.org' calls; then exit 1; fi
echo "Arch download tests passed"
