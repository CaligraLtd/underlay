#!/bin/sh
# Build the host locally, or one component at a time for the release cache.
set -eu
cd "$(dirname "$0")/.."
# For the oldest macOS the app runs on, as vendor/build.sh builds.
export MACOSX_DEPLOYMENT_TARGET=26.0
sdk=$(find /Library/Developer/CommandLineTools/SDKs -maxdepth 1 -name "MacOSX26*.sdk" 2>/dev/null | sort -V | tail -1)
[ -z "$sdk" ] || export SDKROOT="$sdk"

rust() {
    cargo build --locked --release -p underlayd -p underlay-cli
    # Every link drops the hypervisor entitlement.
    codesign -s - --entitlements dist/underlayd.entitlements -f target/release/underlayd
}

app() {
    swift build -c release --package-path host "$@"
}

case ${1:-dev} in
    dev)
        export CARGO_INCREMENTAL=1
        rust
        # The native driver can compile optimized files individually. Swift
        # Build currently forces whole-module compilation in release mode.
        if swift build --help-hidden | grep -q '^[[:space:]]*native[[:space:]]'; then
            app --build-system native -Xswiftc -no-whole-module-optimization -Xswiftc -incremental
        else
            app
        fi
        ;;
    rust) rust ;;
    swift) app ;;
    release) rust; app ;;
    *) echo "usage: $0 [dev|release|rust|swift]" >&2; exit 2 ;;
esac
