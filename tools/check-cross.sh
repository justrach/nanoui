#!/bin/sh
# Compile nanoui-tests for Android, which CI otherwise only builds as apps.
# (Windows on Arm's test binary is built in ci.yml directly: it needs no SDK.)
# Without an Android SDK this says so and skips; in CI that is a failure, so
# the check cannot silently stop running.
set -eu
root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
cd "$root"

if [ "$#" -gt 1 ] || [ "${1:-android}" != android ]; then
    echo "usage: $0 [android]" >&2
    exit 2
fi

# Where tools/android/apk.zig looks for the SDK; it names a missing NDK itself.
sdk=
for dir in "${ANDROID_HOME:-}" "${ANDROID_SDK_ROOT:-}" "${HOME:-}/Library/Android/sdk" "${HOME:-}/Android/Sdk"; do
    if [ -n "$dir" ] && [ -d "$dir" ]; then sdk=$dir; break; fi
done
if [ -z "$sdk" ]; then
    if [ -n "${CI:-}" ]; then
        echo "cross: no Android SDK in CI (set ANDROID_HOME): aarch64-linux-android test-bin was NOT checked" >&2
        exit 1
    fi
    echo "cross: SKIPPED aarch64-linux-android test-bin: no Android SDK (set ANDROID_HOME)" >&2
    exit 0
fi

echo "cross: test-bin -Dtarget=aarch64-linux-android"
zig build test-bin -Dtarget=aarch64-linux-android --prefix zig-out/android-tests -j1
echo "cross: ok"
