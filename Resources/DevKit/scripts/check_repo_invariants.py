#!/usr/bin/env python3
"""Fast, zero-dependency repository invariant linter for FlowDown."""

from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
from pathlib import Path

PRODUCT_NAME_ZH = "\u6d6e\u671b"
PRODUCT_NAME_EN = "FlowDown"
NON_ZH_LOCALES = ("en", "de", "es", "fr", "ja", "ko")
ZH_LOCALES = ("zh-Hans", "zh-Hant")

CJK_RE = re.compile(r"[\u3040-\u30ff\u3400-\u4dbf\u4e00-\u9fff\uac00-\ud7af]")
URL_RE = re.compile(r"[a-zA-Z][a-zA-Z0-9+.-]*://\S+")
EMAIL_RE = re.compile(r"\S+@\S+")
GITHUB_RE = re.compile(r"github\.com/\S+", re.IGNORECASE)
CODE_SPAN_RE = re.compile(r"`[^`]+`")
FLOWDOWN_WORD_RE = re.compile(r"\bflowdown\b(?!\.ai)", re.IGNORECASE)
# A space between the name and Chinese text. Markdown marks before it and a number or Latin word after it are fine.
ZH_NAME_SPACED_RE = re.compile(rf"(?<=[^\s*#-]) {PRODUCT_NAME_ZH}|{PRODUCT_NAME_ZH} (?![0-9A-Za-z])")
EMOJI_AFTER_SPACE_RE = re.compile(
    rf"{PRODUCT_NAME_ZH} (?=[\U0001F300-\U0001FAFF\u2600-\u27BF])"
)

ANSI_ESCAPE_RE = re.compile(r"(\\033\[|\\x1b\[|\\e\[|\x1b\[|\btput\b)")
REDUNDANT_EXIT_CHECK_RE = re.compile(
    r"(^|[;&|]\s*)(if\s+\[+[^#\n]*\$\?|\[\s*\$\?\s*-(?:ne|eq|gt|lt)\b|\[\[\s*\$\?\s*(?:!=|==|-ne|-eq)\b)"
)

SECRET_PATTERNS: list[tuple[str, re.Pattern[str]]] = [
    ("OpenAI-style secret key", re.compile(r"\bsk-[A-Za-z0-9]{20,}\b")),
    ("GitHub personal access token", re.compile(r"\bghp_[A-Za-z0-9]{20,}\b")),
    ("AWS access key ID", re.compile(r"\bAKIA[0-9A-Z]{16}\b")),
    (
        "Private key block",
        re.compile(r"-----BEGIN (?:RSA |EC |OPENSSH )?PRIVATE KEY-----"),
    ),
]
SECRET_SCAN_SUFFIXES = {
    ".swift",
    ".plist",
    ".py",
    ".sh",
    ".yml",
    ".yaml",
    ".json",
    ".xcconfig",
    ".entitlements",
    ".strings",
    ".xcstrings",
}

ENGLISH_CODE_CJK_ALLOWLIST = {
    "FlowDown/Application/RecoveryMode.swift",
    "FlowDown/Backend/Shortcuts/Intent/WritingAndTranslationIntents.swift",
    "FlowDown/Interface/SupplementView/ChromeControls.swift",
    "FlowDown/TranslationProvider/Models.swift",
    "FlowDownTranslationProvider/Models.swift",
}

ALLOWED_SCRIPT_PREFIXES = (
    "Resources/DevKit/scripts/",
    "Resources/DevKit/tests/",
    "ci_scripts/",
)

MODEL_TOOL_FORBIDDEN_UI: list[tuple[str, re.Pattern[str]]] = [
    ("UIAlertController", re.compile(r"\bUIAlertController\b")),
    ("AlertViewController", re.compile(r"\bAlertViewController\b")),
    ("Indicator.present", re.compile(r"\bIndicator\.present\b")),
    (".present(", re.compile(r"\.present\s*\(")),
    ("UIWindow", re.compile(r"\bUIWindow\b")),
    ("UIApplication.shared.open", re.compile(r"\bUIApplication\.shared\.open\b")),
    ("import SwiftUI", re.compile(r"^\s*import\s+SwiftUI\b", re.MULTILINE)),
]

# Interface texts call it the authorization token, in every language.
API_KEY_TRANSLATED_PATTERN = (
    r"\bapi[\s-]*(?:schl\u00fcssel|[\u5bc6\u79d8\u91d1][\u94a5\u9470\u5319]|\u30ad\u30fc|\u9375|\ud0a4)"
    r"|\b(?:claves?|cl\u00e9s?)\s+(?:de\s+(?:la\s+|l[\u2019'])?|d[\u2019'])?api\b"
)
API_KEY_TEXT_RE = re.compile(rf"\bapi[\s-]*keys?\b|{API_KEY_TRANSLATED_PATTERN}", re.IGNORECASE)
# In code only words a person reads: `apiKey` and the header `x-api-key` are names.
API_KEY_LITERAL_RE = re.compile(rf"\bapi\s+keys?\b|{API_KEY_TRANSLATED_PATTERN}", re.IGNORECASE)
INTERFACE_CODE_PREFIXES = (
    "FlowDown/",
    "FlowDownFileProvider/",
    "FlowDownKeyboard/",
    "FlowDownTranslationProvider/",
    "FlowDownWidgets/",
)

TEST_PREDICATE_FORBIDDEN_RE = re.compile(r"(#expect\b|#require\b|\bIssue\.record\b)")

IOS26_AVAILABILITY_RE = re.compile(r"[#@]available\s*\([^)]*\biOS\s+26(?:\.\d+)?\b")
GLASS_EFFECT_RE = re.compile(r"\bUIGlass(?:Container)?Effect\b")
PRIVATE_CA_BLUR_LOOKUP_RE = re.compile(r'"(?:CAFilter|CABackdropLayer)"')
DRAW_HIERARCHY_RE = re.compile(r"\bdrawHierarchy\s*\(")
SNAPSHOT_VIEW_RE = re.compile(r"\bsnapshotView\s*\(")
MODEL_TOOL_CLASS_RE = re.compile(
    r"\bclass\s+([A-Za-z_][A-Za-z0-9_]*)\s*:[^{]*\b(?:ConfigurableModelTool|CalendarModelTool|ReminderModelTool)\b"
)
MODEL_TOOL_DUPLICATE_REASON_RE = re.compile(
    r'\.(?:str|bool|int|choices)\s*\(\s*"reason"|\bModelToolParameter\s*\(\s*name\s*:\s*"reason"'
)


def default_repo_root() -> Path:
    return Path(__file__).resolve().parents[3]


def list_tracked_files(root: Path) -> list[str]:
    result = subprocess.run(
        ["git", "ls-files", "--cached", "--others", "--exclude-standard"],
        cwd=root,
        capture_output=True,
        text=True,
    )
    if result.returncode == 0:
        return sorted({line for line in result.stdout.splitlines() if line})
    tracked: list[str] = []
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames[:] = [
            d for d in dirnames if d not in (".git", ".build", "DerivedData", "node_modules")
        ]
        for name in filenames:
            tracked.append(Path(dirpath, name).relative_to(root).as_posix())
    return sorted(tracked)


def line_number_for_offset(text: str, offset: int) -> int:
    return text.count("\n", 0, offset) + 1


def find_first_line(text: str, needle: str) -> int:
    idx = text.find(needle)
    return 1 if idx < 0 else line_number_for_offset(text, idx)


def strip_swift_comments(code: str) -> str:
    """Replace Swift comments with spaces while preserving newlines and string literals."""
    out: list[str] = []
    i = 0
    n = len(code)
    in_block = 0
    in_str = False
    in_multi = False
    hashes = 0

    while i < n:
        ch = code[i]
        if in_block > 0:
            if code[i : i + 2] == "/*":
                in_block += 1
                out.append("  ")
                i += 2
            elif code[i : i + 2] == "*/":
                in_block -= 1
                out.append("  ")
                i += 2
            else:
                out.append("\n" if ch == "\n" else " ")
                i += 1
            continue
        if in_multi:
            end_tok = '"""' + "#" * hashes
            if code.startswith(end_tok, i):
                out.append(end_tok)
                in_multi = False
                i += len(end_tok)
            else:
                out.append(ch)
                i += 1
            continue
        if in_str:
            if ch == "\\" and hashes == 0 and i + 1 < n:
                out.append(code[i : i + 2])
                i += 2
                continue
            end_tok = '"' + "#" * hashes
            if code.startswith(end_tok, i):
                out.append(end_tok)
                in_str = False
                i += len(end_tok)
            else:
                out.append(ch)
                i += 1
            continue
        if code[i : i + 2] == "//":
            j = code.find("\n", i)
            if j == -1:
                out.append(" " * (n - i))
                break
            out.append(" " * (j - i))
            i = j
            continue
        if code[i : i + 2] == "/*":
            in_block = 1
            out.append("  ")
            i += 2
            continue
        if ch == "#":
            j = i
            while j < n and code[j] == "#":
                j += 1
            if code[j : j + 3] == '"""':
                in_multi = True
                hashes = j - i
                out.append(code[i : j + 3])
                i = j + 3
                continue
            if j < n and code[j] == '"':
                in_str = True
                hashes = j - i
                out.append(code[i : j + 1])
                i = j + 1
                continue
        if code[i : i + 3] == '"""':
            in_multi = True
            hashes = 0
            out.append('"""')
            i += 3
            continue
        if ch == '"':
            in_str = True
            hashes = 0
            out.append('"')
            i += 1
            continue
        out.append(ch)
        i += 1

    return "".join(out)


