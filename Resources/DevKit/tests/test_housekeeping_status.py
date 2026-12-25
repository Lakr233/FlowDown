#!/usr/bin/env python3
"""Regression tests for housekeeping_status.py, with a stubbed gh.

Run with: python3 -m unittest discover -s Resources/DevKit/tests
"""

import json
import os
import sys
import unittest
from unittest import mock

SCRIPTS_DIR = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "scripts"))
sys.path.insert(0, SCRIPTS_DIR)

import housekeeping_status  # noqa: E402

TITLE = housekeeping_status.ISSUE_TITLE
HELD_BACK_TITLE = housekeeping_status.HELD_BACK_TITLE
HELD_BACK = "- **Models** stays at `1111111`: the app does not build with `2222222`"

# The Housekeeping job as `gh run view --json jobs` lists it.
JOBS = {
    "success": {"conclusion": "success", "steps": [{"name": "Checkout", "conclusion": "success"}]},
    "failure": {"conclusion": "failure", "steps": [{"name": "Scan Licenses", "conclusion": "failure"}]},
    "no runner": {"conclusion": "cancelled", "steps": []},
    "stopped": {"conclusion": "cancelled", "steps": [{"name": "Checkout", "conclusion": "cancelled"}]},
    "skipped": {"conclusion": "skipped", "steps": []},
}


