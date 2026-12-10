#!/usr/bin/env python3
"""Check for untranslated strings across all supported languages."""

import sys

from i18n_tools import cli_file_path, find_untranslated, load_strings

EXCEPTIONS: set[str] = {"%@", "%lld"}

if __name__ == "__main__":
    file_path = cli_file_path()
    print(f"📝 Checking for untranslated strings in: {file_path}\n")
    untranslated = find_untranslated(load_strings(file_path), exceptions=EXCEPTIONS)

    if untranslated:
        print(f"❌ Found {len(untranslated)} untranslated strings in {file_path}:\n")
        for item in untranslated:
            print(f"  Key: {item['key']}")
            print(f"  Missing: {', '.join(item['missing'])}\n")
        sys.exit(1)

    print(f"✅ All strings are properly translated in {file_path}")