def strip_swift_strings_and_comments(code: str) -> list[tuple[int, str]]:
    """Return (line_number, code_without_strings_or_comments) tuples."""
    lines: list[tuple[int, str]] = []
    cur: list[str] = []
    i = 0
    n = len(code)
    line = 1
    in_block = 0
    in_str = False
    in_multi = False
    hashes = 0

    while i < n:
        ch = code[i]
        if ch == "\n":
            lines.append((line, "".join(cur)))
            cur = []
            line += 1
            i += 1
            continue
        if in_block > 0:
            if code[i : i + 2] == "/*":
                in_block += 1
                i += 2
            elif code[i : i + 2] == "*/":
                in_block -= 1
                i += 2
            else:
                i += 1
            continue
        if in_multi:
            end_tok = '"""' + "#" * hashes
            if code.startswith(end_tok, i):
                in_multi = False
                i += len(end_tok)
            else:
                i += 1
            continue
        if in_str:
            if ch == "\\" and hashes == 0:
                i += 2
                continue
            end_tok = '"' + "#" * hashes
            if code.startswith(end_tok, i):
                in_str = False
                i += len(end_tok)
            else:
                i += 1
            continue
        if code[i : i + 2] == "//":
            j = code.find("\n", i)
            i = n if j == -1 else j
            continue
        if code[i : i + 2] == "/*":
            in_block = 1
            i += 2
            continue
        if ch == "#":
            j = i
            while j < n and code[j] == "#":
                j += 1
            if code[j : j + 3] == '"""':
                in_multi = True
                hashes = j - i
                i = j + 3
                continue
            if j < n and code[j] == '"':
                in_str = True
                hashes = j - i
                i = j + 1
                continue
        if code[i : i + 3] == '"""':
            in_multi = True
            hashes = 0
            i += 3
            continue
        if ch == '"':
            in_str = True
            hashes = 0
            i += 1
            continue
        cur.append(ch)
        i += 1

    if cur:
        lines.append((line, "".join(cur)))
    return lines


def _iter_xcstrings_units(obj: object) -> list[str]:
    values: list[str] = []
    if isinstance(obj, dict):
        unit = obj.get("stringUnit")
        if isinstance(unit, dict) and isinstance(unit.get("value"), str):
            values.append(unit["value"])
        for k, v in obj.items():
            if k != "stringUnit":
                values.extend(_iter_xcstrings_units(v))
    elif isinstance(obj, list):
        for item in obj:
            values.extend(_iter_xcstrings_units(item))
    return values


def _strip_allowed_prose_tokens(text: str) -> str:
    cleaned = URL_RE.sub(" ", text)
    cleaned = EMAIL_RE.sub(" ", cleaned)
    cleaned = GITHUB_RE.sub(" ", cleaned)
    cleaned = CODE_SPAN_RE.sub(" ", cleaned)
    return cleaned


def _check_zh_product_name_value(
    rel_path: str, raw: str, key: str, lang: str, val: str, is_info_plist: bool
) -> list[str]:
    violations: list[str] = []
    key_line: int | None = None

    def get_line() -> int:
        nonlocal key_line
        if key_line is None:
            key_line = find_first_line(raw, json.dumps(key, ensure_ascii=False))
        return key_line

    if key != "NSHumanReadableCopyright" and PRODUCT_NAME_ZH in val:
        normalized = EMOJI_AFTER_SPACE_RE.sub(PRODUCT_NAME_ZH, val)
        if f" {PRODUCT_NAME_ZH}" in normalized or f"{PRODUCT_NAME_ZH} " in normalized:
            violations.append(
                f"{rel_path}:{get_line()}: [product_name_localization] "
                f"{lang} key {key!r} has spaces around {PRODUCT_NAME_ZH}: {val!r}"
            )

    is_extension_bundle_id = (
        is_info_plist
        and key == "CFBundleName"
        and " " not in val
        and val.startswith(PRODUCT_NAME_EN)
        and val != PRODUCT_NAME_EN
    )
    if not is_extension_bundle_id and key != "NSHumanReadableCopyright" and "flowdown" in val.lower():
        prose = _strip_allowed_prose_tokens(val)
        if FLOWDOWN_WORD_RE.search(prose):
            violations.append(
                f"{rel_path}:{get_line()}: [product_name_localization] "
                f"{lang} key {key!r} uses '{PRODUCT_NAME_EN}' instead of '{PRODUCT_NAME_ZH}': {val!r}"
            )
    return violations


def check_product_name_localization(root: Path, tracked_files: list[str]) -> list[str]:
    violations: list[str] = []
    xcstrings_files = [
        f
        for f in tracked_files
        if f.endswith(("Localizable.xcstrings", "InfoPlist.xcstrings"))
        and not f.startswith("Frameworks/")
    ]

    for rel in xcstrings_files:
        path = root / rel
        if not path.is_file():
            continue
        raw = path.read_text(encoding="utf-8")
        data = json.loads(raw)
        is_info_plist = path.name == "InfoPlist.xcstrings"
        strings = data.get("strings", {})

        for key, entry in strings.items():
            locs = entry.get("localizations", {})
            for lang in ZH_LOCALES:
                if lang not in locs:
                    continue
                for val in _iter_xcstrings_units(locs[lang]):
                    violations.extend(
                        _check_zh_product_name_value(
                            rel, raw, key, lang, val, is_info_plist
                        )
                    )

        if rel == "FlowDown/Resources/InfoPlist.xcstrings":
            for key in ("CFBundleDisplayName", "CFBundleName"):
                locs = strings.get(key, {}).get("localizations", {})
                key_line = find_first_line(raw, f'"{key}"')
                for lang in ZH_LOCALES:
                    val = locs.get(lang, {}).get("stringUnit", {}).get("value")
                    if val != PRODUCT_NAME_ZH:
                        violations.append(
                            f"{rel}:{key_line}: [product_name_localization] "
                            f"{key} [{lang}] must be '{PRODUCT_NAME_ZH}', got {val!r}"
                        )
                for lang in NON_ZH_LOCALES:
                    val = locs.get(lang, {}).get("stringUnit", {}).get("value")
                    if val != PRODUCT_NAME_EN:
                        violations.append(
                            f"{rel}:{key_line}: [product_name_localization] "
                            f"{key} [{lang}] must be '{PRODUCT_NAME_EN}', got {val!r}"
                        )

        if rel == "FlowDown/Resources/Localizable.xcstrings" and PRODUCT_NAME_EN in strings:
            locs = strings[PRODUCT_NAME_EN].get("localizations", {})
            key_line = find_first_line(raw, f'"{PRODUCT_NAME_EN}"')
            for lang in ZH_LOCALES:
                val = locs.get(lang, {}).get("stringUnit", {}).get("value")
                if val != PRODUCT_NAME_ZH:
                    violations.append(
                        f"{rel}:{key_line}: [product_name_localization] "
                        f"'{PRODUCT_NAME_EN}' [{lang}] must be '{PRODUCT_NAME_ZH}', got {val!r}"
                    )
            for lang in NON_ZH_LOCALES:
                val = locs.get(lang, {}).get("stringUnit", {}).get("value")
                if val != PRODUCT_NAME_EN:
                    violations.append(
                        f"{rel}:{key_line}: [product_name_localization] "
                        f"'{PRODUCT_NAME_EN}' [{lang}] must be '{PRODUCT_NAME_EN}', got {val!r}"
                    )

    for lang in ZH_LOCALES:
        zh_privacy = root / f"FlowDown/BundledResources/{lang}.lproj/PrivacyPolicy.md"
        if not zh_privacy.is_file():
            continue
        for i, line in enumerate(zh_privacy.read_text(encoding="utf-8").splitlines(), 1):
            if ZH_NAME_SPACED_RE.search(line):
                violations.append(
                    f"FlowDown/BundledResources/{lang}.lproj/PrivacyPolicy.md:{i}: "
                    f"[product_name_localization] spaces around '{PRODUCT_NAME_ZH}'"
                )
            if FLOWDOWN_WORD_RE.search(_strip_allowed_prose_tokens(line)):
                violations.append(
                    f"FlowDown/BundledResources/{lang}.lproj/PrivacyPolicy.md:{i}: "
                    f"[product_name_localization] uses '{PRODUCT_NAME_EN}' instead of '{PRODUCT_NAME_ZH}'"
                )

    en_privacy = root / "FlowDown/BundledResources/en.lproj/PrivacyPolicy.md"
    if en_privacy.is_file():
        for i, line in enumerate(en_privacy.read_text(encoding="utf-8").splitlines(), 1):
            if PRODUCT_NAME_ZH in line:
                violations.append(
                    f"FlowDown/BundledResources/en.lproj/PrivacyPolicy.md:{i}: "
                    f"[product_name_localization] English privacy policy contains '{PRODUCT_NAME_ZH}'"
                )

    return violations


