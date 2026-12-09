#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd -P)"
BUILD_DIR="${GLINT_BUILD_DIR:-$ROOT_DIR/build}"
CONFIG="${1:-release}"
FLAGS=(--arch arm64)
case "$CONFIG" in
    release) FLAGS+=(-Xlinker -dead_strip) ;;
    debug) ;;
    *) echo "Usage: $0 [release|debug]" >&2; exit 2 ;;
esac
if [[ -n "${GLINT_SWIFT_BUILD_FLAGS:-}" ]]; then
    if [[ "$CONFIG" == release && -z "${GLINT_BUILD_DIR:-}" ]]; then
        echo 'Custom Release flags require an explicit GLINT_BUILD_DIR (separate from the distribution build).' >&2
        exit 2
    fi
    read -r -a EXTRA_FLAGS <<< "$GLINT_SWIFT_BUILD_FLAGS"
    FLAGS+=("${EXTRA_FLAGS[@]}")
fi
mkdir -p "$BUILD_DIR"
BUILD_DIR="$(cd "$BUILD_DIR" && pwd -P)"
if [[ -n "${GLINT_SWIFT_BUILD_FLAGS:-}" && "$CONFIG" == release && "$BUILD_DIR" -ef "$ROOT_DIR/build" ]]; then
    echo 'Custom Release builds must not target the distribution directory.' >&2
    exit 2
fi
# An explicit output directory isolates the SwiftPM cache as well as the bundle.
if [[ -n "${GLINT_BUILD_DIR:-}${GLINT_SWIFT_BUILD_FLAGS:-}" ]]; then
    FLAGS+=(--scratch-path "$BUILD_DIR/.swiftpm")
fi
APP_NAME=SamplePanel
APP_DIR="$BUILD_DIR/$APP_NAME.app"

# Distribution uses only Package.swift. Generate the IDE project separately when needed.
cd "$ROOT_DIR"
xcrun --find actool >/dev/null  # Requires full Xcode, not just the Command Line Tools.
xcrun swift build -c "$CONFIG" "${FLAGS[@]}"
BIN_PATH="$(xcrun swift build -c "$CONFIG" "${FLAGS[@]}" --show-bin-path)/$APP_NAME"

STAGE="$(mktemp -d "$BUILD_DIR/.samplepanel-bundle.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT
APP="$STAGE/$APP_NAME.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_PATH" "$APP/Contents/MacOS/$APP_NAME"
cp "$ROOT_DIR/Resources/Info.plist" "$APP/Contents/Info.plist"
cp "$ROOT_DIR/LICENSE" "$APP/Contents/Resources/LICENSE"
MIN_OS="$(plutil -extract LSMinimumSystemVersion raw "$APP/Contents/Info.plist")"
xcrun actool --compile "$APP/Contents/Resources" \
    --output-partial-info-plist "$STAGE/asset-info.plist" --output-format human-readable-text \
    --notices --warnings --platform macosx --minimum-deployment-target "$MIN_OS" \
    --target-device mac --app-icon AppIcon \
    "$ROOT_DIR/Resources/Assets.xcassets" "$ROOT_DIR/Resources/AppIcon.icon"
(cd "$STAGE" && /usr/libexec/PlistBuddy -c 'Merge asset-info.plist' "$APP/Contents/Info.plist")
[[ "$(lipo -archs "$APP/Contents/MacOS/$APP_NAME")" == arm64 ]]
BINARY_MIN_OS="$(vtool -show-build "$APP/Contents/MacOS/$APP_NAME" | awk '$1 == "minos" { print $2; exit }')"
if [[ "$BINARY_MIN_OS" != "$MIN_OS" ]]; then
    echo "Minimum macOS mismatch: binary=$BINARY_MIN_OS Info.plist=$MIN_OS" >&2
    exit 1
fi
if [[ "$CONFIG" == release ]]; then
    strip -x "$APP/Contents/MacOS/$APP_NAME"
fi
codesign --force --sign - --entitlements "$ROOT_DIR/Resources/Glint.entitlements" "$APP"
if [[ "$CONFIG" == release ]]; then
    "$ROOT_DIR/scripts/check-release-signature.sh" "$APP"
else
    codesign --verify --strict "$APP"
fi

# Don't disturb an existing build when compilation, packaging or signing fails.
rm -rf "$APP_DIR"
mv "$APP" "$APP_DIR"
echo "Built and verified: $APP_DIR"
