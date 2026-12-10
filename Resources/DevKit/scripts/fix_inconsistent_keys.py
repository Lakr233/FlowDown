#!/usr/bin/env python3
"""Reset English translations that differ from their key (requires --apply to write)."""

import json
import sys
from pathlib import Path

from i18n_tools import inconsistent_english_value, save_strings, truncate


def fix_inconsistent_keys(xcstrings_path, dry_run=False):
    with open(xcstrings_path, encoding="utf-8") as f:
        data = json.load(f)

    fixed = []
    for key, entry in data.get("strings", {}).items():
        en_value = inconsistent_english_value(key, entry)
        if en_value is None:
            continue
        fixed.append({"key": key, "old_value": en_value})
        if not dry_run:
            entry["localizations"]["en"]["stringUnit"]["value"] = key

    if not fixed:
        print("✅ All keys already match their English translations!")
        return []
    if dry_run:
        print(f"🔍 DRY RUN: Would fix {len(fixed)} entries")
    else:
        save_strings(xcstrings_path, data)
        print(f"✅ Fixed {len(fixed)} entries in {xcstrings_path}")
    return fixed


def main():
    if len(sys.argv) < 2:
        sys.exit("Usage: python3 fix_inconsistent_keys.py <path_to_Localizable.xcstrings> [--apply]")
    xcstrings_path = Path(sys.argv[1])
    if not xcstrings_path.exists():
        sys.exit(f"Error: File not found: {xcstrings_path}")

    dry_run = "--apply" not in sys.argv or "--dry-run" in sys.argv
    print(f"{'[DRY RUN] ' if dry_run else ''}Fixing: {xcstrings_path}\n")
    fixed = fix_inconsistent_keys(xcstrings_path, dry_run)
    if not fixed:
        return

    print(f"\nFixed {len(fixed)} entries:\n" + "=" * 100)
    for i, item in enumerate(fixed, 1):
        print(f"\n{i}.\n   Key:       {truncate(item['key'], 70)}\n   Old value: {truncate(item['old_value'], 70)}")
        print("-" * 100)
    if dry_run:
        print("\nRe-run with --apply to reset these English values to their keys.")


if __name__ == "__main__":
    main()
