#!/bin/zsh

set -euo pipefail

# Re-sign a built macOS (Catalyst) app after an unsigned archive.
die() {
    echo "[-] $*" >&2
    exit 1
}

pb() {
    /usr/libexec/PlistBuddy -c "$1" "$2"
}

APP_PATH="${1:-}"
[[ -n "$APP_PATH" && -d "$APP_PATH" ]] || die "app bundle not found: $APP_PATH"
[[ -n "${CODE_SIGNING_IDENTITY:-}" ]] || die "CODE_SIGNING_IDENTITY is required"
[[ -n "${EMBED_PROVISION_PROFILE:-}" && -f "$EMBED_PROVISION_PROFILE" ]] || die "provisioning profile not found: ${EMBED_PROVISION_PROFILE:-<unset>}"

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
PROJECT_ROOT=$(cd "$SCRIPT_DIR/../../.." && pwd)
SOURCE_ENTITLEMENTS_PATH="${ENTITLEMENTS_PATH:-${PROJECT_ROOT}/FlowDown/Resources/Entitlements/Entitlements-Catalyst.entitlements}"
[[ -f "$SOURCE_ENTITLEMENTS_PATH" ]] || die "entitlements file not found: $SOURCE_ENTITLEMENTS_PATH"

echo "[*] stripping existing signatures and profiles"
find "$APP_PATH" -name "_CodeSignature" -type d -prune -exec rm -rf {} + 2>/dev/null || true
find "$APP_PATH" -name "embedded.provisionprofile" -type f -exec rm -f {} + 2>/dev/null || true

BUNDLE_IDENTIFIER=$(pb "Print :CFBundleIdentifier" "${APP_PATH}/Contents/Info.plist")
[[ -n "$BUNDLE_IDENTIFIER" ]] || die "failed to read bundle identifier"

PROFILE_PLIST=$(mktemp)
RESOLVED_ENTITLEMENTS=$(mktemp)
trap 'rm -f "$PROFILE_PLIST" "$RESOLVED_ENTITLEMENTS"' EXIT
security cms -D -i "$EMBED_PROVISION_PROFILE" > "$PROFILE_PLIST"

PROFILE_APP_ID=$(pb "Print :Entitlements:application-identifier" "$PROFILE_PLIST")
PROFILE_TEAM_ID=$(pb "Print :Entitlements:com.apple.developer.team-identifier" "$PROFILE_PLIST")
PROFILE_GET_TASK_ALLOW=$(pb "Print :Entitlements:get-task-allow" "$PROFILE_PLIST")
[[ "$PROFILE_APP_ID" == "${PROFILE_TEAM_ID}.${BUNDLE_IDENTIFIER}" ]] || die "provisioning profile does not match ${BUNDLE_IDENTIFIER}"
[[ "$PROFILE_GET_TASK_ALLOW" == "false" ]] || die "provisioning profile allows debugging"

/usr/bin/sed \
    -e 's|$(APS_ENVIRONMENT)|production|g' \
    -e 's|$(CLOUDKIT_CONTAINER_ENVIRONMENT)|Production|g' \
    -e 's|$(CLOUDKIT_SYNC_CONTAINER_IDENTIFIER)|iCloud.'"${BUNDLE_IDENTIFIER}"'.sync|g' \
    "$SOURCE_ENTITLEMENTS_PATH" > "$RESOLVED_ENTITLEMENTS"
! /usr/bin/grep -Fq '$(' "$RESOLVED_ENTITLEMENTS" || die "unresolved build setting in entitlements"

/usr/libexec/PlistBuddy \
    -c "Add :application-identifier string ${PROFILE_APP_ID}" \
    -c "Add :com.apple.application-identifier string ${PROFILE_APP_ID}" \
    -c "Add :com.apple.developer.team-identifier string ${PROFILE_TEAM_ID}" \
    -c "Add :get-task-allow bool ${PROFILE_GET_TASK_ALLOW}" \
    -c "Add :com.apple.security.files.downloads.read-write bool true" \
    "$RESOLVED_ENTITLEMENTS"

# Managed entitlements the profile does not grant (e.g. PCC on Developer ID) prevent launch if signed in.
for ent in com.apple.developer.private-cloud-compute; do
    if pb "Print :${ent}" "$RESOLVED_ENTITLEMENTS" >/dev/null 2>&1 \
        && ! pb "Print :Entitlements:${ent}" "$PROFILE_PLIST" >/dev/null 2>&1; then
        echo "[*] profile does not grant ${ent}, removing it"
        pb "Delete :${ent}" "$RESOLVED_ENTITLEMENTS"
    fi
done

plutil -lint "$RESOLVED_ENTITLEMENTS"
cp "$EMBED_PROVISION_PROFILE" "${APP_PATH}/Contents/embedded.provisionprofile"

SCANNER="${SCRIPT_DIR}/apple-resign-scan.py"
[[ -f "$SCANNER" ]] || die "scanner not found: $SCANNER"

FILE_CANDIDATES=()
while IFS= read -r line; do
    FILE_CANDIDATES+=("$line")
done < <(python3 "$SCANNER" "$APP_PATH")
echo "[*] signing ${#FILE_CANDIDATES[@]} candidates"

KEYCHAIN_ARGS=()
[[ -z "${KEYCHAIN_DB:-}" ]] || KEYCHAIN_ARGS=(--keychain "$KEYCHAIN_DB")

for item_path in "${FILE_CANDIDATES[@]}"; do
    args=(--force --timestamp --generate-entitlement-der --strip-disallowed-xattrs --options runtime --sign "$CODE_SIGNING_IDENTITY" "${KEYCHAIN_ARGS[@]}")
    if [[ "$item_path" == *.app ]]; then
        args+=(--entitlements "$RESOLVED_ENTITLEMENTS")
    fi
    xattr -cr "$item_path" || true
    /usr/bin/codesign "${args[@]}" "$item_path"
done

/usr/bin/codesign --verify --deep --strict "${KEYCHAIN_ARGS[@]}" "$APP_PATH"
# macOS refuses to open an update that a sandboxed app without this entitlement has downloaded and unpacked.
/usr/bin/codesign --display --entitlements - --xml "$APP_PATH" | /usr/bin/grep -Fq com.apple.security.files.downloads.read-write \
    || die "the signed app lacks com.apple.security.files.downloads.read-write"
echo "[+] codesign completed for ${APP_PATH}"
