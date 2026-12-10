#!/bin/zsh

set -euo pipefail

die() {
    echo "[-] $*" >&2
    exit 1
}

ENV_FILE="${1:-}"
[[ -n "${NOTARY_TOOLBOX_PROVISION_PROFILE_BASE64:-}" ]] || die "NOTARY_TOOLBOX_PROVISION_PROFILE_BASE64 is required"

PROFILE_DIR="$HOME/Library/MobileDevice/Provisioning Profiles"
PROFILE_DIR_XCODE="$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"
mkdir -p "$PROFILE_DIR" "$PROFILE_DIR_XCODE"

RAW_PROFILE=$(mktemp)
PLIST_TMP=$(mktemp)
trap 'rm -f "$RAW_PROFILE" "$PLIST_TMP"' EXIT

echo "${NOTARY_TOOLBOX_PROVISION_PROFILE_BASE64}" | base64 -D > "$RAW_PROFILE"
security cms -D -i "$RAW_PROFILE" > "$PLIST_TMP"

PROFILE_NAME=$(/usr/libexec/PlistBuddy -c "Print :Name" "$PLIST_TMP")
[[ -n "$PROFILE_NAME" ]] || die "failed to read profile name"

PROFILE_PATH="${PROFILE_DIR}/NotaryToolbox.provisionprofile"
cp "$RAW_PROFILE" "$PROFILE_PATH"
cp "$RAW_PROFILE" "${PROFILE_DIR_XCODE}/NotaryToolbox.provisionprofile"
echo "[+] installed profile: ${PROFILE_NAME} -> ${PROFILE_PATH}"

if [[ -n "$ENV_FILE" ]]; then
    {
        echo "PROVISIONING_PROFILE_SPECIFIER=${PROFILE_NAME}"
        echo "NOTARY_PROVISION_PROFILE_NAME=${PROFILE_NAME}"
        echo "NOTARY_PROVISION_PROFILE_PATH=${PROFILE_PATH}"
    } >> "$ENV_FILE"
fi
