#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$(mktemp -d /private/tmp/glint-tests.XXXXXX)"
trap 'rm -rf "$ROOT"' EXIT
mkdir -p "$ROOT/home" "$ROOT/tmp"
export HOME="$ROOT/home" CFFIXED_USER_HOME="$ROOT/home" TMPDIR="$ROOT/tmp/"
unset GLINT_UI_TEST_FIXTURE GLINT_UI_TEST_STATIC_INDEX GLINT_UI_TEST_PORT
# This runs only the normal test targets (no device-clocked test hooks).
if [[ $# == 0 ]]; then
    xcrun swift test -c debug --scratch-path "$ROOT/swiftpm"
    xcrun swift test -c release --scratch-path "$ROOT/swiftpm"
else
    xcrun swift test --scratch-path "$ROOT/swiftpm" "$@"
fi