class HousekeepingStatusTests(unittest.TestCase):
    def run_status(self, function, runs, issues=(), event="schedule", held_back="", pulls=()):
        """Runs `function` in the newest of `runs` (newest first); returns its result and what it wrote.

        An issue is its number and title, then its text and state if they matter; an open pull request from the
        workflow's branch is whether it comes from a fork.
        """
        written = []

        def gh(*arguments):
            if arguments[:2] == ("run", "list"):
                return json.dumps([{"databaseId": len(runs) - index} for index in range(len(runs))])
            if arguments[:2] == ("run", "view"):
                kind = runs[len(runs) - int(arguments[2])]
                jobs = [{"name": "Check Slot", "conclusion": "success", "steps": [{}]}, {"name": "Housekeeping", **JOBS[kind]}]
                return json.dumps({"url": f"https://run/{arguments[2]}", "createdAt": "2026-12-24T02:17:00Z", "jobs": jobs})
            if arguments[:2] == ("issue", "list"):
                return json.dumps([
                    {"number": number, "title": title, "body": (rest or [""])[0], "state": (rest[1:] or ["OPEN"])[0], "author": {"is_bot": True}}
                    for number, title, *rest in issues
                ])
            if arguments[:4] == ("pr", "list", "--head", "housekeeping/updates"):
                return json.dumps([{"isCrossRepository": fork} for fork in pulls])
            written.append(arguments)
            return ""

        environment = {
            "GITHUB_REF_NAME": "main", "GITHUB_RUN_ID": str(len(runs)), "GITHUB_EVENT_NAME": event, "HELD_BACK": held_back,
        }
        with mock.patch.object(housekeeping_status, "gh", gh), mock.patch.dict(os.environ, environment), mock.patch("builtins.print"):
            return function(), written

    def report(self, runs, issues=(), held_back=""):
        return self.run_status(housekeeping_status.report, runs, issues, held_back=held_back)[1]

    def is_due(self, earlier, event="schedule", pulls=()):
        return self.run_status(housekeeping_status.is_due, ["skipped", *earlier], event=event, pulls=pulls)[0]

    def test_second_failure_in_a_row_opens_one_issue(self):
        self.assertEqual(self.report(["failure", "success"]), [])
        written = self.report(["failure", "skipped", "no runner", "failure", "success"])
        self.assertEqual([arguments[:4] for arguments in written], [("issue", "create", "--title", TITLE)])
        self.assertIn("https://run/5 (Scan Licenses)", written[0][-1])
        self.assertIn("https://run/2 (Scan Licenses)", written[0][-1])

    def test_open_issue_gets_a_comment_and_no_second_issue(self):
        written = self.report(["failure", "failure", "failure"], issues=[(7, "Something else"), (9, TITLE)])
        self.assertEqual([arguments[:3] for arguments in written], [("issue", "comment", "9")])

    def test_success_closes_the_open_issue(self):
        self.assertEqual(self.report(["success", "failure"], issues=[(7, "Something else")]), [])
        written = self.report(["success", "failure", "failure"], issues=[(9, TITLE)])
        self.assertEqual([arguments[:3] for arguments in written], [("issue", "close", "9")])

    def test_held_back_submodule_opens_one_issue_without_comments(self):
        written = self.report(["success"], held_back=HELD_BACK + "\n")
        self.assertEqual([arguments[:4] for arguments in written], [("issue", "create", "--title", HELD_BACK_TITLE)])
        body = written[0][-1]
        self.assertIn(HELD_BACK, body)

        # The next day nothing changed; the day after that upstream has a newer commit that does not build either.
        issue = (9, HELD_BACK_TITLE, body)
        self.assertEqual(self.report(["success", "success"], issues=[issue], held_back=HELD_BACK), [])
        written = self.report(["success", "success"], issues=[issue], held_back=HELD_BACK.replace("2222222", "3333333"))
        self.assertEqual([arguments[:3] for arguments in written], [("issue", "edit", "9")])
        self.assertIn("3333333", written[0][-1])

    def test_held_back_issue_closes_when_the_submodule_moves(self):
        issues = [(9, HELD_BACK_TITLE, HELD_BACK), (8, TITLE, "", "CLOSED")]
        written = self.report(["success", "success"], issues=issues)
        self.assertEqual([arguments[:3] for arguments in written], [("issue", "close", "9")])
        # A run that failed or had no runner says nothing about it.
        self.assertEqual(self.report(["failure", "success"], issues=issues), [])
        self.assertEqual(self.report(["no runner", "success"], issues=issues), [])

    def test_held_back_issue_closed_by_a_person_stays_closed(self):
        issues = [(9, HELD_BACK_TITLE, HELD_BACK, "CLOSED")]
        self.assertEqual(self.report(["success"], issues=issues, held_back=HELD_BACK.replace("2222222", "3333333")), [])
        # It moved and is held back again, at another commit.
        written = self.report(["success"], issues=issues, held_back=HELD_BACK.replace("1111111", "2222222"))
        self.assertEqual([arguments[:2] for arguments in written], [("issue", "create")])

    def test_held_back_submodule_does_not_hide_that_failures_ended(self):
        written = self.report(["success", "failure"], issues=[(8, TITLE)], held_back=HELD_BACK)
        self.assertEqual([arguments[:2] for arguments in written], [("issue", "close"), ("issue", "create")])

    def test_missing_runner_is_no_failure(self):
        self.assertEqual(self.report(["no runner", "failure", "success"]), [])
        self.assertEqual(self.report(["no runner"] * 5 + ["success"]), [])
        self.assertEqual(self.report(["no runner"] * 7, issues=[(9, TITLE)]), [])
        written = self.report(["no runner"] * 6 + ["success"])
        self.assertEqual([arguments[:2] for arguments in written], [("issue", "create")])
        self.assertIn("Nothing failed", written[0][-1])

    def test_run_stopped_by_hand_is_not_reported(self):
        self.assertEqual(self.report(["stopped", "failure", "failure"]), [])

    def test_slot_is_due_until_a_runner_took_the_day(self):
        self.assertTrue(self.is_due([]))
        self.assertTrue(self.is_due(["no runner", "skipped", "stopped"]))
        self.assertFalse(self.is_due(["no runner", "success"]))
        self.assertFalse(self.is_due(["skipped", "failure"]))
        self.assertTrue(self.is_due(["success"], event="workflow_dispatch"))

    def test_slot_is_due_while_a_pull_request_waits(self):
        self.assertTrue(self.is_due(["success"], pulls=[False]))
        self.assertTrue(self.is_due(["no runner", "success"], pulls=[False]))
        # Somebody else's branch of the same name is not the workflow's.
        self.assertFalse(self.is_due(["success"], pulls=[True]))
        # A failure is tried again the next day, so it is reported once a day.
        self.assertFalse(self.is_due(["failure"], pulls=[False]))
        self.assertFalse(self.is_due(["failure", "success"], pulls=[False]))


if __name__ == "__main__":
    unittest.main()