def check_no_api_key_text(root: Path, tracked_files: list[str]) -> list[str]:
    """No text of the app or its extensions says "API key", whatever the language."""
    violations: list[str] = []
    for rel in tracked_files:
        path = root / rel
        if not path.is_file():
            continue
        if rel.endswith(".xcstrings"):
            raw = path.read_text(encoding="utf-8")
            for key, entry in json.loads(raw).get("strings", {}).items():
                line_no = find_first_line(raw, json.dumps(key, ensure_ascii=False))
                texts = [("key", key)]
                for lang, unit in entry.get("localizations", {}).items():
                    texts.extend((lang, value) for value in _iter_xcstrings_units(unit))
                for lang, text in texts:
                    if API_KEY_TEXT_RE.search(text):
                        violations.append(
                            f"{rel}:{line_no}: [no_api_key_text] {lang} says 'API key', "
                            f"use 'authorization token': {text!r}"
                        )
        elif rel.endswith(".swift") and rel.startswith(INTERFACE_CODE_PREFIXES):
            code = strip_swift_comments(path.read_text(encoding="utf-8"))
            for match in API_KEY_LITERAL_RE.finditer(code):
                violations.append(
                    f"{rel}:{line_number_for_offset(code, match.start())}: [no_api_key_text] "
                    f"text says {match.group(0)!r}, use 'authorization token'"
                )
    return violations


def check_shell_script_hygiene(root: Path, tracked_files: list[str]) -> list[str]:
    violations: list[str] = []
    for rel in tracked_files:
        if rel.endswith((".sh", ".py")) and not rel.startswith("Frameworks/"):
            if not rel.startswith(ALLOWED_SCRIPT_PREFIXES):
                violations.append(
                    f"{rel}:1: [script_locations] automation script must live under "
                    f"Resources/DevKit/scripts/, Resources/DevKit/tests/, or ci_scripts/"
                )

    shell_files = [
        f
        for f in tracked_files
        if f.endswith(".sh")
        and (f.startswith("Resources/DevKit/scripts/") or f.startswith("ci_scripts/"))
    ]
    for rel in shell_files:
        path = root / rel
        if not path.is_file():
            continue
        text = path.read_text(encoding="utf-8")
        lines = text.splitlines()
        if not lines or lines[0].strip() != "#!/bin/zsh":
            violations.append(
                f"{rel}:1: [shell_script_hygiene] shell script must start with '#!/bin/zsh'"
            )
        if not re.search(r"^\s*set\s+-euo\s+pipefail\b", text, re.MULTILINE):
            violations.append(
                f"{rel}:1: [shell_script_hygiene] missing 'set -euo pipefail'"
            )
        for i, line in enumerate(lines, 1):
            stripped = line.lstrip()
            if ANSI_ESCAPE_RE.search(line):
                violations.append(
                    f"{rel}:{i}: [shell_script_hygiene] ANSI color escape or tput is forbidden"
                )
            if not stripped.startswith("#") and REDUNDANT_EXIT_CHECK_RE.search(line):
                violations.append(
                    f"{rel}:{i}: [shell_script_hygiene] redundant '$?' exit-code check under 'set -euo pipefail'"
                )

    return violations


def check_submodule_override(root: Path, _tracked_files: list[str]) -> list[str]:
    violations: list[str] = []
    pkg_path = root / "Frameworks/ChatClientKit/Package.swift"
    if pkg_path.is_file():
        text = pkg_path.read_text(encoding="utf-8")
        match = re.search(r"\.package\([^)]*mlx-swift-lm[^)]*\)", text, re.DOTALL)
        if not match:
            violations.append(
                "Frameworks/ChatClientKit/Package.swift:1: [submodule_override] "
                "missing mlx-swift-lm package dependency"
            )
        elif not re.search(r'branch\s*:\s*"main"', match.group(0)):
            line_no = line_number_for_offset(text, match.start())
            violations.append(
                f"Frameworks/ChatClientKit/Package.swift:{line_no}: [submodule_override] "
                'mlx-swift-lm must stay pinned to branch: "main"'
            )

    ws_path = root / "FlowDown.xcworkspace/contents.xcworkspacedata"
    if ws_path.is_file():
        ws_text = ws_path.read_text(encoding="utf-8")
        if "group:Frameworks/mlx-swift-lm" not in ws_text:
            violations.append(
                "FlowDown.xcworkspace/contents.xcworkspacedata:1: [submodule_override] "
                "workspace must include group:Frameworks/mlx-swift-lm override"
            )

    return violations


def check_ui_edge_blur_scroll_edge(root: Path, tracked_files: list[str]) -> list[str]:
    violations: list[str] = []
    fc_rel = "FlowDown/Interface/SupplementView/FloatingChrome.swift"
    fc_path = root / fc_rel
    if fc_path.is_file():
        fc_text = strip_swift_comments(fc_path.read_text(encoding="utf-8"))
        if not re.search(r"\bstatic\s+let\s+usesSystemScrollEdge\s*=\s*false\b", fc_text):
            violations.append(
                f"{fc_rel}:1: [ui_edge_blur_scroll_edge] "
                "FloatingChrome.usesSystemScrollEdge must remain false"
            )

    pb_rel = "FlowDown/Interface/SupplementView/ProgressiveBlur.swift"
    pb_path = root / pb_rel
    if pb_path.is_file():
        pb_text = strip_swift_comments(pb_path.read_text(encoding="utf-8"))
        if "UIVisualEffectView" in pb_text:
            line_no = find_first_line(pb_text, "UIVisualEffectView")
            violations.append(
                f"{pb_rel}:{line_no}: [ui_edge_blur_scroll_edge] "
                "variableBlur must run on an owned CABackdropLayer, never on UIVisualEffectView"
            )
        if "CABackdropLayer" not in pb_text:
            violations.append(
                f"{pb_rel}:1: [ui_edge_blur_scroll_edge] "
                "ProgressiveBlurView must own its CABackdropLayer"
            )

    for rel in tracked_files:
        if not (rel.startswith("FlowDown/") and rel.endswith(".swift")):
            continue
        path = root / rel
        if not path.is_file():
            continue
        raw = path.read_text(encoding="utf-8")
        if "UIScrollEdgeEffect" not in raw and "variableBlur" not in raw:
            continue
        code = strip_swift_comments(raw)
        for match in re.finditer(r"\bUIScrollEdgeEffect\b", code):
            line_no = line_number_for_offset(code, match.start())
            violations.append(
                f"{rel}:{line_no}: [ui_edge_blur_scroll_edge] "
                "do not rebuild or instantiate UIScrollEdgeEffect"
            )
        if rel != pb_rel:
            for match in re.finditer(r'"variableBlur"', code):
                line_no = line_number_for_offset(code, match.start())
                violations.append(
                    f"{rel}:{line_no}: [ui_edge_blur_scroll_edge] "
                    'private "variableBlur" filter is forbidden outside ProgressiveBlur.swift'
                )

    return violations


def _non_catalyst_guard_lines(code: str) -> set[int]:
    """Return 1-based line numbers active under #if !targetEnvironment(macCatalyst)."""
    stack: list[str] = []
    guarded: set[int] = set()
    neg_cat_re = re.compile(r"!\s*targetEnvironment\s*\(\s*macCatalyst\s*\)")
    pos_cat_re = re.compile(r"^\s*targetEnvironment\s*\(\s*macCatalyst\s*\)\s*$")

    for line_no, raw_line in enumerate(code.splitlines(), 1):
        stripped = raw_line.strip()
        if stripped.startswith("#if "):
            stack.append(stripped[4:].strip())
            continue
        if stripped.startswith("#elseif "):
            if stack:
                stack[-1] = stripped[8:].strip()
            continue
        if re.match(r"^#else\b", stripped):
            if stack:
                prev = stack[-1]
                if pos_cat_re.match(prev):
                    stack[-1] = "!targetEnvironment(macCatalyst)"
                elif neg_cat_re.search(prev) and "||" not in prev:
                    stack[-1] = "targetEnvironment(macCatalyst)"
                else:
                    stack[-1] = ""
            continue
        if re.match(r"^#endif\b", stripped):
            if stack:
                stack.pop()
            continue
        if any(neg_cat_re.search(cond) and "||" not in cond for cond in stack):
            guarded.add(line_no)
    return guarded


