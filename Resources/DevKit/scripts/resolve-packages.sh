#!/bin/zsh

set -euo pipefail

WORKSPACE="${WORKSPACE:-FlowDown.xcworkspace}"
SCHEME="${SCHEME:-FlowDown}"

echo "[*] resolving packages for ${WORKSPACE} (${SCHEME})..."
xcodebuild -workspace "$WORKSPACE" -scheme "$SCHEME" -resolvePackageDependencies \
    | xcbeautify --is-ci --disable-colored-output --disable-logging

for file in Frameworks/*/Package.resolved; do
    package_path=$(dirname "$file")
    echo "[*] resolving package: $package_path"
    swift package --package-path "$package_path" resolve
done

echo "[+] completed successfully"
