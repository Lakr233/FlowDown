#!/bin/zsh

set -euo pipefail

# Archives FlowDown macOS (Catalyst) unsigned; signing is performed by codesign-macos.sh.
PROJECT_ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
[[ -e "$PROJECT_ROOT/FlowDown.xcworkspace" ]] || {
    echo "[-] FlowDown.xcworkspace not found at $PROJECT_ROOT" >&2
    exit 1
}
cd "$PROJECT_ROOT"

ARCHIVE_PATH="${PROJECT_ROOT}/BuildArtifacts/FlowDown-macos.xcarchive"
RESULT_BUNDLE="${PROJECT_ROOT}/BuildArtifacts/macos-notary.xcresult"
mkdir -p "${PROJECT_ROOT}/BuildArtifacts"

xcodebuild \
    -workspace FlowDown.xcworkspace \
    -scheme FlowDown \
    -configuration Release \
    -destination 'platform=macOS,variant=Mac Catalyst' \
    archive \
    -archivePath "$ARCHIVE_PATH" \
    -resultBundlePath "$RESULT_BUNDLE" \
    CODE_SIGN_STYLE=Manual \
    CODE_SIGNING_ALLOWED=NO \
    CODE_SIGNING_REQUIRED=NO \
    CODE_SIGN_IDENTITY="" \
    PROVISIONING_PROFILE_SPECIFIER="" \
    -skipPackagePluginValidation \
    -skipMacroValidation \
    | xcbeautify --is-ci --disable-colored-output --disable-logging

echo "[+] archive generated at $ARCHIVE_PATH"
echo "[+] xcresult at $RESULT_BUNDLE"