def _enclosing_brace_positions(code: str, offset: int) -> list[int]:
    """Return open '{' positions enclosing offset (outermost first), skipping strings."""
    open_braces: list[int] = []
    i = 0
    in_str = False
    in_multi = False
    hashes = 0

    while i < offset:
        ch = code[i]
        if in_multi:
            end_tok = '"""' + "#" * hashes
            if code.startswith(end_tok, i):
                in_multi = False
                i += len(end_tok)
            else:
                i += 1
            continue
        if in_str:
            if ch == "\\" and hashes == 0:
                i += 2
                continue
            end_tok = '"' + "#" * hashes
            if code.startswith(end_tok, i):
                in_str = False
                i += len(end_tok)
            else:
                i += 1
            continue
        if ch == "#":
            j = i
            while j < offset and code[j] == "#":
                j += 1
            if code[j : j + 3] == '"""':
                in_multi = True
                hashes = j - i
                i = j + 3
                continue
            if j < offset and code[j] == '"':
                in_str = True
                hashes = j - i
                i = j + 1
                continue
        if code[i : i + 3] == '"""':
            in_multi = True
            hashes = 0
            i += 3
            continue
        if ch == '"':
            in_str = True
            hashes = 0
            i += 1
            continue
        if ch == "{":
            open_braces.append(i)
        elif ch == "}" and open_braces:
            open_braces.pop()
        i += 1
    return open_braces


def _strip_nested_braces(text: str) -> str:
    """Replace nested {...} blocks inside a scope prefix with spaces."""
    out: list[str] = []
    depth = 0
    in_str = False
    i = 0
    n = len(text)
    while i < n:
        ch = text[i]
        if in_str:
            if ch == "\\":
                if depth == 0:
                    out.append(text[i : i + 2])
                i += 2
                continue
            if ch == '"':
                in_str = False
            if depth == 0:
                out.append(ch)
            i += 1
            continue
        if ch == '"':
            in_str = True
            if depth == 0:
                out.append(ch)
        elif ch == "{":
            depth += 1
            out.append(" ")
        elif ch == "}":
            if depth > 0:
                depth -= 1
            out.append(" ")
        elif depth == 0:
            out.append(ch)
        i += 1
    return "".join(out)


def _has_enclosing_ios26_availability(code: str, offset: int) -> bool:
    """Verify offset sits inside an #available/@available(iOS 26, *) guard."""
    for brace_pos in reversed(_enclosing_brace_positions(code, offset)):
        prev_sep = max(
            code.rfind("{", 0, brace_pos),
            code.rfind("}", 0, brace_pos),
            code.rfind(";", 0, brace_pos),
        )
        header_start = max(prev_sep + 1, brace_pos - 400)
        if IOS26_AVAILABILITY_RE.search(code[header_start:brace_pos]):
            return True
        scope_prefix = _strip_nested_braces(code[brace_pos + 1 : offset])
        if re.search(
            r"\bguard\b[^;{}]*#available\s*\([^)]*\biOS\s+26(?:\.\d+)?\b",
            scope_prefix,
        ):
            return True
    return False


def _iter_swift_functions(code: str) -> list[tuple[str, int, str, str]]:
    """Return (name, line_no, signature_suffix, body) tuples for Swift functions."""
    functions: list[tuple[str, int, str, str]] = []
    for match in re.finditer(r"\bfunc\s+([A-Za-z_][A-Za-z0-9_]*)\s*(?:<[^>]*>\s*)?\(", code):
        name = match.group(1)
        params = _extract_balanced_parens(code, match.end() - 1)
        if not params:
            continue
        _param_text, close_paren = params
        brace_idx = code.find("{", close_paren + 1)
        if brace_idx < 0:
            continue
        suffix = code[close_paren + 1 : brace_idx]
        if ";" in suffix or "\n" in suffix and re.search(
            r"^\s*(?:func|class|struct|enum|protocol|extension|var|let)\b",
            suffix,
            re.MULTILINE,
        ):
            continue
        body = _extract_balanced_braces(code, brace_idx)
        if body is None:
            continue
        functions.append((name, line_number_for_offset(code, match.start()), suffix, body))
    return functions


def check_ui_glass_and_header_chrome(root: Path, tracked_files: list[str]) -> list[str]:
    violations: list[str] = []
    pb_rel = "FlowDown/Interface/SupplementView/ProgressiveBlur.swift"

    for rel in tracked_files:
        if not (rel.startswith("FlowDown/") and rel.endswith(".swift")):
            continue
        path = root / rel
        if not path.is_file():
            continue
        raw = path.read_text(encoding="utf-8")
        needs_glass = "UIGlass" in raw
        needs_ca = rel != pb_rel and ("CAFilter" in raw or "CABackdropLayer" in raw)
        if not needs_glass and not needs_ca:
            continue
        code = strip_swift_comments(raw)

        if needs_glass:
            non_cat_lines = _non_catalyst_guard_lines(code)
            for match in GLASS_EFFECT_RE.finditer(code):
                line_no = line_number_for_offset(code, match.start())
                sym = match.group(0)
                if line_no not in non_cat_lines:
                    violations.append(
                        f"{rel}:{line_no}: [ui_glass_and_header_chrome] "
                        f"{sym} must be guarded by #if !targetEnvironment(macCatalyst)"
                    )
                if not _has_enclosing_ios26_availability(code, match.start()):
                    violations.append(
                        f"{rel}:{line_no}: [ui_glass_and_header_chrome] "
                        f"{sym} must be guarded by #available(iOS 26, *)"
                    )

        if needs_ca:
            for match in PRIVATE_CA_BLUR_LOOKUP_RE.finditer(code):
                line_no = line_number_for_offset(code, match.start())
                violations.append(
                    f"{rel}:{line_no}: [ui_glass_and_header_chrome] "
                    f"private CoreAnimation lookup {match.group(0)} is forbidden outside ProgressiveBlur.swift"
                )

    chat_rel = "FlowDown/Interface/ChatView/ChatView.swift"
    chat_path = root / chat_rel
    if chat_path.is_file():
        chat_code = strip_swift_comments(chat_path.read_text(encoding="utf-8"))
        hdr_match = re.search(
            r"\bclass\s+ChatHeaderGlassBackgroundContainerView\b[^{]*\{",
            chat_code,
        )
        if not hdr_match:
            violations.append(
                f"{chat_rel}:1: [ui_glass_and_header_chrome] "
                "missing ChatHeaderGlassBackgroundContainerView for iOS 26+ chat header glass"
            )
        else:
            hdr_body = _extract_balanced_braces(chat_code, hdr_match.end() - 1) or ""
            hdr_line = line_number_for_offset(chat_code, hdr_match.start())
            if "UIGlassContainerEffect" not in hdr_body:
                violations.append(
                    f"{chat_rel}:{hdr_line}: [ui_glass_and_header_chrome] "
                    "ChatHeaderGlassBackgroundContainerView must use UIGlassContainerEffect on iOS 26+"
                )
            if not re.search(r"\belse\b", hdr_body):
                violations.append(
                    f"{chat_rel}:{hdr_line}: [ui_glass_and_header_chrome] "
                    "ChatHeaderGlassBackgroundContainerView must keep an explicit pre-iOS 26 fallback branch"
                )

    fc_rel = "FlowDown/Interface/SupplementView/FloatingChrome.swift"
    fc_path = root / fc_rel
    if fc_path.is_file():
        fc_code = strip_swift_comments(fc_path.read_text(encoding="utf-8"))
        for edge_prop in ("topEdgeEffect.isHidden = true", "bottomEdgeEffect.isHidden = true"):
            if edge_prop not in fc_code:
                violations.append(
                    f"{fc_rel}:1: [ui_glass_and_header_chrome] "
                    f"FloatingChrome must hide system scroll edge via '{edge_prop}'"
                )
        if "UIBlurEffect(" not in fc_code:
            violations.append(
                f"{fc_rel}:1: [ui_glass_and_header_chrome] "
                "FloatingChrome must keep a UIBlurEffect fallback for pre-iOS 26 and Mac Catalyst"
            )

    return violations


