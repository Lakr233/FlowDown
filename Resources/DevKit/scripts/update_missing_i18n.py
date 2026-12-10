#!/usr/bin/env python3
"""Update missing i18n translations and apply explicit NEW_STRINGS entries."""

from i18n_tools import cli_file_path, load_strings, print_update_summary, save_strings, update_missing_translations

# Populate with translations for new keys before running:
# {"Key": {"de": "...", "es": "...", "fr": "...", "ja": "...", "ko": "...", "zh-Hans": "..."}}
NEW_STRINGS: dict[str, dict[str, str]] = {}

if __name__ == "__main__":
    file_path = cli_file_path()
    data = load_strings(file_path)
    counts = update_missing_translations(data, new_strings=NEW_STRINGS)
    save_strings(file_path, data)
    print_update_summary(file_path, counts)
