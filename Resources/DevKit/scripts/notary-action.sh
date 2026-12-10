#!/bin/zsh

set -euo pipefail

die() {
    echo "[-] $*" >&2
    exit 1
}

OUTPUT_FILE="${1:-}"
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
PROJECT_ROOT=$(cd "$SCRIPT_DIR/../../.." && pwd)
cd "$PROJECT_ROOT"

ARCHIVE_PATH="${PROJECT_ROOT}/BuildArtifacts/FlowDown-macos.xcarchive"
RESULT_BUNDLE="${PROJECT_ROOT}/BuildArtifacts/macos-notary.xcresult"
APP_PATH="${ARCHIVE_PATH}/Products/Applications/FlowDown.app"
ZIP_OUTPUT="${NOTARIZE_ZIP_OUTPUT:?NOTARIZE_ZIP_OUTPUT is required}"

if [[ -z "${ENABLE_NOTARIZE:-}" ]]; then
    [[ "${GITHUB_REF:-}" == refs/tags/* ]] && ENABLE_NOTARIZE=1 || ENABLE_NOTARIZE=0
fi

for var in CODE_SIGNING_IDENTITY KEYCHAIN_DB NOTARY_PROVISION_PROFILE_PATH NOTARIZE_KEYCHAIN_PROFILE; do
    [[ -n "${(P)var:-}" ]] || die "${var} is required for notarization workflow"
done

"${SCRIPT_DIR}/select_newest_xcode.sh"
xcodebuild -downloadComponent MetalToolchain || true
"${SCRIPT_DIR}/resolve-packages.sh"
"${SCRIPT_DIR}/xcodebuild-archive-macos.sh"
[[ -d "$APP_PATH" ]] || die "app not found at $APP_PATH"

CODE_SIGNING_IDENTITY="$CODE_SIGNING_IDENTITY" \
KEYCHAIN_DB="$KEYCHAIN_DB" \
EMBED_PROVISION_PROFILE="$NOTARY_PROVISION_PROFILE_PATH" \
"${SCRIPT_DIR}/codesign-macos.sh" "$APP_PATH"

if [[ "$ENABLE_NOTARIZE" != "1" ]]; then
    echo "[+] notarization disabled; signed archive at ${ARCHIVE_PATH}"
    exit 0
fi

CODE_SIGNING_IDENTITY="$CODE_SIGNING_IDENTITY" \
NOTARIZE_KEYCHAIN_PROFILE="$NOTARIZE_KEYCHAIN_PROFILE" \
"${SCRIPT_DIR}/notarize-zip.sh" "$APP_PATH" "$ZIP_OUTPUT"

[[ -z "$OUTPUT_FILE" ]] || echo "zip_path=${ZIP_OUTPUT}" >> "$OUTPUT_FILE"
echo "[+] archive: ${ARCHIVE_PATH}"
echo "[+] xcresult: ${RESULT_BUNDLE}"
echo "[+] notarized zip: ${ZIP_OUTPUT}"
echo "[+] completed successfully"
