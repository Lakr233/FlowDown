#!/usr/bin/env python3
"""Find localization entries where the key does not match the English translation."""

import json
import sys
from pathlib import Path

from i18n_tools import inconsistent_english_value, truncate


def find_inconsistent_keys(xcstrings_path):
    with open(xcstrings_path, encoding="utf-8") as f:
        data = json.load(f)
    return [
        {"key": key, "en_value": en_value, "has_zh": "zh-Hans" in entry["localizations"]}
        for key, entry in data.get("strings", {}).items()
        if (en_value := inconsistent_english_value(key, entry)) is not None
    ]


def main():
    if len(sys.argv) < 2:
        sys.exit("Usage: python3 find_inconsistent_keys.py <path_to_Localizable.xcstrings>")
    xcstrings_path = Path(sys.argv[1])
    if not xcstrings_path.exists():
        sys.exit(f"Error: File not found: {xcstrings_path}")

    print(f"Checking: {xcstrings_path}\n")
    inconsistent = find_inconsistent_keys(xcstrings_path)
    if not inconsistent:
        print("✅ All keys match their English translations!")
        return

    print(f"Found {len(inconsistent)} inconsistent entries:\n" + "=" * 100)
    for i, item in enumerate(inconsistent, 1):
        print(f"\n{i}. Key: {truncate(item['key'], 80)}")
        print(f"   EN:  {truncate(item['en_value'], 80)}")
        if item["has_zh"]:
            print("   Has Chinese translation: ✓")
        print("-" * 100)
    print(f"\n\nTotal: {len(inconsistent)} entries need to be updated")

    output_file = Path(__file__).resolve().parents[3] / ".build/inconsistent_keys.json"
    output_file.parent.mkdir(parents=True, exist_ok=True)
    output_file.write_text(json.dumps(inconsistent, ensure_ascii=False, indent=2), encoding="utf-8")
    print(f"\nDetails saved to: {output_file}")


if __name__ == "__main__":
    main()
