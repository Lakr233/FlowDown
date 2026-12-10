#!/bin/zsh

set -euo pipefail

# Ensure the iOS platform matching current Xcode is installed before cross-validating runtimes and devices.
echo "[*] ensuring iOS platform is installed for current Xcode..." >&2
xcodebuild -downloadPlatform iOS 2>&1 | while IFS= read -r line; do
    echo "    $line" >&2
done

SIMULATOR=$(xcrun simctl list --json | python3 -c '
import json, sys

data = json.load(sys.stdin)
runtimes = sorted(
    (rt["identifier"] for rt in data.get("runtimes", []) if rt.get("isAvailable") and "iOS" in rt.get("name", "")),
    reverse=True,
)
for runtime_id in runtimes:
    devices = sorted(data.get("devices", {}).get(runtime_id, []), key=lambda d: d.get("state") != "Booted")
    for device in devices:
        if device.get("isAvailable") and "iphone" in device.get("name", "").lower():
            print(device["udid"])
            sys.exit(0)
sys.exit(1)
') || {
    echo "[-] no available iPhone simulator found after platform install" >&2
    exit 1
}

echo "[+] using simulator: $SIMULATOR" >&2
echo "platform=iOS Simulator,id=$SIMULATOR"