def check_tiled_reply_rendering_and_coalescing(
    root: Path, tracked_files: list[str]
) -> list[str]:
    violations: list[str] = []

    for rel in tracked_files:
        if not (rel.startswith("FlowDown/Interface/") and rel.endswith(".swift")):
            continue
        path = root / rel
        if not path.is_file():
            continue
        raw = path.read_text(encoding="utf-8")
        if "drawHierarchy" not in raw and "snapshotView" not in raw:
            continue
        code = strip_swift_comments(raw)
        for match in DRAW_HIERARCHY_RE.finditer(code):
            line_no = line_number_for_offset(code, match.start())
            violations.append(
                f"{rel}:{line_no}: [tiled_reply_rendering_and_coalescing] "
                "drawHierarchy(...) drops off-screen tiles on tall replies; use CALayer.render(in:)"
            )
        if "snapshotView" in code:
            for name, fn_line, suffix, body in _iter_swift_functions(code):
                is_image_capture = bool(
                    re.search(r"->\s*UIImage\??\b", suffix)
                    or "UIGraphicsImageRenderer" in body
                )
                if is_image_capture and SNAPSHOT_VIEW_RE.search(body):
                    violations.append(
                        f"{rel}:{fn_line}: [tiled_reply_rendering_and_coalescing] "
                        f"'{name}' captures UIImage via snapshotView(...); use CALayer.render(in:) for tiled replies"
                    )

    adapter_rel = "FlowDown/Interface/MessageListView/MessageListView+Adapter.swift"
    adapter_path = root / adapter_rel
    if adapter_path.is_file():
        adapter_code = strip_swift_comments(adapter_path.read_text(encoding="utf-8"))
        row_img_fn = next(
            (fn for fn in _iter_swift_functions(adapter_code) if fn[0] == "image"),
            None,
        )
        if not row_img_fn or ".layer.render(" not in row_img_fn[3]:
            violations.append(
                f"{adapter_rel}:1: [tiled_reply_rendering_and_coalescing] "
                "MessageListView.image(ofRow:) must capture rows via layer.render(in:)"
            )

    capture_rel = "FlowDown/Interface/ConversationCaptureView/ConversationCaptureView.swift"
    capture_path = root / capture_rel
    if capture_path.is_file():
        capture_code = strip_swift_comments(capture_path.read_text(encoding="utf-8"))
        if ".layer.render(" not in capture_code:
            violations.append(
                f"{capture_rel}:1: [tiled_reply_rendering_and_coalescing] "
                "ConversationCaptureView must capture via layer.render(in:)"
            )
        if SNAPSHOT_VIEW_RE.search(capture_code):
            line_no = find_first_line(capture_code, "snapshotView(")
            violations.append(
                f"{capture_rel}:{line_no}: [tiled_reply_rendering_and_coalescing] "
                "ConversationCaptureView must not use snapshotView(...)"
            )

    md_rel = "FlowDown/Interface/MessageListView/Components/Support/ChatMarkdownView.swift"
    md_path = root / md_rel
    if md_path.is_file():
        md_code = strip_swift_comments(md_path.read_text(encoding="utf-8"))
        if not re.search(r"textLabelView\.tiledDrawing\s*=", md_code):
            violations.append(
                f"{md_rel}:1: [tiled_reply_rendering_and_coalescing] "
                "ChatMarkdownView must wire tiledDrawing onto textLabelView"
            )

    ai_rel = "FlowDown/Interface/MessageListView/Components/AiMessageView.swift"
    ai_path = root / ai_rel
    if ai_path.is_file():
        ai_code = strip_swift_comments(ai_path.read_text(encoding="utf-8"))
        tile_fn = next(
            (fn for fn in _iter_swift_functions(ai_code) if fn[0] == "updateTilesAfterListLayout"),
            None,
        )
        if not tile_fn or "setNeedsLayout()" not in tile_fn[3]:
            violations.append(
                f"{ai_rel}:1: [tiled_reply_rendering_and_coalescing] "
                "AiMessageView.updateTilesAfterListLayout() must call setNeedsLayout() on the tiled label"
            )

    list_rel = "FlowDown/Interface/MessageListView/MessageListView+RetainingListView.swift"
    list_path = root / list_rel
    if list_path.is_file():
        list_code = strip_swift_comments(list_path.read_text(encoding="utf-8"))
        layout_fn = next(
            (fn for fn in _iter_swift_functions(list_code) if fn[0] == "layoutContent"),
            None,
        )
        if not layout_fn or "updateTilesAfterListLayout()" not in layout_fn[3]:
            violations.append(
                f"{list_rel}:1: [tiled_reply_rendering_and_coalescing] "
                "RetainingListView.layoutContent() must invoke updateTilesAfterListLayout() on visible AiMessageViews"
            )

    main_ctrl_rel = "FlowDown/Interface/MainController/MainController.swift"
    main_ctrl_path = root / main_ctrl_rel
    if main_ctrl_path.is_file():
        mc_code = strip_swift_comments(main_ctrl_path.read_text(encoding="utf-8"))
        sched_fn = next(
            (fn for fn in _iter_swift_functions(mc_code) if fn[0] == "scheduleSidebarLayout"),
            None,
        )
        if not sched_fn or "CADisplayLink(" not in sched_fn[3] or ".common" not in sched_fn[3]:
            violations.append(
                f"{main_ctrl_rel}:1: [tiled_reply_rendering_and_coalescing] "
                "MainController.scheduleSidebarLayout() must coalesce drags onto CADisplayLink in .common mode"
            )

    return violations


def check_model_tool_definitions_and_registration(
    root: Path, tracked_files: list[str]
) -> list[str]:
    violations: list[str] = []
    mgr_rel = "FlowDown/Backend/ModelTools/ModelToolsManager.swift"
    mgr_path = root / mgr_rel
    mgr_code = (
        strip_swift_comments(mgr_path.read_text(encoding="utf-8"))
        if mgr_path.is_file()
        else None
    )

    for rel in tracked_files:
        if not (rel.startswith("FlowDown/Backend/ModelTools/") and rel.endswith(".swift")):
            continue
        if rel == mgr_rel or rel.startswith("FlowDown/Backend/ModelTools/Execution/"):
            continue
        path = root / rel
        if not path.is_file():
            continue
        code = strip_swift_comments(path.read_text(encoding="utf-8"))

        if mgr_code is not None and not rel.startswith("FlowDown/Backend/ModelTools/Core/"):
            for match in MODEL_TOOL_CLASS_RE.finditer(code):
                cls_name = match.group(1)
                if not re.search(rf"\b{re.escape(cls_name)}\s*\(", mgr_code):
                    line_no = line_number_for_offset(code, match.start())
                    violations.append(
                        f"{rel}:{line_no}: [model_tool_definitions] "
                        f"built-in tool '{cls_name}' is not registered in {mgr_rel}"
                    )

        for match in MODEL_TOOL_DUPLICATE_REASON_RE.finditer(code):
            line_no = line_number_for_offset(code, match.start())
            violations.append(
                f"{rel}:{line_no}: [model_tool_definitions] "
                'built-in tool must not manually declare "reason" parameter (ModelToolSet injects ModelToolReason)'
            )

    return violations


def check_model_tools_no_ui(root: Path, tracked_files: list[str]) -> list[str]:
    violations: list[str] = []
    for rel in tracked_files:
        if not (rel.startswith("FlowDown/Backend/ModelTools/") and rel.endswith(".swift")):
            continue
        path = root / rel
        if not path.is_file():
            continue
        code = strip_swift_comments(path.read_text(encoding="utf-8"))
        for label, pattern in MODEL_TOOL_FORBIDDEN_UI:
            for match in pattern.finditer(code):
                line_no = line_number_for_offset(code, match.start())
                violations.append(
                    f"{rel}:{line_no}: [model_tools_no_ui] "
                    f"ModelTools must not present UI (found {label})"
                )
    return violations


def check_boot_sequence_and_hardening(root: Path, _tracked_files: list[str]) -> list[str]:
    violations: list[str] = []
    main_rel = "FlowDown/main.swift"
    env_rel = "FlowDown/Application/AppEnvironment.swift"
    rec_rel = "FlowDown/Application/RecoveryMode.swift"

    env_path = root / env_rel
    if env_path.is_file():
        env_code = strip_swift_comments(env_path.read_text(encoding="utf-8"))
        if "LegacySQLiteReader.main()" not in env_code:
            violations.append(
                f"{env_rel}:1: [boot_sequence_and_hardening] "
                "AppEnvironment.Container.live() must initialize LegacySQLiteReader.main()"
            )
        if "Storage.db()" in env_code:
            violations.append(
                f"{env_rel}:1: [boot_sequence_and_hardening] "
                "AppEnvironment.Container.live() must not open legacy read-write Storage.db()"
            )

    rec_path = root / rec_rel
    if rec_path.is_file():
        rec_code = strip_swift_comments(rec_path.read_text(encoding="utf-8"))
        if "func assertSandboxed()" not in rec_code or "fatalError(" not in rec_code:
            violations.append(
                f"{rec_rel}:1: [boot_sequence_and_hardening] "
                "RecoveryMode.assertSandboxed() must fail fast via fatalError"
            )

    main_path = root / main_rel
    if not main_path.is_file():
        return violations

    main_code = strip_swift_comments(main_path.read_text(encoding="utf-8"))
    sandbox_guard = re.search(
        r"#if\s+!targetEnvironment\(simulator\)[\s\S]*?RecoveryMode\.assertSandboxed\(\)[\s\S]*?#endif",
        main_code,
    )
    if not sandbox_guard:
        violations.append(
            f"{main_rel}:1: [boot_sequence_and_hardening] "
            "main.swift must invoke RecoveryMode.assertSandboxed() under #if !targetEnvironment(simulator)"
        )

    storage_pos = main_code.find("AppEnvironment.bootstrap(")
    if storage_pos < 0:
        violations.append(
            f"{main_rel}:1: [boot_sequence_and_hardening] "
            "main.swift must bootstrap AppEnvironment before singletons"
        )
    else:
        if sandbox_guard and sandbox_guard.start() > storage_pos:
            line_no = line_number_for_offset(main_code, sandbox_guard.start())
            violations.append(
                f"{main_rel}:{line_no}: [boot_sequence_and_hardening] "
                "RecoveryMode.assertSandboxed() must run before AppEnvironment.bootstrap"
            )

        ordered_singletons = [
            "ModelManager.shared",
            "ModelToolsManager.shared",
            "ConversationManager.shared",
            "MCPService.shared",
            "UpdateManager.shared",
            "ChatSelection.shared",
        ]
        prev_label = "AppEnvironment.bootstrap"
        prev_pos = storage_pos
        for singleton in ordered_singletons:
            pos = main_code.find(singleton)
            if pos < 0:
                violations.append(
                    f"{main_rel}:1: [boot_sequence_and_hardening] "
                    f"main.swift is missing singleton initialization '{singleton}'"
                )
                continue
            if pos < prev_pos:
                line_no = line_number_for_offset(main_code, pos)
                violations.append(
                    f"{main_rel}:{line_no}: [boot_sequence_and_hardening] "
                    f"'{singleton}' must initialize after '{prev_label}'"
                )
            prev_label = singleton
            prev_pos = pos

    in_house_pos = main_code.find('prefix: "in-house."')
    if in_house_pos >= 0:
        debug_block = re.search(
            r"#if\s+DEBUG\b[\s\S]*?prefix:\s*\"in-house\.[\s\S]*?#endif",
            main_code,
        )
        if not debug_block:
            line_no = line_number_for_offset(main_code, in_house_pos)
            violations.append(
                f"{main_rel}:{line_no}: [boot_sequence_and_hardening] "
                'in-house UserDefaults prefix must stay guarded under #if DEBUG'
            )

    return violations


