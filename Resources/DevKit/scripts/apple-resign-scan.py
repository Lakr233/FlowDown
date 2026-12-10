#!/usr/bin/env python3

import os
import subprocess
import sys


def scan_binaries(app_path: str) -> None:
    paths: set[str] = set()
    for root, dirs, files in os.walk(app_path):
        paths.update(os.path.join(root, d) for d in dirs if d.endswith((".framework", ".app")))
        paths.update(os.path.join(root, f) for f in files)

    candidates: list[str] = []
    app_paths: list[str] = []
    for path in sorted(paths, key=lambda p: (p.count(os.sep), p), reverse=True):
        if path.endswith(".framework"):
            candidates.append(path)
        elif path.endswith(".app"):
            app_paths.append(path)
        elif os.path.isfile(path):
            try:
                res = subprocess.run(["file", path], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, check=False)
                if "Mach-O" in res.stdout:
                    candidates.append(path)
            except Exception:
                pass

    for path in (*candidates, *app_paths, app_path):
        print(path)


if __name__ == "__main__":
    if len(sys.argv) != 2 or not os.path.exists(sys.argv[1]) or not sys.argv[1].endswith(".app"):
        sys.exit(1)
    scan_binaries(sys.argv[1])
