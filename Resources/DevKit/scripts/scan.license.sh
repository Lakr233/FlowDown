#!/bin/zsh

set -euo pipefail

PROJECT_ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
cd "$PROJECT_ROOT"
[[ -e .git && -d FlowDown.xcworkspace ]] || {
    echo "[-] could not find project root" >&2
    exit 1
}

if [[ -n $(git status --porcelain) && "${ALLOW_DIRTY:-0}" != "1" ]]; then
    echo "[-] git is not clean" >&2
    exit 1
fi

with_retry() {
    local attempt
    for attempt in 1 2 3; do
        if "$@"; then
            return 0
        fi
    done
    return 1
}

PACKAGE_CLONE_ROOT="${PROJECT_ROOT}/.build/license.scanner/dependencies"
# Drop previous checkouts so packages no longer pinned do not leak into the scan.
rm -rf "$PACKAGE_CLONE_ROOT/checkouts" "$PACKAGE_CLONE_ROOT/workspace-state.json"

echo "[*] resolving packages..."
with_retry xcodebuild -resolvePackageDependencies \
    -clonedSourcePackagesDirPath "$PACKAGE_CLONE_ROOT" \
    -workspace *.xcworkspace \
    -scheme FlowDown | xcbeautify
[[ -d "$PACKAGE_CLONE_ROOT/checkouts" ]] || {
    echo "[-] no package checkouts found" >&2
    exit 1
}

echo "[*] scanning licenses..."
typeset -A PACKAGE_NAME_MAP=(
    [listviewkit]="ListViewKit"
)
PACKAGE_RESOLVED="${PROJECT_ROOT}/FlowDown.xcworkspace/xcshareddata/swiftpm/Package.resolved"
if [[ -f "$PACKAGE_RESOLVED" ]]; then
    while IFS=$'\t' read -r identity repo_name; do
        [[ -n "${PACKAGE_NAME_MAP[$identity]:-}" ]] || PACKAGE_NAME_MAP[$identity]="$repo_name"
    done < <(python3 -c '
import json, sys
for pin in json.load(open(sys.argv[1])).get("pins", []):
    ident = pin.get("identity", "")
    repo = pin.get("location", "").rstrip("/").split("/")[-1].removesuffix(".git")
    if ident and repo:
        print(f"{ident}\t{repo}")
' "$PACKAGE_RESOLVED")
fi

# Sort with fixed collation and prune nested SwiftPM .build directories for reproducible output.
license_files() {
    find "$1" -name .build -prune -o -name "$2" -type f -print0 | LC_ALL=C sort -z
}

LICENSE_OUTPUT="$PROJECT_ROOT/FlowDown/BundledResources/OpenSourceLicenses.md"
SCANNER_DIR=(
    "$PROJECT_ROOT/Frameworks"
    "$PROJECT_ROOT/Resources/AdditionalLicenses"
    "$PACKAGE_CLONE_ROOT/checkouts"
)

{
    printf '# Open Source License\n\n'
    for dir in "${SCANNER_DIR[@]}"; do
        [[ -d "$dir" ]] || continue
        for pattern in "LICENSE*" "COPYING*"; do
            for file in ${(0)"$(license_files "$dir" "$pattern")"}; do
                [[ -n "$file" ]] || continue
                dir_name=$(basename "$(dirname "$file")")
                pkg_name="${PACKAGE_NAME_MAP[${(L)dir_name}]:-$dir_name}"
                # zstd is dual-licensed BSD/GPL (https://github.com/facebook/zstd/issues/3717); skip COPYING.
                [[ "$pattern" == "COPYING*" && "$pkg_name" == "zstd" ]] && continue
                printf '\n\n## %s\n\n%s' "$pkg_name" "$(<"$file")"
            done
        done
    done
    printf '\n'
} >"$LICENSE_OUTPUT"

for keyword in "GNU General Public License" "GNU Lesser General Public License" "GNU Affero General Public License"; do
    if grep -q "$keyword" "$LICENSE_OUTPUT"; then
        echo "[-] found incompatible license: $keyword" >&2
        exit 1
    fi
done

echo "[+] completed successfully"