def _extract_balanced_parens(text: str, open_paren_index: int) -> tuple[str, int] | None:
    depth = 0
    in_str = False
    i = open_paren_index
    n = len(text)
    while i < n:
        ch = text[i]
        if in_str:
            if ch == "\\":
                i += 2
                continue
            if ch == '"':
                in_str = False
            i += 1
            continue
        if ch == '"':
            in_str = True
        elif ch == "(":
            depth += 1
        elif ch == ")":
            depth -= 1
            if depth == 0:
                return text[open_paren_index + 1 : i], i
        i += 1
    return None


def _extract_balanced_braces(text: str, open_brace_index: int) -> str | None:
    depth = 0
    in_str = False
    i = open_brace_index
    n = len(text)
    while i < n:
        ch = text[i]
        if in_str:
            if ch == "\\":
                i += 2
                continue
            if ch == '"':
                in_str = False
            i += 1
            continue
        if ch == '"':
            in_str = True
        elif ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
            if depth == 0:
                return text[open_brace_index + 1 : i]
        i += 1
    return None


def check_test_predicate_purity(root: Path, tracked_files: list[str]) -> list[str]:
    violations: list[str] = []
    test_files = [
        f
        for f in tracked_files
        if f.startswith("FlowDownUnitTests/") and f.endswith(".swift")
    ]
    for rel in test_files:
        path = root / rel
        if not path.is_file():
            continue
        raw = path.read_text(encoding="utf-8")
        if ".enabled" not in raw:
            continue
        code = strip_swift_comments(raw)
        for attr in re.finditer(r"@(?:Test|Suite)\s*\(", code):
            extracted = _extract_balanced_parens(code, attr.end() - 1)
            if not extracted:
                continue
            attr_args, _ = extracted
            for enabled in re.finditer(r"\.enabled\s*\(", attr_args):
                inner = _extract_balanced_parens(attr_args, enabled.end() - 1)
                if not inner:
                    continue
                expr, _ = inner
                if not re.match(r"\s*if\s*:", expr):
                    continue
                if TEST_PREDICATE_FORBIDDEN_RE.search(expr):
                    line_no = line_number_for_offset(
                        code, attr.end() + enabled.start()
                    )
                    violations.append(
                        f"{rel}:{line_no}: [test_predicate_purity] "
                        ".enabled(if:) predicate must not invoke #expect, #require, or Issue.record"
                    )
                ident_match = re.match(r"\s*if\s*:\s*([A-Za-z_][A-Za-z0-9_]*)\b", expr)
                if ident_match:
                    ident = ident_match.group(1)
                    decl_re = re.compile(
                        rf"\b(?:var|func)\s+{re.escape(ident)}\b[^{{]*\{{"
                    )
                    for decl in decl_re.finditer(code):
                        body = _extract_balanced_braces(code, decl.end() - 1)
                        if body and TEST_PREDICATE_FORBIDDEN_RE.search(body):
                            line_no = line_number_for_offset(code, decl.start())
                            violations.append(
                                f"{rel}:{line_no}: [test_predicate_purity] "
                                f"enablement probe '{ident}' must not invoke #expect, #require, or Issue.record"
                            )
    return violations


def _parse_workflow_jobs(text: str) -> dict[str, list[tuple[int, str, str]]]:
    """Minimal line-based parser returning job_id -> [(line_no, step_name, step_body)]."""
    jobs: dict[str, list[tuple[int, str, str]]] = {}
    lines = text.splitlines()
    in_jobs = False
    current_job: str | None = None
    in_steps = False
    step_start = 0
    step_name = ""
    step_lines: list[str] = []

    def flush_step() -> None:
        nonlocal step_name, step_lines, step_start
        if current_job is not None and step_lines:
            jobs[current_job].append((step_start, step_name, "\n".join(step_lines)))
        step_name = ""
        step_lines = []

    for idx, raw in enumerate(lines, 1):
        stripped = raw.strip()
        if not stripped or stripped.startswith("#"):
            if step_lines:
                step_lines.append(raw)
            continue
        indent = len(raw) - len(raw.lstrip(" "))
        if indent == 0:
            flush_step()
            in_jobs = stripped == "jobs:"
            current_job = None
            in_steps = False
            continue
        if not in_jobs:
            continue
        if indent == 2 and stripped.endswith(":"):
            flush_step()
            current_job = stripped[:-1]
            jobs.setdefault(current_job, [])
            in_steps = False
            continue
        if current_job is None:
            continue
        if indent == 4 and stripped == "steps:":
            flush_step()
            in_steps = True
            continue
        if indent == 4 and stripped.endswith(":"):
            flush_step()
            in_steps = False
            continue
        if in_steps:
            if indent == 6 and stripped.startswith("- "):
                flush_step()
                step_start = idx
                step_name = stripped[2:]
                step_lines = [raw]
            elif step_lines:
                step_lines.append(raw)
    flush_step()
    return jobs


def check_ci_and_xcode_cloud(root: Path, _tracked_files: list[str]) -> list[str]:
    violations: list[str] = []

    post_clone = root / "ci_scripts/ci_post_clone.sh"
    if post_clone.is_file():
        pc_text = post_clone.read_text(encoding="utf-8")
        if "IDESkipPackagePluginFingerprintValidatation -bool YES" not in pc_text:
            violations.append(
                "ci_scripts/ci_post_clone.sh:1: [ci_and_xcode_cloud] "
                "must set IDESkipPackagePluginFingerprintValidatation -bool YES for Xcode Cloud"
            )
        for sm in ("Frameworks/ChatClientKit", "Frameworks/mlx-swift-lm"):
            if sm not in pc_text:
                violations.append(
                    f"ci_scripts/ci_post_clone.sh:1: [ci_and_xcode_cloud] "
                    f"must verify submodule '{sm}' is checked out"
                )

    build_step_re = re.compile(
        r"\b(?:make\s+(?:build|test|archive)|xcodebuild\b[^\n]*\b(?:build|test|archive)\b)"
    )
    metal_step_re = re.compile(
        r"(?:install-metal-toolchain|-downloadComponent\s+MetalToolchain)"
    )

    for wf_rel in (".github/workflows/ci.yml", ".github/workflows/test.yml", ".github/workflows/housekeeping.yml"):
        wf_path = root / wf_rel
        if not wf_path.is_file():
            continue
        jobs = _parse_workflow_jobs(wf_path.read_text(encoding="utf-8"))
        for job_id, steps in jobs.items():
            first_build_idx: int | None = None
            first_build_line = 1
            first_metal_idx: int | None = None
            first_xcode_idx: int | None = None
            for i, (line_no, _name, body) in enumerate(steps):
                if "select_newest_xcode.sh" in body and first_xcode_idx is None:
                    first_xcode_idx = i
                if metal_step_re.search(body) and first_metal_idx is None:
                    first_metal_idx = i
                if build_step_re.search(body) and first_build_idx is None:
                    # Handle commands where MetalToolchain download is in the same step before build.
                    metal_m = metal_step_re.search(body)
                    build_m = build_step_re.search(body)
                    if metal_m and build_m and metal_m.start() < build_m.start():
                        if first_metal_idx is None:
                            first_metal_idx = i
                    first_build_idx = i
                    first_build_line = line_no
            if first_build_idx is not None:
                if first_metal_idx is None or first_metal_idx > first_build_idx:
                    violations.append(
                        f"{wf_rel}:{first_build_line}: [ci_and_xcode_cloud] "
                        f"job '{job_id}' must install/download MetalToolchain before building or testing"
                    )
                if first_xcode_idx is None or first_xcode_idx > first_build_idx:
                    violations.append(
                        f"{wf_rel}:{first_build_line}: [ci_and_xcode_cloud] "
                        f"job '{job_id}' must run select_newest_xcode.sh before building or testing"
                    )

    xcconfig = root / "FlowDown/Configuration/Base.xcconfig"
    if xcconfig.is_file():
        xc_text = xcconfig.read_text(encoding="utf-8")
        if "CLOUDKIT_SYNC_CONTAINER_IDENTIFIER" not in xc_text:
            violations.append(
                "FlowDown/Configuration/Base.xcconfig:1: [ci_and_xcode_cloud] "
                "missing CLOUDKIT_SYNC_CONTAINER_IDENTIFIER"
            )
    for ent_rel in (
        "FlowDown/Resources/Entitlements/Entitlements-iOS.entitlements",
        "FlowDown/Resources/Entitlements/Entitlements-Catalyst.entitlements",
    ):
        ent_path = root / ent_rel
        if ent_path.is_file():
            ent_text = ent_path.read_text(encoding="utf-8")
            if "$(CLOUDKIT_SYNC_CONTAINER_IDENTIFIER)" not in ent_text:
                violations.append(
                    f"{ent_rel}:1: [ci_and_xcode_cloud] "
                    "entitlements must reference $(CLOUDKIT_SYNC_CONTAINER_IDENTIFIER)"
                )
    scheme_path = root / "FlowDown.xcodeproj/xcshareddata/xcschemes/FlowDown.xcscheme"
    if scheme_path.is_file():
        scheme_text = scheme_path.read_text(encoding="utf-8")
        if "CLOUDKIT_SYNC_CONTAINER_IDENTIFIER" not in scheme_text:
            violations.append(
                "FlowDown.xcodeproj/xcshareddata/xcschemes/FlowDown.xcscheme:1: "
                "[ci_and_xcode_cloud] scheme must generate CloudKitConfig.swift from CLOUDKIT_SYNC_CONTAINER_IDENTIFIER"
            )

    return violations


