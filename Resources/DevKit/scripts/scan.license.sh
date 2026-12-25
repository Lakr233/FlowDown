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

# Directories of a package that no target of it compiles, so their licenses do not apply to the app:
# "checkout | directory | what is in it".
NOT_COMPILED=(
    "libpng|libpng/contrib|sample programs and tools, gregbook among them is GPL"
    "libpng|libpng/ci|libpng's own CI scripts"
    "zlib|zlib/contrib|bindings and tools of third parties, such as dotzlib for .NET"
)

# Succeeds only when the package's own manifest leaves the directory out of every target but the tests.
is_left_out() {
    swift package --package-path "$1" dump-package | python3 -c '
import json, sys

def covers(parent, path):
    return parent in ("", ".") or path == parent or path.startswith(parent + "/")

directory = sys.argv[1]
for target in json.load(sys.stdin)["targets"]:
    if target["type"] == "test":
        continue
    root = (target.get("path") or "Sources/" + target["name"]).strip("/")
    left_out = [entry.strip("/") for entry in target.get("exclude", [])]
    if root not in ("", "."):
        left_out = [root + "/" + entry for entry in left_out]
    if covers(directory, root) or covers(root, directory) and not any(covers(entry, directory) for entry in left_out):
        sys.exit("[-] target " + target["name"] + " compiles " + directory)
' "$2"
}

SKIPPED=()
for entry in "${NOT_COMPILED[@]}"; do
    IFS='|' read -r checkout directory contents <<<"$entry"
    package="$PACKAGE_CLONE_ROOT/checkouts/$checkout"
    [[ -d "$package/$directory" ]] || continue
    if is_left_out "$package" "$directory"; then
        echo "[*] skipping $checkout/$directory: $contents"
        SKIPPED+=(-o -path "$package/$directory" -prune)
    else
        echo "[-] $checkout/$directory may be compiled into the app, scanning it" >&2
    fi
done

# Sort with fixed collation and prune nested SwiftPM .build directories for reproducible output.
license_files() {
    find "$1" -name .build -prune "${SKIPPED[@]}" -o -name "$2" -type f -print0 | LC_ALL=C sort -z
}

LICENSE_OUTPUT="$PROJECT_ROOT/FlowDown/BundledResources/OpenSourceLicenses.md"
SCANNER_DIR=(
    "$PROJECT_ROOT/Frameworks"
    "$PROJECT_ROOT/Resources/AdditionalLicenses"
    "$PACKAGE_CLONE_ROOT/checkouts"
)

SCANNED=()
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
                SCANNED+=("$file")
            done
        done
        # What a package says about code it took from others, such as THIRD_PARTY_NOTICES.md or NOTICE.txt.
        # Some keep it in ACKNOWLEDGMENTS.md; without a copyright line that only lists contributors.
        for pattern in "*[Nn][Oo][Tt][Ii][Cc][Ee]*" "ACKNOWLEDG*"; do
            for file in ${(0)"$(license_files "$dir" "$pattern")"}; do
                [[ "${(L)file:e}" == (|txt|md|markdown) ]] || continue
                [[ "$pattern" != "ACKNOWLEDG*" ]] || grep -qi "copyright" "$file" || continue
                dir_name=$(basename "$(dirname "$file")")
                printf '\n\n## %s: Notices\n\n%s' "${PACKAGE_NAME_MAP[${(L)dir_name}]:-$dir_name}" "$(<"$file")"
                SCANNED+=("$file")
            done
        done
    done
    printf '\n'
} >"$LICENSE_OUTPUT"

for keyword in "GNU General Public License" "GNU Lesser General Public License" "GNU Affero General Public License"; do
    if grep -q "$keyword" "$LICENSE_OUTPUT"; then
        echo "[-] found incompatible license: $keyword" >&2
        grep -l "$keyword" "${SCANNED[@]}" >&2
        exit 1
    fi
done

echo "[+] completed successfully"
