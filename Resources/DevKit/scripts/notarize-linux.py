#!/usr/bin/env python3
"""Notarize a ZIP on Linux with the app-specific password notarytool saved: notarize-linux.py <zip> <notary.json>

rcodesign only takes an App Store Connect API key. This is Apple's documented Notary API, with the sign-in that
notarytool itself uses for an app-specific password (/notary/v2/asp) in place of the API key's token.
"""

import base64
import hashlib
import hmac
import json
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

API = "https://appstoreconnect.apple.com/notary/v2"


def request(path: str, headers: dict, body: dict | None = None) -> dict:
    data = json.dumps(body).encode() if body else None
    for attempt in range(6):
        try:
            with urllib.request.urlopen(urllib.request.Request(API + path, data, {"Content-Type": "application/json", **headers}), timeout=60) as response:
                return json.load(response)["data"]
        except urllib.error.HTTPError as error:
            if error.code < 500 or attempt == 5:
                sys.exit(f"[-] {path.split('/')[1]}: HTTP {error.code} {error.read(500).decode(errors='replace')}")
        except (urllib.error.URLError, TimeoutError):
            if attempt == 5:
                raise
        time.sleep(10)
    raise AssertionError


class Session:
    def __init__(self, credentials: dict) -> None:
        self.credentials = credentials

    def call(self, path: str, body: dict | None = None) -> dict:
        # The token is short-lived and signing in is cheap, so each call gets its own.
        team = {"X-Developer-Team-ID": self.credentials["teamId"]}
        basic = base64.b64encode(f"{self.credentials['appleId']}:{self.credentials['password']}".encode()).decode()
        token = request("/asp", {**team, "X-Developer-Authorization": f"Basic {basic}"})["attributes"]["token"]
        return request(path, {**team, "Authorization": f"Bearer {token}"}, body)


def s3_authorization(target: dict, path: str, headers: dict[str, str]) -> str:
    """AWS Signature Version 4 of a PUT."""
    names = ";".join(sorted(headers))
    canonical = "\n".join(["PUT", path, "", *(f"{n}:{headers[n]}" for n in sorted(headers)), "", names, headers["x-amz-content-sha256"]])
    date = headers["x-amz-date"]
    scope = f"{date[:8]}/us-west-2/s3/aws4_request"
    key = f"AWS4{target['awsSecretAccessKey']}".encode()
    for part in (*scope.split("/"), f"AWS4-HMAC-SHA256\n{date}\n{scope}\n{hashlib.sha256(canonical.encode()).hexdigest()}"):
        key = hmac.digest(key, part.encode(), "sha256")
    return f"AWS4-HMAC-SHA256 Credential={target['awsAccessKeyId']}/{scope}, SignedHeaders={names}, Signature={key.hex()}"


def upload(data: bytes, digest: str, target: dict) -> None:
    host, path = f"{target['bucket']}.s3.us-west-2.amazonaws.com", "/" + urllib.parse.quote(target["object"])
    for attempt in range(4):
        headers = {
            "host": host,
            "x-amz-content-sha256": digest,
            "x-amz-date": time.strftime("%Y%m%dT%H%M%SZ", time.gmtime()),
            "x-amz-security-token": target["awsSessionToken"],
        }
        headers["authorization"] = s3_authorization(target, path, headers)
        try:
            urllib.request.urlopen(urllib.request.Request(f"https://{host}{path}", data, headers, method="PUT"), timeout=900).close()
            return
        except (urllib.error.URLError, TimeoutError) as error:
            detail = error.read(300).decode(errors="replace") if isinstance(error, urllib.error.HTTPError) else error
            print(f"[-] upload: {detail}", flush=True)
            time.sleep(10 * (attempt + 1))
    sys.exit("[-] the upload failed")


def main() -> None:
    archive, session = Path(sys.argv[1]), Session(json.loads(Path(sys.argv[2]).read_text()))
    data = archive.read_bytes()
    digest = hashlib.sha256(data).hexdigest()
    submission = session.call("/submissions", {"submissionName": archive.name, "sha256": digest, "notifications": []})
    print(f"[*] submission {submission['id']}", flush=True)
    upload(data, digest, submission["attributes"])

    status, deadline = "In Progress", time.monotonic() + 3600
    while status == "In Progress" and time.monotonic() < deadline:
        time.sleep(15)
        status = session.call(f"/submissions/{submission['id']}")["attributes"]["status"]
    print(f"[*] status: {status}", flush=True)
    if status != "Accepted":
        if status != "In Progress":
            log = session.call(f"/submissions/{submission['id']}/logs")["attributes"]["developerLogUrl"]
            print(urllib.request.urlopen(log, timeout=60).read().decode())
        sys.exit(1)


if __name__ == "__main__":
    main()
