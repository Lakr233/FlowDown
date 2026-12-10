#!/bin/zsh

set -euo pipefail

PROJECT_ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
cd "$PROJECT_ROOT"
[[ -e .git && -d FlowDown.xcworkspace ]] || {
    echo "[-] could not find project root" >&2
    exit 1
}

VERSION_CONFIG="FlowDown/Configuration/Version.xcconfig"
# Targets carry $(inherited), so this file is the sole build number and agvtool cannot read it.
BUILD_NUMBER=$(sed -n 's/^CURRENT_PROJECT_VERSION = \([0-9][0-9]*\);$/\1/p' "$VERSION_CONFIG")
[[ -n "$BUILD_NUMBER" ]] || {
    echo "[-] could not read CURRENT_PROJECT_VERSION from $VERSION_CONFIG" >&2
    exit 1
}

NEW_BUILD_NUMBER=$((BUILD_NUMBER + 1))
sed -i '' "s/^CURRENT_PROJECT_VERSION = ${BUILD_NUMBER};$/CURRENT_PROJECT_VERSION = ${NEW_BUILD_NUMBER};/" "$VERSION_CONFIG"
echo "[+] incremented build number: ${BUILD_NUMBER} -> ${NEW_BUILD_NUMBER}"
