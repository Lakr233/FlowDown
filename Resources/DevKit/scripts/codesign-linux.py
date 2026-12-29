#!/usr/bin/env python3
"""Sign an unsigned Mac Catalyst app on Linux with rcodesign, with the same result as codesign-macos.sh.

Usage: codesign-linux.py <app> <signing.pem> <provisioning profile> [rcodesign options]
"""

import plistlib
import re
import subprocess
import sys
import tempfile
from pathlib import Path

SOURCE_ENTITLEMENTS = Path(__file__).parents[3] / "FlowDown/Resources/Entitlements/Entitlements-Catalyst.entitlements"
# Entitlements the App Store build has and the Developer ID profile may lack. Signed in without the profile's
# consent, they keep the app from launching.
OPTIONAL_ENTITLEMENTS = {"com.apple.developer.private-cloud-compute"}
# macOS refuses to open an update that a sandboxed app without this one has downloaded and unpacked. Not in the file,
# because the App Store build shares it.
UPDATE_ENTITLEMENT = "com.apple.security.files.downloads.read-write"


def resolve_entitlements(bundle_identifier: str, granted: dict) -> dict:
    identifier, team = granted["application-identifier"], granted["com.apple.developer.team-identifier"]
    if identifier != f"{team}.{bundle_identifier}":
        sys.exit(f"provisioning profile does not match {bundle_identifier}")
    if granted["get-task-allow"]:
        sys.exit("provisioning profile allows debugging")

    text = SOURCE_ENTITLEMENTS.read_text()
    for name, value in {
        "APS_ENVIRONMENT": "production",
        "CLOUDKIT_CONTAINER_ENVIRONMENT": "Production",
        "CLOUDKIT_SYNC_CONTAINER_IDENTIFIER": f"iCloud.{bundle_identifier}.sync",
    }.items():
        text = text.replace(f"$({name})", value)
    if "$(" in text:
        sys.exit("unresolved build setting in entitlements")

    entitlements = plistlib.loads(text.encode()) | {
        "application-identifier": identifier,
        "com.apple.application-identifier": identifier,
        "com.apple.developer.team-identifier": team,
        "get-task-allow": False,
        UPDATE_ENTITLEMENT: True,
    }
    for name in [n for n in entitlements if n.startswith("com.apple.developer.") and n not in granted]:
        if name not in OPTIONAL_ENTITLEMENTS:
            sys.exit(f"provisioning profile does not grant {name}")
        print(f"[*] profile does not grant {name}, removing it")
        del entitlements[name]
    return entitlements


def main() -> None:
    app, pem, profile, options = Path(sys.argv[1]), sys.argv[2], Path(sys.argv[3]), sys.argv[4:]
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    profile_plist = subprocess.run(
        ["openssl", "smime", "-verify", "-noverify", "-inform", "DER", "-in", profile], capture_output=True, check=True
    ).stdout
    entitlements = resolve_entitlements(info["CFBundleIdentifier"], plistlib.loads(profile_plist)["Entitlements"])
    (app / "Contents/embedded.provisionprofile").write_bytes(profile.read_bytes())
    if nested := [str(n) for n in app.glob("Contents/*/*") if n.suffix in {".app", ".appex", ".xpc"}]:
        sys.exit(f"nothing here has entitlements for {nested}")

    # Resource bundles hold no code and stay unsigned, as with codesign.
    command = ["rcodesign", "sign", "--pem-file", pem, "--exclude", "Contents/Resources/**", "--code-signature-flags", "runtime"]
    for item in sorted((app / "Contents/Frameworks").iterdir()):
        scope = item.relative_to(app)
        command += ["--code-signature-flags", f"{scope}:runtime"]
        if item.suffix == ".dylib":
            # rcodesign would name a loose library after its file; codesign takes the name in its Info.plist section.
            name = re.search(rb"<key>CFBundleIdentifier</key>\s*<string>([^<]+)</string>", item.read_bytes())
            command += ["--binary-identifier", f"{scope}:{name[1].decode() if name else item.stem}"]
    with tempfile.NamedTemporaryFile(suffix=".plist") as file:
        file.write(plistlib.dumps(entitlements))
        file.flush()
        subprocess.run([*command, "--entitlements-xml-file", file.name, *options, app], check=True)

    executable = app / "Contents/MacOS" / info["CFBundleExecutable"]
    signature = subprocess.run(["rcodesign", "print-signature-info", executable], capture_output=True, text=True, check=True).stdout
    if UPDATE_ENTITLEMENT not in signature:
        sys.exit(f"the signed app lacks {UPDATE_ENTITLEMENT}")


if __name__ == "__main__":
    main()
