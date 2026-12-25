#!/usr/bin/env python3
"""Regression tests for build_submodule_updates.py, run against a throwaway repository with two submodules.

Run with: python3 -m unittest discover -s Resources/DevKit/tests
"""

import os
import subprocess
import sys
import tempfile
import unittest

SCRIPT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "scripts", "build_submodule_updates.py"))

# Stands in for the app: builds unless one of its sources says "broken".
BUILD = ["sh", "-c", "echo build >> ../builds; ! grep -rq broken App Frameworks/*/source"]


class BuildSubmoduleUpdatesTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = os.path.realpath(directory.name)
        self.app = os.path.join(self.root, "app")
        self.output = os.path.join(self.root, "output")
        self.environment = {
            **os.environ, "GITHUB_OUTPUT": self.output,
            "GIT_CONFIG_COUNT": "3",
            "GIT_CONFIG_KEY_0": "protocol.file.allow", "GIT_CONFIG_VALUE_0": "always",
            "GIT_CONFIG_KEY_1": "user.name", "GIT_CONFIG_VALUE_1": "Test",
            "GIT_CONFIG_KEY_2": "user.email", "GIT_CONFIG_VALUE_2": "test@example.com",
        }
        os.mkdir(self.app)
        self.git(self.app, "init", "--quiet")
        self.commit(self.app, "App", "app")
        for name in ("Kit", "Models"):
            upstream = os.path.join(self.root, name)
            os.mkdir(upstream)
            self.git(upstream, "init", "--quiet")
            self.commit(upstream, "source", "first")
            self.git(self.app, "submodule", "--quiet", "add", upstream, f"Frameworks/{name}")
        self.git(self.app, "commit", "--quiet", "--message", "submodules")

    def git(self, directory, *arguments):
        return subprocess.run(
            ["git", *arguments], cwd=directory, env=self.environment, check=True, stdout=subprocess.PIPE, text=True,
        ).stdout.strip()

    def commit(self, directory, file, text):
        with open(os.path.join(directory, file), "w", encoding="utf-8") as handle:
            handle.write(text)
        self.git(directory, "add", file)
        self.git(directory, "commit", "--quiet", "--message", text)

    def update(self, name, text):
        """A new upstream commit, checked out and staged as the workflow does."""
        self.commit(os.path.join(self.root, name), "source", text)
        submodule = os.path.join(self.app, "Frameworks", name)
        self.git(submodule, "pull", "--quiet")
        self.git(self.app, "add", f"Frameworks/{name}")

    def run_script(self):
        return subprocess.run(
            [sys.executable, SCRIPT, *BUILD], cwd=self.app, env=self.environment, capture_output=True, text=True,
        ).returncode

    def assert_state(self, sources, staged, builds):
        for name, text in sources.items():
            with open(os.path.join(self.app, "Frameworks", name, "source"), encoding="utf-8") as handle:
                self.assertEqual(handle.read(), text, name)
        # The index and the folders agree, and only these submodules differ from HEAD.
        self.assertEqual(self.git(self.app, "diff", "--name-only"), "")
        self.assertEqual(self.git(self.app, "diff", "--cached", "--name-only").split(), staged)
        with open(os.path.join(self.root, "builds"), encoding="utf-8") as handle:
            self.assertEqual(len(handle.readlines()), builds)

    def outputs(self):
        with open(self.output, encoding="utf-8") as handle:
            updated, held_back = handle.read().split("held_back<<EOF")
        return updated, held_back

    def test_updates_that_build_are_kept(self):
        self.update("Kit", "second")
        self.update("Models", "second")
        self.assertEqual(self.run_script(), 0)
        self.assert_state({"Kit": "second", "Models": "second"}, ["Frameworks/Kit", "Frameworks/Models"], builds=1)
        updated, held_back = self.outputs()
        self.assertIn("**Kit**", updated)
        self.assertIn("**Models**", updated)
        self.assertNotIn("**", held_back)

    def test_only_the_update_that_does_not_build_is_taken_back(self):
        self.update("Kit", "second")
        self.update("Models", "broken")
        self.assertEqual(self.run_script(), 0)
        self.assert_state({"Kit": "second", "Models": "first"}, ["Frameworks/Kit"], builds=3)
        updated, held_back = self.outputs()
        self.assertIn("**Kit**", updated)
        self.assertNotIn("**Models**", updated)
        self.assertIn("**Models** stays at", held_back)

    def test_a_single_update_that_does_not_build_is_taken_back(self):
        self.update("Models", "broken")
        self.assertEqual(self.run_script(), 0)
        self.assert_state({"Models": "first"}, [], builds=2)
        self.assertIn("**Models** stays at", self.outputs()[1])

    def test_an_app_that_does_not_build_without_the_updates_fails(self):
        self.commit(self.app, "App", "broken")
        self.update("Kit", "second")
        self.update("Models", "second")
        self.assertEqual(self.run_script(), 1)
        self.assertFalse(os.path.exists(self.output))

    def test_a_failed_build_without_updates_fails(self):
        self.commit(self.app, "App", "broken")
        self.assertEqual(self.run_script(), 1)


if __name__ == "__main__":
    unittest.main()
