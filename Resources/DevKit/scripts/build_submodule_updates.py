#!/usr/bin/env python3
"""Builds the app with the staged submodule updates, and takes back those it does not build with.

    build_submodule_updates.py <build command> [argument ...]

The Housekeeping workflow moves every submodule to the newest commit of its upstream. One that the runner's
Xcode cannot compile must not stop the others, so it goes back to the commit recorded in HEAD. Fails only when
the app does not build without the updates either.

Writes two Markdown lists to $GITHUB_OUTPUT: `updated` and `held_back`. The pull request shows both, and
housekeeping_status.py keeps an issue about what is held back.
"""

from __future__ import annotations

import os
import subprocess
import sys
from typing import NamedTuple


class Update(NamedTuple):
    path: str
    recorded: str
    newest: str

    @property
    def name(self) -> str:
        return os.path.basename(self.path)


def git(*arguments: str) -> str:
    return subprocess.run(["git", *arguments], check=True, stdout=subprocess.PIPE, text=True).stdout


def staged_updates() -> list[Update]:
    updates = []
    for line in git("diff", "--cached", "--raw", "--no-abbrev", "--no-renames", "HEAD").splitlines():
        fields, path = line.split("\t", 1)
        old_mode, new_mode, recorded, newest, _ = fields.lstrip(":").split()
        if old_mode == new_mode == "160000":
            updates.append(Update(path, recorded, newest))
    return updates


def place(update: Update, commit: str) -> None:
    """Stages the commit as well: the FlowDown scheme checks out what the index says before every build."""
    git("update-index", "--cacheinfo", f"160000,{commit},{update.path}")
    git("submodule", "update", "--quiet", "--recursive", "--", update.path)


def held_back_updates(updates: list[Update], builds) -> list[Update] | None:
    """The updates taken back, or None when the app does not build without them either."""
    if builds():
        return []
    for update in updates:
        place(update, update.recorded)
    if len(updates) < 2:
        return updates if updates and builds() else None

    held_back = []
    for update in updates:
        place(update, update.newest)
        if not builds():
            place(update, update.recorded)
            held_back.append(update)
    if len(held_back) == len(updates) and not builds():
        return None
    return held_back


def main() -> int:
    command = sys.argv[1:]
    if not command:
        print(__doc__, file=sys.stderr)
        return 2

    updates = staged_updates()
    held_back = held_back_updates(updates, lambda: subprocess.run(command).returncode == 0)
    if held_back is None:
        print("[-] the app does not build, with or without the submodule updates", file=sys.stderr)
        return 1

    updated = [
        f"- **{update.name}**: `{update.recorded[:7]}` → `{update.newest[:7]}`"
        for update in updates if update not in held_back
    ]
    kept = [
        f"- **{update.name}** stays at `{update.recorded[:7]}`: the app does not build with `{update.newest[:7]}`"
        for update in held_back
    ]
    with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8") as output:
        for name, lines in (("updated", updated), ("held_back", kept)):
            output.write("\n".join([f"{name}<<EOF", *lines, "EOF", ""]))
    print("\n".join(["[+] built", *updated, *(line.replace("- ", "::warning::", 1) for line in kept)]))
    return 0


if __name__ == "__main__":
    sys.exit(main())
