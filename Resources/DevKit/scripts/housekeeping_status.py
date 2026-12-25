#!/usr/bin/env python3
"""Decides whether the Housekeeping workflow has to run, and keeps its two issues.

    housekeeping_status.py due      prints due=true or due=false for $GITHUB_OUTPUT
    housekeeping_status.py report   opens, updates or closes the issues after a run

Runs in the workflow, with the gh CLI and GITHUB_REF_NAME, GITHUB_RUN_ID and GITHUB_EVENT_NAME of the run.
`report` also takes HELD_BACK, the list from build_submodule_updates.py.

GitHub gives a job up when it has no macOS runner for it: the run is red, the job has no steps. That is not
a failure of the updates, so it is tried again at the day's next slot and counted on its own. The next slot
also runs when main moved during a run, because the updates then wait in the open pull request.

A submodule the app does not build with is no failure either: the run is green and updates the rest. The
second issue names it, is opened once and never commented on until everything is updated again.
"""

from __future__ import annotations

import datetime
import json
import os
import subprocess
import sys

WORKFLOW = "housekeeping.yml"
JOB = "Housekeeping"
BRANCH = "housekeeping/updates"
ISSUE_TITLE = "Daily Dependency Updates Are Failing"
HELD_BACK_TITLE = "Dependencies Held Back"

# An issue is opened for this many failures in a row, or this many tries in a row without a runner (two days).
FAILURES = 2
TRIES_WITHOUT_RUNNER = 6

SUCCESS, FAILURE, NO_RUNNER, OTHER = "success", "failure", "no runner", "other"


def gh(*arguments: str) -> str:
    return subprocess.run(["gh", *arguments], check=True, stdout=subprocess.PIPE, text=True).stdout


def outcome(run_id: int) -> tuple[str, str]:
    """What the run came to, and a line about it."""
    run = json.loads(gh("run", "view", str(run_id), "--json", "url,createdAt,jobs"))
    line = f"{run['createdAt'][:10]}: {run['url']}"
    job = next((job for job in run["jobs"] if job["name"] == JOB), None)
    if job is None or job["conclusion"] in ("", "skipped"):
        return OTHER, line
    if job["conclusion"] == "success":
        return SUCCESS, line
    if not job["steps"]:
        return NO_RUNNER, f"{line} (no macOS runner)"
    if job["conclusion"] == "cancelled":
        return OTHER, line
    failed = [step["name"] for step in job["steps"] if step["conclusion"] == "failure"]
    return FAILURE, f"{line} ({', '.join(failed) or job['conclusion']})"


def earlier_runs(*arguments: str) -> list[int]:
    """The workflow's other runs on this branch, the newest first."""
    runs = json.loads(gh(
        "run", "list", "--workflow", WORKFLOW, "--branch", os.environ["GITHUB_REF_NAME"],
        "--limit", "30", "--json", "databaseId", *arguments,
    ))
    current = int(os.environ["GITHUB_RUN_ID"])
    return [run["databaseId"] for run in runs if run["databaseId"] != current]


def pull_request_waits() -> bool:
    pulls = json.loads(gh("pr", "list", "--head", BRANCH, "--state", "open", "--json", "isCrossRepository"))
    return any(not pull["isCrossRepository"] for pull in pulls)


def is_due() -> bool:
    """A run started by hand always is; a scheduled one until the day's run failed or its updates are on main."""
    if os.environ["GITHUB_EVENT_NAME"] != "schedule":
        return True
    today = datetime.datetime.now(datetime.timezone.utc).date().isoformat()
    outcomes = {outcome(run)[0] for run in earlier_runs("--created", f">={today}")}
    if FAILURE in outcomes:
        return False
    return SUCCESS not in outcomes or pull_request_waits()


def find_issues(title: str) -> list[dict]:
    """The workflow's issues with this title, the newest first."""
    issues = json.loads(gh(
        "issue", "list", "--state", "all", "--limit", "1000", "--json", "number,title,body,state,author",
    ))
    found = [issue for issue in issues if issue["title"] == title and issue["author"]["is_bot"]]
    return sorted(found, key=lambda issue: issue["number"], reverse=True)


def open_issue(title: str) -> dict | None:
    return next((issue for issue in find_issues(title) if issue["state"] == "OPEN"), None)


def report_held_back(held_back: list[str], line: str) -> None:
    """After a successful run: one issue while anything is held back, its text always the current list."""
    if not held_back:
        if (issue := open_issue(HELD_BACK_TITLE)) is not None:
            gh("issue", "close", str(issue["number"]), "--comment", f"Nothing is held back any more. {line}")
        return
    body = "\n".join([
        "The app does not build with the newest commit of these submodules, so they stay at the last one that "
        "works. Everything else is updated every day.", "", *held_back, "",
        "Every run tries again. This list changes without a comment, and the issue closes once nothing is held back.",
    ])
    newest = next(iter(find_issues(HELD_BACK_TITLE)), None)
    if newest is not None and newest["state"] == "OPEN":
        if newest["body"].replace("\r\n", "\n").strip() != body:
            gh("issue", "edit", str(newest["number"]), "--body", body)
        return
    # Closed by a person while the same submodules stay at the same commits: it was read, so no second one.
    if newest is not None and all(entry.split(":")[0] in newest["body"] for entry in held_back):
        return
    gh("issue", "create", "--title", HELD_BACK_TITLE, "--body", body)


def report() -> None:
    current, line = outcome(int(os.environ["GITHUB_RUN_ID"]))
    print(f"[+] {current}: {line}")

    if current == SUCCESS:
        if (issue := open_issue(ISSUE_TITLE)) is not None:
            gh("issue", "close", str(issue["number"]), "--comment", f"Works again. {line}")
        report_held_back(os.environ.get("HELD_BACK", "").strip().splitlines(), line)
        return
    if current == NO_RUNNER:
        print("::warning::GitHub had no macOS runner. Nothing failed; the next slot tries again.")
    if current not in (FAILURE, NO_RUNNER):
        return

    # The same outcome in a row, this run first. Runs without a runner do not interrupt a row of failures.
    limit = FAILURES if current == FAILURE else TRIES_WITHOUT_RUNNER
    lines = [line]
    for run in earlier_runs():
        if len(lines) == limit:
            break
        kind, line = outcome(run)
        if kind == current:
            lines.append(line)
        elif kind == SUCCESS or kind == FAILURE:
            break

    issue = open_issue(ISSUE_TITLE)
    if issue is not None:
        # Nothing new to say while GitHub has no runner.
        if current == FAILURE:
            gh("issue", "comment", str(issue["number"]), "--body", f"Failed again.\n\n- {lines[0]}")
        return
    if len(lines) < limit:
        return
    reason = (
        "The last runs of the Housekeeping workflow failed in the step named, so not every submodule and "
        "license is up to date."
        if current == FAILURE
        else "GitHub had no macOS runner for the Housekeeping workflow for two days. Nothing failed, but "
        "submodules and licenses are not updated."
    )
    body = "\n".join([reason, "", *(f"- {line}" for line in lines), "", "The next successful run closes this issue."])
    gh("issue", "create", "--title", ISSUE_TITLE, "--body", body)


def main() -> int:
    if sys.argv[1:] == ["due"]:
        print(f"due={'true' if is_due() else 'false'}")
    elif sys.argv[1:] == ["report"]:
        report()
    else:
        print(__doc__, file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
