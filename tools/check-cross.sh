#!/bin/sh
# Compile nanoui-tests for triples CI otherwise only builds as apps.
# windows-arm64 currently fails to type-check: #515. A successful compile
# of that triple, or a different error, fails this script so the wrapper
# cannot rot.
set -eu
root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
cd "$root"

mode=${1:-auto}
fail=0

want_windows=0
want_android=0
case "$mode" in
    auto)
        case "$(uname -s)" in
            Darwin) want_windows=1 ;;
            Linux) want_android=1 ;;
            MINGW*|MSYS*|CYGWIN*|Windows_NT) want_windows=1 ;;
        esac
        ;;
    windows|windows-arm64) want_windows=1 ;;
    android) want_android=1 ;;
    all) want_windows=1; want_android=1 ;;
    *) echo "usage: $0 [auto|windows|android|all]" >&2; exit 2 ;;
esac

expect_515() {
    log=$1
    if grep -q 'task_dialog.zig' "$log" && grep -q 'ptrCast increases pointer alignment' "$log"; then
        echo "cross: expected failure #515 (aarch64-windows-gnu test-bin needs @alignCast)"
        return 0
    fi
    return 1
}

if [ "$want_windows" -eq 1 ]; then
    echo "cross: test-bin -Dtarget=aarch64-windows-gnu"
    log=$(mktemp)
    if zig build test-bin -Dtarget=aarch64-windows-gnu --prefix zig-out/windows-arm64-tests -j1 >"$log" 2>&1; then
        echo "cross: aarch64-windows-gnu test-bin now compiles; drop the #515 wrapper in tools/check-cross.sh" >&2
        fail=1
    else
        if expect_515 "$log"; then
            :
        else
            cat "$log" >&2
            echo "cross: aarch64-windows-gnu test-bin failed for a reason other than #515" >&2
            fail=1
        fi
    fi
    rm -f "$log"
fi

if [ "$want_android" -eq 1 ]; then
    if [ -z "${ANDROID_HOME:-}${ANDROID_NDK_HOME:-}" ]; then
        echo "cross: skip aarch64-linux-android test-bin (no Android SDK/NDK)"
    else
        echo "cross: test-bin -Dtarget=aarch64-linux-android"
        if ! zig build test-bin -Dtarget=aarch64-linux-android --prefix zig-out/android-tests -j1; then
            echo "cross: aarch64-linux-android test-bin failed" >&2
            fail=1
        fi
    fi
fi

exit "$fail"