def check_structural_hygiene(root: Path, tracked_files: list[str]) -> list[str]:
    violations: list[str] = []

    # 1. Zero broken symlinks in tracked tree.
    for rel in tracked_files:
        path = root / rel
        if path.is_symlink() and not path.exists():
            violations.append(
                f"{rel}:1: [structural_hygiene] broken tracked symlink"
            )

    # 2. Zero stale membershipExceptions in FlowDown.xcodeproj/project.pbxproj.
    pbx_rel = "FlowDown.xcodeproj/project.pbxproj"
    pbx_path = root / pbx_rel
    if pbx_path.is_file():
        pbx = pbx_path.read_text(encoding="utf-8")
        exception_owner_dir: dict[str, str] = {}
        for m in re.finditer(
            r"([0-9A-F]{24})\s*/\*\s*([^*]+?)\s*\*/\s*=\s*\{\s*isa = PBXFileSystemSynchronizedRootGroup;(.*?)\n\t\t\};",
            pbx,
            re.DOTALL,
        ):
            _gid, comment, body = m.group(1), m.group(2), m.group(3)
            path_m = re.search(r'path\s*=\s*(?:"([^"]+)"|([^;]+));', body)
            base_dir = (path_m.group(1) or path_m.group(2)).strip() if path_m else comment.strip()
            exc_block = re.search(r"exceptions\s*=\s*\((.*?)\);", body, re.DOTALL)
            if exc_block:
                for eid in re.findall(r"([0-9A-F]{24})\s*/\*", exc_block.group(1)):
                    exception_owner_dir[eid] = base_dir

        for m in re.finditer(
            r"([0-9A-F]{24})\s*/\*[^*]*\*/\s*=\s*\{\s*isa = PBXFileSystemSynchronizedBuildFileExceptionSet;(.*?)\n\t\t\};",
            pbx,
            re.DOTALL,
        ):
            eid, body = m.group(1), m.group(2)
            base_dir = exception_owner_dir.get(eid, "")
            mm = re.search(r"membershipExceptions\s*=\s*\((.*?)\);", body, re.DOTALL)
            if not mm:
                continue
            block_start = m.start(2) + mm.start(1)
            for item_m in re.finditer(r'"([^"]+)"|([A-Za-z0-9_./+-]+)', mm.group(1)):
                item = item_m.group(1) or item_m.group(2)
                if not item:
                    continue
                target = root / base_dir / item if base_dir else root / item
                if not target.exists():
                    line_no = line_number_for_offset(pbx, block_start + item_m.start())
                    violations.append(
                        f"{pbx_rel}:{line_no}: [structural_hygiene] "
                        f"stale membershipException '{base_dir}/{item}' does not exist"
                    )

    # 3. Zero multi-statement semicolon cramming outside strings/comments in Swift files.
    for rel in tracked_files:
        if not rel.endswith(".swift") or rel.startswith("Frameworks/mlx-swift-lm/"):
            continue
        path = root / rel
        if not path.is_file() or path.is_symlink():
            continue
        code = path.read_text(encoding="utf-8", errors="ignore")
        if ";" not in code:
            continue
        for line_no, cleaned in strip_swift_strings_and_comments(code):
            if ";" in cleaned:
                violations.append(
                    f"{rel}:{line_no}: [structural_hygiene] "
                    "semicolon statement separator is forbidden in Swift files"
                )

    # 4. Zero hardcoded secret tokens in tracked source/config/plist files.
    for rel in tracked_files:
        if rel.startswith("Frameworks/mlx-swift-lm/"):
            continue
        path = root / rel
        if path.suffix not in SECRET_SCAN_SUFFIXES or not path.is_file() or path.is_symlink():
            continue
        text = path.read_text(encoding="utf-8", errors="ignore")
        for label, pattern in SECRET_PATTERNS:
            for match in pattern.finditer(text):
                line_no = line_number_for_offset(text, match.start())
                violations.append(
                    f"{rel}:{line_no}: [structural_hygiene] "
                    f"possible hardcoded {label} detected"
                )

    return violations


def check_english_code_text(root: Path, tracked_files: list[str]) -> list[str]:
    violations: list[str] = []
    prefixes = (
        "FlowDown/",
        "FlowDownKeyboard/",
        "FlowDownTranslationProvider/",
        "FlowDownWidgets/",
        "Resources/DevKit/scripts/",
        "ci_scripts/",
    )
    for rel in tracked_files:
        if not rel.startswith(prefixes) or not rel.endswith((".swift", ".py", ".sh")):
            continue
        if rel in ENGLISH_CODE_CJK_ALLOWLIST:
            continue
        path = root / rel
        if not path.is_file() or path.is_symlink():
            continue
        for line_no, line in enumerate(
            path.read_text(encoding="utf-8", errors="ignore").splitlines(), 1
        ):
            if CJK_RE.search(line):
                violations.append(
                    f"{rel}:{line_no}: [english_code_text] "
                    "non-English CJK text in code/comments/logs"
                )
    return violations


MENUS_DIR = "FlowDown/Backend/Menus/"
MENU_PREVIEW_HELPER = "FlowDown/Backend/Menus/MenuPreview.swift"

MENU_UNIFICATION_PATTERNS: dict[str, re.Pattern[str]] = {
    "menus_through_host": re.compile(
        r"\b(?:UIContextMenuConfiguration|UISwipeActionsConfiguration|UIContextualAction|UIDragItem)"
        r"\s*(?:\.\s*init\s*)?\("
        r"|\.\s*init\s*\(\s*identifier\s*:[^)\n]*\bpreviewProvider\s*:"
    ),
    "bar_menu_through_host": re.compile(
        r"\bUIBarButtonItem\s*(?:\.\s*init\s*)?\((?:[^()]|\((?:[^()]|\([^()]*\))*\))*?\bmenu\s*:"
        r"|\.menu\s*=(?!=)"
        r"|^[ \t]*menu\s*=\s*UIMenu\b",
        re.MULTILINE,
    ),
    "targeted_preview_in_helper": re.compile(r"\bUITargetedPreview\s*(?:\.\s*init\s*)?\("),
    "no_deferred_menu_cached": re.compile(r"\bUIDeferredMenuElement\s*[({]"),
    "no_destructive_full_swipe": re.compile(r"\bperformsFirstActionWithFullSwipe\s*=\s*true\b"),
    "no_network_in_menu_builder": re.compile(r"\b(?:URLSession|fetchModelList|listModels)\b"),
}

MENU_UNIFICATION_ADVICE: dict[str, str] = {
    "menus_through_host": "Build context menus, swipe actions, and drag items through FlowDown/Backend/Menus/MenuHost.swift.",
    "bar_menu_through_host": "Attach bar and button menus through MenuHost / UIBarButtonItem+Duo.",
    "targeted_preview_in_helper": "Build UITargetedPreview through FlowDown/Backend/Menus/MenuPreview.swift (checks view.window != nil).",
    "no_deferred_menu_cached": "Use UIDeferredMenuElement.uncached { ... } instead of cached UIDeferredMenuElement.",
    "no_destructive_full_swipe": "Disable performsFirstActionWithFullSwipe whenever a swipe configuration contains a destructive action.",
    "no_network_in_menu_builder": "Never perform network requests inside FlowDown/Backend/Menus/ (preserves Mac Catalyst #221/#243 cache contract).",
}

