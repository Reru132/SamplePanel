#!/usr/bin/env bash
set -euo pipefail

if [[ $# != 1 || ! -d "$1/Contents" ]]; then
    echo "Usage: $0 path/to/SamplePanel.app" >&2
    exit 2
fi

codesign --verify --deep --strict "$1"
ENTITLEMENTS="$(codesign -d --xml --entitlements - "$1" 2>/dev/null)"
if [[ "$ENTITLEMENTS" == *'<key>com.apple.security.get-task-allow</key>'* ]]; then
    echo "Unexpected debugger entitlement in Release app: $1" >&2
    exit 1
fi
