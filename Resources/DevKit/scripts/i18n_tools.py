#!/usr/bin/env python3
"""Shared helpers for FlowDown localization maintenance scripts."""

from __future__ import annotations

import json
import re
import sys
from collections.abc import Iterable
from pathlib import Path
from typing import Any

DEFAULT_KEEP_LANGUAGES = {"ja", "de", "fr", "es", "ko", "zh-Hans"}
# Languages that carry only a few strings (e.g. zh-Hant has only the product name), excluded from completeness checks.
PARTIAL_LANGUAGES = {"zh-Hant"}
# Xcode writes positional specifiers into the English value of multi-argument keys (%1$@ for %@).
POSITIONAL_SPECIFIER = re.compile(r"%(\d+)\$")


def default_file_path() -> str:
    return str(Path(__file__).resolve().parents[3] / "FlowDown/Resources/Localizable.xcstrings")


def cli_file_path() -> str:
    return sys.argv[1] if len(sys.argv) > 1 else default_file_path()


def translated_unit(value: str) -> dict[str, Any]:
    return {"stringUnit": {"state": "translated", "value": value}}


def truncate(text: str, limit: int) -> str:
    return f"{text[:limit]}..." if len(text) > limit else text


def load_strings(file_path: str | Path) -> dict[str, Any]:
    try:
        with open(file_path, encoding="utf-8") as f:
            return json.load(f)
    except FileNotFoundError:
        print(f"❌ File not found: {file_path}")
        sys.exit(1)
    except json.JSONDecodeError as e:
        print(f"❌ JSON decode error in {file_path}: {e}")
        sys.exit(1)


def save_strings(file_path: str | Path, data: dict[str, Any]) -> None:
    with open(file_path, "w", encoding="utf-8") as f:
        json.dump(data, f, ensure_ascii=False, indent=2, separators=(",", " : "))


def should_translate(entry: dict[str, Any]) -> bool:
    return entry.get("shouldTranslate", True) is not False


def inconsistent_english_value(key: str, entry: dict[str, Any]) -> str | None:
    """Return explicit English value when it differs from key (ignoring positional specifiers)."""
    if not should_translate(entry):
        return None
    en_value = entry.get("localizations", {}).get("en", {}).get("stringUnit", {}).get("value")
    if en_value is None or key in (en_value, POSITIONAL_SPECIFIER.sub("%", en_value)):
        return None
    return en_value


def merge_new_strings(strings: dict[str, Any], new_strings: dict[str, dict[str, str]]) -> int:
    applied = 0
    for key, translations in new_strings.items():
        entry = strings.setdefault(key, {})
        if entry.get("shouldTranslate") is False:
            entry.pop("shouldTranslate", None)
        locs = entry.setdefault("localizations", {})
        locs.setdefault("en", translated_unit(key))
        for language, value in translations.items():
            if locs.get(language, {}).get("stringUnit", {}).get("value", "") != value:
                applied += 1
            locs[language] = translated_unit(value)
    return applied


def collect_languages(strings: dict[str, Any]) -> set[str]:
    return {lang for entry in strings.values() for lang in entry.get("localizations", {})}


def update_missing_translations(
    data: dict[str, Any],
    new_strings: dict[str, dict[str, str]] | None = None,
) -> dict[str, int]:
    """Fill missing English anchors and apply explicit translations without clearing existing work."""
    strings = data["strings"]
    counts = {
        "added_en": 0,
        "fixed_en_state": 0,
        "applied_translations": merge_new_strings(strings, new_strings or {}),
    }
    for key, value in strings.items():
        if not should_translate(value):
            continue
        locs = value.setdefault("localizations", {})
        if "en" not in locs:
            locs["en"] = translated_unit(key)
            counts["added_en"] += 1
        en_unit = locs["en"].setdefault("stringUnit", {})
        if en_unit.get("state") == "new":
            if not en_unit.get("value", "").strip():
                en_unit["value"] = key
            en_unit["state"] = "translated"
            counts["fixed_en_state"] += 1
    return counts


def find_untranslated(
    data: dict[str, Any],
    exceptions: Iterable[str] | None = None,
) -> list[dict[str, Any]]:
    excluded = set(exceptions or ())
    untranslated: list[dict[str, Any]] = []
    for key, value in data["strings"].items():
        if not should_translate(value) or key in excluded:
            continue
        locs = value.get("localizations", {})
        missing = sorted(
            lang
            for lang in DEFAULT_KEEP_LANGUAGES
            if not locs.get(lang, {}).get("stringUnit", {}).get("value", "").strip()
        )
        if missing:
            untranslated.append({"key": key, "missing": missing})
    return untranslated


def prune_stale_strings(data: dict[str, Any]) -> list[str]:
    strings = data["strings"]
    removed = [key for key, value in strings.items() if value.get("extractionState") == "stale"]
    for key in removed:
        del strings[key]
    return removed


def find_incomplete_translations(
    data: dict[str, Any],
) -> tuple[list[str], list[tuple[str, str, str]], list[str]]:
    removed = prune_stale_strings(data)
    translatable = {k: v for k, v in data["strings"].items() if should_translate(v)}
    languages = sorted(collect_languages(translatable) - PARTIAL_LANGUAGES)
    incomplete: list[tuple[str, str, str]] = []
    for key, value in translatable.items():
        locs = value.get("localizations", {})
        for lang in languages:
            unit = locs.get(lang, {}).get("stringUnit")
            if not unit:
                incomplete.append((key, lang, "missing localization"))
            elif unit.get("state") != "translated":
                incomplete.append((key, lang, f"state: {unit.get('state')}"))
            elif not unit.get("value", "").strip():
                incomplete.append((key, lang, "empty value"))
    return languages, incomplete, removed


def print_update_summary(file_path: str, counts: dict[str, int]) -> None:
    print(f"✅ Updated {file_path}")
    print(f"   - Added {counts['added_en']} missing English localizations")
    print(f"   - Fixed {counts['fixed_en_state']} 'new' English states")
    print(f"   - Applied {counts['applied_translations']} provided translations")