# Final steady-state exact-count allowlists (Stage 5 complete; all temporary migration entries retired).
# Both increases and stale counts fail lint; only permanent architectural hosts remain below.
MENU_GUARD_ALLOWLISTS: dict[str, dict[str, tuple[int, str]]] = {
    "menus_through_host": {
        # Permanent host for PR #505/#506 solid message context menu preview card.
        "FlowDown/Interface/MessageListView/MessageListRowView.swift": (
            1,
            "permanent PR #505/#506 solid message preview card host",
        ),
    },
    "bar_menu_through_host": {
        # Permanent chrome forwarding wrapper: copies UIBarButtonItem.menu onto its floating UIButton.
        "FlowDown/Interface/SupplementView/FadeBarNavigationController.swift": (
            2,
            "permanent floating chrome wrapper forwarding UIBarButtonItem.menu",
        ),
    },
    "targeted_preview_in_helper": {
        # Permanent exception preserving PR #505/#506 solid message preview card and landing animation.
        "FlowDown/Interface/MessageListView/MessageListRowView.swift": (
            3,
            "permanent PR #505/#506 solid message context menu preview card",
        ),
    },
    "no_deferred_menu_cached": {},
    "no_destructive_full_swipe": {},
    "no_network_in_menu_builder": {},
}


def _menu_guard_in_scope(rule_name: str, rel: str) -> bool:
    if rule_name == "menus_through_host":
        return not rel.startswith(MENUS_DIR)
    if rule_name == "bar_menu_through_host":
        return not rel.startswith(MENUS_DIR)
    if rule_name == "targeted_preview_in_helper":
        return rel != MENU_PREVIEW_HELPER
    if rule_name == "no_network_in_menu_builder":
        return rel.startswith(MENUS_DIR)
    return True


def check_menu_unification_guards(
    root: Path,
    tracked_files: list[str],
    *,
    allowlists: dict[str, dict[str, tuple[int, str]]] | None = None,
) -> list[str]:
    violations: list[str] = []
    active_allowlists = MENU_GUARD_ALLOWLISTS if allowlists is None else allowlists

    scoped_files: list[tuple[str, str]] = []
    for rel in tracked_files:
        if not rel.endswith(".swift"):
            continue
        if not (
            rel.startswith("FlowDown/")
            or rel.startswith("FlowDownKeyboard/")
            or rel.startswith("FlowDownTranslationProvider/")
        ):
            continue
        if rel.startswith(("Frameworks/", "FlowDownUnitTests/")):
            continue
        path = root / rel
        if not path.is_file() or path.is_symlink():
            continue
        raw = path.read_text(encoding="utf-8", errors="ignore")
        cleaned = "\n".join(line for _, line in strip_swift_strings_and_comments(raw))
        scoped_files.append((rel, cleaned))

    for rule_name, pattern in MENU_UNIFICATION_PATTERNS.items():
        allowlist = active_allowlists.get(rule_name, {})
        advice = MENU_UNIFICATION_ADVICE[rule_name]
        seen_allowlisted: set[str] = set()

        for rel, cleaned in scoped_files:
            if not _menu_guard_in_scope(rule_name, rel):
                continue

            if rule_name == "no_destructive_full_swipe":
                has_destructive_swipe = bool(
                    re.search(r"\bUIContextualAction\b", cleaned)
                    and re.search(r"\.destructive\b", cleaned)
                )
                matches = list(pattern.finditer(cleaned)) if has_destructive_swipe else []
            else:
                matches = list(pattern.finditer(cleaned))

            count = len(matches)
            first_line = line_number_for_offset(cleaned, matches[0].start()) if matches else 1

            if rel in allowlist:
                seen_allowlisted.add(rel)
                expected, _reason = allowlist[rel]
                if count > expected:
                    violations.append(
                        f"{rel}:{first_line}: [menu_unification_guards:{rule_name}] "
                        f"found {count} match(es), exact allowlist expects {expected} "
                        f"(new direct menu construction outside MenuHost). {advice}"
                    )
                elif count < expected:
                    violations.append(
                        f"{rel}:1: [menu_unification_guards:{rule_name}] "
                        f"found {count} match(es), exact allowlist expects {expected} "
                        f"(stale allowlist count -- lower or remove entry)."
                    )
            elif count > 0:
                violations.append(
                    f"{rel}:{first_line}: [menu_unification_guards:{rule_name}] "
                    f"found {count} match(es). {advice}"
                )

        for rel in sorted(set(allowlist) - seen_allowlisted):
            violations.append(
                f"{rel}:1: [menu_unification_guards:{rule_name}] "
                "stale allowlist entry -- file no longer exists in tracked files."
            )

    return violations


LOG_CALL_RE = re.compile(
    r"(?<!func )\b(?:debugFile|infoFile|errorFile)\s*\(|\bSyncLog\.(?:info|error)\s*\(|"
    r"\blog\s*\((?=\s*\.(?:debug|info|error)\b)|"
    r"\b[lL]ogger(?:\.\w+)?\.(?:log|debug|info|notice|warning|error|fault|critical)\s*\("
)
LOG_PRIVACY_RE = re.compile(r"\s*,\s*privacy\s*:.*\Z", re.S)
LOG_ERROR_TEXT_RE = re.compile(
    r"\A(?:\w+\.)*(?:e|error|\w+Error)\Z|\.localizedDescription\b|"
    r"\bString\(\s*(?:describing|reflecting)\s*:\s*(?:\w+\.)*(?:e|error|\w+Error)\b"
)
LOG_FILE_NAME_RE = re.compile(
    r"\A(?:path|(?:\w+\.)*(?:relPath|relativePath|packagePath|package|packageURL))\Z|"
    r"\A(?:\w+\.)*(?:package|packageURL)\.(?:path|lastPathComponent)\Z"
)


def check_log_privacy(root: Path, tracked_files: list[str]) -> list[str]:
    """A person sends the log with a report: no error's own text and no name a person gave to a conversation's file."""
    violations: list[str] = []
    for rel in tracked_files:
        if not (rel.startswith(("FlowDown/", "FlowDownFileProvider/", "FlowDownKeyboard/", "Frameworks/Storage/Sources/")) and rel.endswith(".swift")):
            continue
        path = root / rel
        if not path.is_file():
            continue
        code = path.read_text(encoding="utf-8")
        for call in LOG_CALL_RE.finditer(code):
            if code[code.rfind("\n", 0, call.start()) + 1 : call.start()].lstrip().startswith("//"):
                continue
            extracted = _extract_balanced_parens(code, call.end() - 1)
            if not extracted:
                continue
            args, _ = extracted
            for opening in re.finditer(r"\\\(", args):
                inner = _extract_balanced_parens(args, opening.end() - 1)
                if not inner:
                    continue
                value = LOG_PRIVACY_RE.sub("", inner[0]).strip()
                if LOG_ERROR_TEXT_RE.search(value):
                    advice = "log the error's code (`error.logCode`), its text may hold a name or an address"
                elif LOG_FILE_NAME_RE.search(value):
                    advice = "log `SyncLog.package(...)`, a person may have named the file or its folder"
                else:
                    continue
                line_no = line_number_for_offset(code, call.end() + opening.start())
                violations.append(f"{rel}:{line_no}: [log_privacy] `{value}` in a log line: {advice}")
    return violations


CHECKS = [
    ("product_name_localization", check_product_name_localization),
    ("no_api_key_text", check_no_api_key_text),
    ("shell_script_hygiene", check_shell_script_hygiene),
    ("submodule_override", check_submodule_override),
    ("ui_edge_blur_scroll_edge", check_ui_edge_blur_scroll_edge),
    ("ui_glass_and_header_chrome", check_ui_glass_and_header_chrome),
    ("tiled_reply_rendering_and_coalescing", check_tiled_reply_rendering_and_coalescing),
    ("model_tools_no_ui", check_model_tools_no_ui),
    ("model_tool_definitions", check_model_tool_definitions_and_registration),
    ("boot_sequence_and_hardening", check_boot_sequence_and_hardening),
    ("test_predicate_purity", check_test_predicate_purity),
    ("ci_and_xcode_cloud", check_ci_and_xcode_cloud),
    ("structural_hygiene", check_structural_hygiene),
    ("english_code_text", check_english_code_text),
    ("menu_unification_guards", check_menu_unification_guards),
    ("log_privacy", check_log_privacy),
]


def run_all_checks(root: Path) -> list[str]:
    tracked_files = list_tracked_files(root)
    violations: list[str] = []
    for _name, check in CHECKS:
        violations.extend(check(root, tracked_files))
    return violations


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Verify FlowDown repository invariants.")
    parser.add_argument(
        "--root",
        type=Path,
        default=default_repo_root(),
        help="Repository root directory to inspect.",
    )
    args = parser.parse_args(argv)

    violations = run_all_checks(args.root.resolve())
    if violations:
        for item in violations:
            print(f"[-] {item}", file=sys.stderr)
        print(
            f"[-] check_repo_invariants: found {len(violations)} violation(s)",
            file=sys.stderr,
        )
        return 1

    print(f"[+] check_repo_invariants: all {len(CHECKS)} checks passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
