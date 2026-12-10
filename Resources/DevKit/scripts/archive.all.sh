#!/bin/zsh

set -euo pipefail

ARCHIVE_MODE="${1:-all}"
PROJECT_ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
cd "$PROJECT_ROOT"

[[ -e .git && -d FlowDown.xcworkspace ]] || {
    echo "[-] could not find project root" >&2
    exit 1
}

# Resolve into the default DerivedData before bumping or committing so any drift fails the clean check.
./Resources/DevKit/scripts/resolve-packages.sh
[[ -z $(git status --porcelain) ]] || {
    echo "[-] git is not clean" >&2
    exit 1
}

./Resources/DevKit/scripts/bump.version.sh
git add -A
git commit -m "Archive Commit $(date)"
./Resources/DevKit/scripts/scan.license.sh

archive_platform() {
    local label="$1" destination="$2" archive_name="$3"
    XCBUILD_LABEL="$label" ./Resources/DevKit/scripts/run_xcodebuild.sh \
        -workspace FlowDown.xcworkspace \
        -scheme FlowDown \
        -configuration Release \
        -destination "$destination" \
        -archivePath "$PROJECT_ROOT/.build/$archive_name" \
        archive
    echo "[+] registering $archive_name in Xcode Organizer..."
    open "$PROJECT_ROOT/.build/$archive_name" -g
}

case "$ARCHIVE_MODE" in
    all)
        archive_platform archive-ios 'generic/platform=iOS' FlowDown.xcarchive
        archive_platform archive-macos 'generic/platform=macOS,variant=Mac Catalyst' FlowDown-macOS.xcarchive
        ;;
    ios)
        archive_platform archive-ios 'generic/platform=iOS' FlowDown.xcarchive
        ;;
    macos)
        archive_platform archive-macos 'generic/platform=macOS,variant=Mac Catalyst' FlowDown-macOS.xcarchive
        ;;
    *)
        echo "[-] unknown archive mode: $ARCHIVE_MODE" >&2
        exit 1
        ;;
esac

echo "[+] completed successfully"
osascript -e 'display notification "FlowDown has completed archive process." with title "Build Success"'
