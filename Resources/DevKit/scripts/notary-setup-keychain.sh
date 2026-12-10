#!/bin/zsh

set -euo pipefail

# Decode/unlock signing keychain and emit signing identity + notary profile to GitHub output/env files.
die() {
    echo "[-] $*" >&2
    exit 1
}

emit() {
    [[ -z "$1" ]] || echo "$2=$3" >> "$1"
}

OUTPUT_FILE="${1:-}"
ENV_FILE="${2:-}"
PROJECT_ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
TOOLBOX_DIR="${PROJECT_ROOT}/.build/keychain"
KEYCHAIN_DB="${KEYCHAIN_DB:-}"
KEYCHAIN_PASSWORD="${KEYCHAIN_PASSWORD:-}"

if [[ -z "$KEYCHAIN_DB" ]]; then
    [[ -n "${NOTARY_TOOLBOX_ZIP_BASE64:-}" ]] || die "NOTARY_TOOLBOX_ZIP_BASE64 is not set"
    [[ -n "${NOTARY_TOOLBOX_PASSWORD:-}" ]] || die "NOTARY_TOOLBOX_PASSWORD is not set"

    mkdir -p "$TOOLBOX_DIR"
    ZIP_PATH="${TOOLBOX_DIR}/toolbox.zip"
    UNPACK_DIR="${TOOLBOX_DIR}/unpacked"
    rm -rf "$UNPACK_DIR"
    echo "${NOTARY_TOOLBOX_ZIP_BASE64}" | base64 -D > "$ZIP_PATH"
    unzip -qo "$ZIP_PATH" -d "$UNPACK_DIR"

    KEYCHAIN_PATH=$(find "$UNPACK_DIR" -type f -name "*.keychain*" | awk 'NR==1')
    [[ -n "$KEYCHAIN_PATH" ]] || die "no keychain file found after unpacking"
    KEYCHAIN_DB=$(realpath "$KEYCHAIN_PATH")
    KEYCHAIN_PASSWORD="$NOTARY_TOOLBOX_PASSWORD"
else
    [[ -n "$KEYCHAIN_PASSWORD" ]] || die "KEYCHAIN_PASSWORD is not set"
    KEYCHAIN_DB=$(realpath "$KEYCHAIN_DB")
fi

CURRENT_KEYCHAINS=()
while IFS= read -r line; do
    line=$(echo "$line" | tr -d '"' | xargs)
    [[ -n "$line" ]] && CURRENT_KEYCHAINS+=("$line")
done < <(security list-keychains -d user)
security list-keychains -d user -s "$KEYCHAIN_DB" "${CURRENT_KEYCHAINS[@]}"
security unlock-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN_DB"
security set-keychain-settings -t "${NOTARY_KEYCHAIN_TIMEOUT:-86400}" -l "$KEYCHAIN_DB"

DEVELOPER_ID_LINE=$(security find-identity -v -p codesigning "$KEYCHAIN_DB" | awk '/Developer ID Application/ && !n++')
CODE_SIGNING_IDENTITY=$(echo "$DEVELOPER_ID_LINE" | sed 's/.*"\(.*\)".*/\1/')
CODE_SIGNING_IDENTITY_HASH=$(echo "$DEVELOPER_ID_LINE" | awk '{print $2}')
CODE_SIGNING_TEAM=$(echo "$DEVELOPER_ID_LINE" | sed 's/.*(\(.*\)).*/\1/')
[[ -n "$CODE_SIGNING_IDENTITY" && -n "$CODE_SIGNING_IDENTITY_HASH" && -n "$CODE_SIGNING_TEAM" ]] \
    || die "failed to extract signing identity/team from keychain"

NOTARIZE_KEYCHAIN_PROFILE=$(
    security dump-keychain -r "$KEYCHAIN_DB" \
        | strings \
        | awk -F. '/com\.apple\.gke\.notary\.tool\.saved-creds/ && !n++ { print $NF }' \
        | tr -d '"'
)
[[ -n "$NOTARIZE_KEYCHAIN_PROFILE" ]] || die "failed to extract notary profile from keychain"

# Use hash as signing identity for deterministic behavior.
CODE_SIGNING_IDENTITY="$CODE_SIGNING_IDENTITY_HASH"

emit_pair() {
    emit "$OUTPUT_FILE" "$1" "$3"
    emit "$ENV_FILE" "$2" "$3"
}

emit_pair keychain_db KEYCHAIN_DB "$KEYCHAIN_DB"
emit_pair code_signing_identity CODE_SIGNING_IDENTITY "$CODE_SIGNING_IDENTITY"
emit_pair code_signing_team CODE_SIGNING_TEAM "$CODE_SIGNING_TEAM"
emit_pair notarize_keychain_profile NOTARIZE_KEYCHAIN_PROFILE "$NOTARIZE_KEYCHAIN_PROFILE"

echo "[+] keychain setup completed: ${KEYCHAIN_DB} (team ${CODE_SIGNING_TEAM}, profile ${NOTARIZE_KEYCHAIN_PROFILE})"
