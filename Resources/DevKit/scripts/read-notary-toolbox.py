#!/usr/bin/env python3
"""Read the signing identity and the notarytool credentials out of the notary toolbox (a ZIP with a macOS keychain).

Linux has no `security`, so this reads the keychain file itself: DB blob -> database key -> item keys -> items.
Usage: NOTARY_TOOLBOX_ZIP_BASE64=... NOTARY_TOOLBOX_PASSWORD=... read-notary-toolbox.py <directory>
"""

import base64
import ctypes
import ctypes.util
import hashlib
import io
import json
import os
import plistlib
import struct
import subprocess
import sys
import zipfile
from pathlib import Path

GENERIC_PASSWORD, CERTIFICATE, PRIVATE_KEY, SYMMETRIC_KEY, METADATA = 0x80000000, 0x80001000, 0x10, 0x11, 0x80008000
KEY_WRAP_IV = bytes.fromhex("4adda22c79e82105")

crypto = ctypes.CDLL(ctypes.util.find_library("crypto"))
crypto.EVP_CIPHER_CTX_new.restype = crypto.EVP_des_ede3_cbc.restype = ctypes.c_void_p


def des3_cbc(key: bytes, iv: bytes, data: bytes) -> bytes:
    """Decrypt and remove the padding; a wrong key fails here."""
    context, out, n, m = ctypes.c_void_p(crypto.EVP_CIPHER_CTX_new()), ctypes.create_string_buffer(len(data) + 8), ctypes.c_int(), ctypes.c_int()
    crypto.EVP_DecryptInit_ex(context, ctypes.c_void_p(crypto.EVP_des_ede3_cbc()), None, key, iv)
    crypto.EVP_DecryptUpdate(context, out, ctypes.byref(n), data, len(data))
    ok = crypto.EVP_DecryptFinal_ex(context, ctypes.byref(out, n.value), ctypes.byref(m))
    crypto.EVP_CIPHER_CTX_free(context)
    if ok != 1:
        raise ValueError("cannot decrypt the keychain (wrong password?)")
    return out.raw[: n.value + m.value]


def words(data: bytes, offset: int, count: int) -> tuple[int, ...]:
    return struct.unpack_from(f">{count}I", data, offset)


class Keychain:
    def __init__(self, data: bytes, password: str) -> None:
        if data[:4] != b"kych":
            raise ValueError("not a keychain file")
        self.data = data
        schema = words(data, 12, 1)[0]
        self.tables = {}
        for offset in words(data, schema + 8, words(data, schema + 4, 1)[0]):
            self.tables[words(data, schema + offset + 4, 1)[0]] = schema + offset

        blob = next(self.records(METADATA))
        blob = blob[blob.index(b"\xfa\xde\x07\x11"):]
        master = hashlib.pbkdf2_hmac("sha1", password.encode(), blob[44:64], 1000, 24)
        start, end = words(blob, 8, 2)
        self.key = des3_cbc(master, blob[64:72], blob[start:end])[:24]

        self.item_keys = {}
        for record in self.records(SYMMETRIC_KEY):
            key_blob, end = record[132:], words(record, 132 + 12, 1)[0]
            self.item_keys[key_blob[end + 8 : end + 28]] = self.unwrap(key_blob, 32)[4:]

    def records(self, table: int):
        base = self.tables[table]
        for offset in words(self.data, base + 28, words(self.data, base + 24, 1)[0]):
            if offset and offset % 4 == 0:
                size = words(self.data, base + offset, 1)[0]
                yield self.data[base + offset : base + offset + size]

    def unwrap(self, blob: bytes, length: int | None = None) -> bytes:
        start, end = words(blob, 8, 2)
        return des3_cbc(self.key, blob[16:24], des3_cbc(self.key, KEY_WRAP_IV, blob[start:end])[:length][::-1])

    def account(self, record: bytes) -> bytes:
        offset = words(record, 24 + 4 * 13, 1)[0] - 1
        return record[offset + 4 : offset + 4 + words(record, offset, 1)[0]]

    def passwords(self):
        """(account, password) of each generic password."""
        for record in self.records(GENERIC_PASSWORD):
            secret = record[88 : 88 + words(record, 16, 1)[0]]
            yield self.account(record), des3_cbc(self.item_keys[secret[:20]], secret[20:28], secret[28:])

    def private_keys(self):
        """PKCS#8 DER; the first 12 bytes are the start of the item's label."""
        for record in self.records(PRIVATE_KEY):
            yield self.unwrap(record[132:])[12:]

    def certificates(self):
        for record in self.records(CERTIFICATE):
            yield record[60 : 60 + words(record, 16, 1)[0]]


def pem(label: str, der: bytes) -> str:
    return f"-----BEGIN {label}-----\n{base64.encodebytes(der).decode()}-----END {label}-----\n"


def write(path: Path, text: str) -> None:
    with open(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w") as file:
        file.write(text)


def openssl(*arguments: str, data: bytes) -> bytes:
    return subprocess.run(["openssl", *arguments], input=data, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, check=True).stdout


def main() -> None:
    directory = Path(sys.argv[1])
    with zipfile.ZipFile(io.BytesIO(base64.b64decode(os.environ["NOTARY_TOOLBOX_ZIP_BASE64"]))) as toolbox:
        name = next(n for n in toolbox.namelist() if ".keychain" in Path(n).name and not n.startswith("__MACOSX/"))
        keychain = Keychain(toolbox.read(name), os.environ["NOTARY_TOOLBOX_PASSWORD"])

    certificates = {}
    for der in keychain.certificates():
        subject = openssl("x509", "-inform", "DER", "-noout", "-subject", data=der).decode()
        if "Developer ID Application" in subject:
            certificates[openssl("x509", "-inform", "DER", "-noout", "-pubkey", data=der)] = (der, subject.strip())
    for key in keychain.private_keys():
        if match := certificates.get(openssl("pkey", "-inform", "DER", "-pubout", data=key)):
            write(directory / "signing.pem", pem("PRIVATE KEY", key) + pem("CERTIFICATE", match[0]))
            print(match[1])
            break
    else:
        sys.exit("no Developer ID Application identity in the keychain")

    for account, secret in keychain.passwords():
        if account.startswith(b"com.apple.gke.notary.tool.saved-creds."):
            credentials = plistlib.loads(secret)
            credentials = {k: v.decode() if isinstance(v, bytes) else v for k, v in credentials.items()}
            write(directory / "notary.json", json.dumps(credentials))
            print(f"notary credentials: {credentials['service']}")
            break
    else:
        sys.exit("no notarytool profile in the keychain")


if __name__ == "__main__":
    main()
