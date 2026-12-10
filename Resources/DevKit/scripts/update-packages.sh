#!/bin/zsh

set -euo pipefail

cd "$(dirname "$0")/../../.."

WORKSPACE="${WORKSPACE:-FlowDown.xcworkspace}"
SCHEME="${SCHEME:-FlowDown}"

# Xcode re-resolves from SourcePackages workspace state, so drop cached workspace-state.json too.
typeset -a source_packages=(
    "${CI_DERIVED_DATA_PATH:+${CI_DERIVED_DATA_PATH}/SourcePackages}"
    "${DERIVED_DATA:+${DERIVED_DATA}/SourcePackages}"
    /private/tmp/flowdown-deriveddata/SourcePackages
    "$HOME"/Library/Developer/Xcode/DerivedData/FlowDown-*/SourcePackages(N)
)
for dir in "${(@u)source_packages}"; do
    [[ -n "$dir" && -f "$dir/workspace-state.json" ]] || continue
    echo "[+] clearing cached package state in $dir"
    rm -f "$dir/workspace-state.json"
done

echo "[+] upgrading workspace packages..."
rm -f "FlowDown.xcworkspace/xcshareddata/swiftpm/Package.resolved"
xcodebuild \
    -workspace "$WORKSPACE" \
    -scheme "$SCHEME" \
    -derivedDataPath "${DERIVED_DATA:-/private/tmp/flowdown-deriveddata}" \
    -resolvePackageDependencies \
    | xcbeautify --is-ci --disable-colored-output --disable-logging

for file in Frameworks/*/Package.resolved; do
    package_path=$(dirname "$file")
    echo "[+] upgrading $package_path packages..."
    swift package --package-path "$package_path" update
done

echo "[+] completed successfully"
