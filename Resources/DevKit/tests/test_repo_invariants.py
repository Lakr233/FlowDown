#!/usr/bin/env python3
"""Regression tests for check_repo_invariants.py.

Run with: python3 -m unittest discover -s Resources/DevKit/tests
"""

from __future__ import annotations

import json
import os
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPTS_DIR = Path(__file__).resolve().parent.parent / "scripts"
sys.path.insert(0, str(SCRIPTS_DIR))

import check_repo_invariants as cri  # noqa: E402


def write_file(root: Path, rel: str, content: str) -> Path:
    path = root / rel
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content, encoding="utf-8")
    return path


class RepoInvariantsTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def test_product_name_localization_catches_violations_and_allows_exemptions(self) -> None:
        catalog = {
            "sourceLanguage": "en",
            "strings": {
                "Welcome": {
                    "localizations": {
                        "zh-Hans": {
                            "stringUnit": {
                                "state": "translated",
                                "value": "欢迎使用 浮望",
                            }
                        }
                    }
                },
                "BadBrand": {
                    "localizations": {
                        "zh-Hans": {
                            "stringUnit": {
                                "state": "translated",
                                "value": "打开 FlowDown 对话",
                            }
                        }
                    }
                },
                "AllowedURLAndEmoji": {
                    "localizations": {
                        "zh-Hans": {
                            "stringUnit": {
                                "state": "translated",
                                "value": "**欢迎使用浮望 🐦** 回调 flowdown://callback",
                            }
                        }
                    }
                },
            },
        }
        rel = "FlowDown/Resources/Localizable.xcstrings"
        write_file(self.root, rel, json.dumps(catalog, ensure_ascii=False, indent=2))
        info = {
            "sourceLanguage": "en",
            "strings": {
                "NSHumanReadableCopyright": {
                    "localizations": {
                        "zh-Hans": {
                            "stringUnit": {
                                "state": "translated",
                                "value": "© 2025 浮望团队 版权所有",
                            }
                        }
                    }
                },
                "CFBundleName": {
                    "localizations": {
                        "zh-Hans": {
                            "stringUnit": {
                                "state": "translated",
                                "value": "FlowDownWidgetsExtension",
                            }
                        }
                    }
                },
            },
        }
        info_rel = "FlowDownWidgets/InfoPlist.xcstrings"
        write_file(self.root, info_rel, json.dumps(info, ensure_ascii=False, indent=2))

        violations = cri.check_product_name_localization(self.root, [rel, info_rel])
        self.assertEqual(len(violations), 2, violations)
        self.assertTrue(any("Welcome" in v for v in violations))
        self.assertTrue(any("BadBrand" in v for v in violations))

    def test_shell_script_hygiene_and_locations(self) -> None:
        bad_sh = "Resources/DevKit/scripts/bad.sh"
        write_file(
            self.root,
            bad_sh,
            "#!/bin/bash\necho '\\033[31mhi'\nif [ $? -ne 0 ]; then exit 1; fi\n",
        )
        stray = "tools/stray.py"
        write_file(self.root, stray, "print('hi')\n")

        violations = cri.check_shell_script_hygiene(self.root, [bad_sh, stray])
        self.assertTrue(any("script_locations" in v for v in violations))
        self.assertTrue(any("#!/bin/zsh" in v for v in violations))
        self.assertTrue(any("set -euo pipefail" in v for v in violations))
        self.assertTrue(any("ANSI color" in v for v in violations))
        self.assertTrue(any("redundant '$?'" in v for v in violations))

    def test_submodule_override(self) -> None:
        write_file(
            self.root,
            "Frameworks/ChatClientKit/Package.swift",
            '.package(url: "https://github.com/ml-explore/mlx-swift-lm/", from: "1.0.0")\n',
        )
        write_file(
            self.root,
            "FlowDown.xcworkspace/contents.xcworkspacedata",
            '<Workspace><FileRef location = "group:FlowDown.xcodeproj"></FileRef></Workspace>\n',
        )
        violations = cri.check_submodule_override(self.root, [])
        self.assertEqual(len(violations), 2, violations)

    def test_ui_edge_blur_scroll_edge(self) -> None:
        fc = "FlowDown/Interface/SupplementView/FloatingChrome.swift"
        pb = "FlowDown/Interface/SupplementView/ProgressiveBlur.swift"
        other = "FlowDown/Interface/ChatView/BadChrome.swift"
        write_file(self.root, fc, "enum FloatingChrome { static let usesSystemScrollEdge = true }\n")
        write_file(self.root, pb, "final class ProgressiveBlurView { let v = UIVisualEffectView() }\n")
        write_file(
            self.root,
            other,
            'let e = UIScrollEdgeEffect()\nlet f = "variableBlur"\n',
        )
        violations = cri.check_ui_edge_blur_scroll_edge(self.root, [fc, pb, other])
        self.assertEqual(len(violations), 5, violations)

    def test_model_tools_no_ui(self) -> None:
        ok = "FlowDown/Backend/ModelTools/Core/ModelTool.swift"
        bad = "FlowDown/Backend/ModelTools/WebTools/BadTool.swift"
        write_file(self.root, ok, "func f() -> UIView { Self.controlObject.createView() }\n")
        write_file(
            self.root,
            bad,
            "import SwiftUI\nfunc run(vc: UIViewController) { vc.present(UIAlertController(), animated: true) }\n",
        )
        violations = cri.check_model_tools_no_ui(self.root, [ok, bad])
        self.assertEqual(len(violations), 3, violations)

    def test_boot_sequence_and_hardening(self) -> None:
        write_file(self.root, "FlowDown/Application/AppEnvironment.swift", "enum AppEnvironment {}\n")
        write_file(
            self.root,
            "FlowDown/main.swift",
            """
            _ = ModelManager.shared
            AppEnvironment.bootstrap(try AppEnvironment.Container.live())
            ConfigurableKit.storage = UserDefaultKeyValueStorage(suite: .standard, prefix: "in-house.")
            _ = ModelToolsManager.shared
            _ = ConversationManager.shared
            _ = MCPService.shared
            _ = UpdateManager.shared
            _ = ChatSelection.shared
            """,
        )
        violations = cri.check_boot_sequence_and_hardening(self.root, [])
        self.assertTrue(any("Storage.db()" in v for v in violations))
        self.assertTrue(any("assertSandboxed" in v for v in violations))
        self.assertTrue(any("ModelManager.shared" in v for v in violations))
        self.assertTrue(any("in-house" in v for v in violations))

    def test_test_predicate_purity(self) -> None:
        rel = "FlowDownUnitTests/SampleTests.swift"
        write_file(
            self.root,
            rel,
            """
            struct SampleTests {
                static var badProbe: Bool {
                    Issue.record("nope")
                    return false
                }
                @Test(.enabled(if: { #expect(true); return true }()))
                func inlineBad() {}

                @Test(.enabled(if: badProbe))
                func helperBad() {}
            }
            """,
        )
        violations = cri.check_test_predicate_purity(self.root, [rel])
        self.assertEqual(len(violations), 2, violations)

    def test_ci_and_xcode_cloud(self) -> None:
        write_file(self.root, "ci_scripts/ci_post_clone.sh", "#!/bin/zsh\nset -euo pipefail\n")
        write_file(
            self.root,
            ".github/workflows/test.yml",
            """
name: Test
jobs:
  test:
    runs-on: macos-26
    steps:
      - name: Checkout
        uses: actions/checkout@v4
      - name: Run Unit Tests
        run: make test-unit
""",
        )
        violations = cri.check_ci_and_xcode_cloud(self.root, [])
        self.assertTrue(any("IDESkipPackagePluginFingerprintValidatation" in v for v in violations))
        self.assertTrue(any("MetalToolchain" in v for v in violations))
        self.assertTrue(any("select_newest_xcode.sh" in v for v in violations))

    def test_structural_hygiene(self) -> None:
        broken = self.root / "broken.link"
        os.symlink("does-not-exist", broken)

        pbx = """
/* Begin PBXFileSystemSynchronizedBuildFileExceptionSet section */
\t\t111111111111111111111111 /* Exceptions */ = {
\t\t\tisa = PBXFileSystemSynchronizedBuildFileExceptionSet;
\t\t\tmembershipExceptions = (
\t\t\t\tMissing.swift,
\t\t\t);
\t\t};
/* End PBXFileSystemSynchronizedBuildFileExceptionSet section */
/* Begin PBXFileSystemSynchronizedRootGroup section */
\t\t222222222222222222222222 /* FlowDown */ = {
\t\t\tisa = PBXFileSystemSynchronizedRootGroup;
\t\t\texceptions = (
\t\t\t\t111111111111111111111111 /* Exceptions */,
\t\t\t);
\t\t\tpath = FlowDown;
\t\t};
/* End PBXFileSystemSynchronizedRootGroup section */
"""
        write_file(self.root, "FlowDown.xcodeproj/project.pbxproj", pbx)
        write_file(
            self.root,
            "FlowDown/Bad.swift",
            'let ok = "a;b" // comment;here\nlet a = 1; let b = 2\n',
        )
        fake_secret = "sk-" + "A" * 24
        write_file(self.root, "FlowDown/Secret.plist", f"<string>{fake_secret}</string>\n")

        files = [
            "broken.link",
            "FlowDown.xcodeproj/project.pbxproj",
            "FlowDown/Bad.swift",
            "FlowDown/Secret.plist",
        ]
        violations = cri.check_structural_hygiene(self.root, files)
        self.assertEqual(len(violations), 4, violations)

    def test_english_code_text(self) -> None:
        bad = "FlowDown/Backend/ChineseComment.swift"
        allowed = "FlowDown/Application/RecoveryMode.swift"
        write_file(self.root, bad, "// 这是中文注释\nlet x = 1\n")
        write_file(self.root, allowed, 'let msg = "应用程序似乎出了问题"\n')
        violations = cri.check_english_code_text(self.root, [bad, allowed])
        self.assertEqual(len(violations), 1, violations)
        self.assertIn(bad, violations[0])

    def test_current_repository_passes_all_invariants(self) -> None:
        violations = cri.run_all_checks(cri.default_repo_root())
        self.assertEqual(violations, [])


if __name__ == "__main__":
    unittest.main()
