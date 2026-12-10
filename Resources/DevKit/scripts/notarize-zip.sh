#!/bin/zsh

set -euo pipefail

die() {
    echo "[-] $*" >&2
    exit 1
}

[[ $# -ge 2 ]] || die "usage: $0 <path-to-app> <output-zip-path>"
APP_PATH="$1"
OUTPUT_ZIP="$2"
APP_DIR=$(dirname "$APP_PATH")
APP_NAME=$(basename "$APP_PATH")

[[ -d "$APP_PATH" ]] || die "app path does not exist: $APP_PATH"
[[ "$APP_PATH" =~ \.app$ ]] || die "provided path is not a .app bundle: $APP_PATH"
for required in CODE_SIGNING_IDENTITY NOTARIZE_KEYCHAIN_PROFILE; do
    [[ -n "${(P)required:-}" ]] || die "missing required env: $required"
done

zip_app() {
    local dest_dir
    dest_dir=$(dirname "$1")
    mkdir -p "$dest_dir"
    local abs_out="$(cd "$dest_dir" && pwd)/$(basename "$1")"
    (cd "$APP_DIR" && ditto -c -k --keepParent "$APP_NAME" "$abs_out")
    [[ -f "$abs_out" ]] || die "failed to create zip at $1"
}

SUBMIT_TMP_DIR=$(mktemp -d)
trap 'rm -rf "$SUBMIT_TMP_DIR"' EXIT
SUBMIT_ZIP="${SUBMIT_TMP_DIR}/${APP_NAME%.app}-submit.zip"

echo "[*] zipping app for notarization: $SUBMIT_ZIP"
zip_app "$SUBMIT_ZIP"

echo "[*] submitting app for notarization"
SUBMIT_EXIT=0
SUBMIT_OUTPUT=$(xcrun notarytool submit "$SUBMIT_ZIP" \
    --keychain-profile "$NOTARIZE_KEYCHAIN_PROFILE" \
    --wait 2>&1) || SUBMIT_EXIT=$?
echo "$SUBMIT_OUTPUT"

SUBMISSION_ID=$(echo "$SUBMIT_OUTPUT" | awk '/id:/ { print $2; exit }')
fetch_notary_log() {
    if [[ -n "$SUBMISSION_ID" ]]; then
        echo "[*] fetching notarization log for submission: $SUBMISSION_ID"
        xcrun notarytool log "$SUBMISSION_ID" --keychain-profile "$NOTARIZE_KEYCHAIN_PROFILE" || true
    fi
}

if [[ "$SUBMIT_EXIT" -ne 0 ]]; then
    echo "[-] notarytool submit failed (exit ${SUBMIT_EXIT})"
    fetch_notary_log
    exit "$SUBMIT_EXIT"
fi
if [[ "$SUBMIT_OUTPUT" != *"status: Accepted"* ]]; then
    echo "[-] notarization failed or timed out"
    fetch_notary_log
    exit 1
fi
echo "[+] notarization accepted"

xcrun stapler staple "$APP_PATH"
xcrun stapler validate "$APP_PATH"
spctl --assess --type exec --verbose "$APP_PATH"
sleep 5

echo "[*] creating zip: $OUTPUT_ZIP"
zip_app "$OUTPUT_ZIP"
echo "[+] zip created at $OUTPUT_ZIP"
