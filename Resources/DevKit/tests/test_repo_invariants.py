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

    def test_no_api_key_text_in_any_language_key_or_interface_code(self) -> None:
        def unit(value: str) -> dict:
            return {"stringUnit": {"state": "translated", "value": value}}

        flagged = {
            "en": "Paste your API Key.",
            "de": "Der API-Schlüssel fehlt.",
            "es": "Tu clave API y la clave de la API.",
            "fr": "La clé d’API est absente.",
            "ja": "APIキーを入力してください。",
            "ko": "API 키를 입력해 주세요.",
            "zh-Hans": "需要重新填 api密钥",
            "zh-Hant": "還沒有 API 金鑰",
        }
        plural = {
            "variations": {"plural": {"one": unit("%lld key"), "other": unit("%lld API keys")}}
        }
        catalog = {
            "sourceLanguage": "en",
            "strings": {
                "Missing": {"localizations": {lang: unit(text) for lang, text in flagged.items()}},
                "%lld keys": {"localizations": {"en": plural}},
                "Your API key is sent there.": {},
                "Token": {
                    "localizations": {
                        "en": unit("Enter the authorization token. The capital key opens the API."),
                        "zh-Hans": unit("此模型文件包含密钥。API 端点"),
                    }
                },
            },
        }
        for rel in ("FlowDown/Resources/Localizable.xcstrings", "FlowDownWidgets/InfoPlist.xcstrings"):
            write_file(self.root, rel, json.dumps(catalog, ensure_ascii=False, indent=2))
            violations = cri.check_no_api_key_text(self.root, [rel])
            self.assertEqual(len(violations), len(flagged) + 2, violations)
            for lang in flagged:
                self.assertTrue(any(f"] {lang} says" in v for v in violations), (lang, violations))
            self.assertTrue(any("] key says" in v for v in violations), violations)

        code = """import Foundation
// An API key comment.
let title = String(localized: "Send API Key to the New Address?")
let header = ["x-api-key": apiKey, "api-key": apiKey]
view.show(message: "Before: \\(before)\\n\\nYour api key is sent there.")
"""
        write_file(self.root, "FlowDown/Interface/Page.swift", code)
        write_file(self.root, "FlowDownUnitTests/PageTests.swift", code)
        violations = cri.check_no_api_key_text(
            self.root, ["FlowDown/Interface/Page.swift", "FlowDownUnitTests/PageTests.swift"]
        )
        self.assertEqual(len(violations), 2, violations)
        self.assertTrue(any("Page.swift:3:" in v for v in violations), violations)
        self.assertTrue(any("Page.swift:5:" in v for v in violations), violations)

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

    def test_ui_glass_and_header_chrome(self) -> None:
        good = "FlowDown/Interface/ChatView/GoodGlass.swift"
        write_file(
            self.root,
            good,
            """
            #if !targetEnvironment(macCatalyst)
            func makeGlass() -> UIView {
                if #available(iOS 26.0, *) {
                    return UIVisualEffectView(effect: UIGlassContainerEffect())
                }
                return UIVisualEffectView(effect: UIBlurEffect(style: .regular))
            }
            func makeGuardedGlass() -> UIView {
                guard #available(iOS 26, *) else { return UIView() }
                return UIVisualEffectView(effect: UIGlassEffect())
            }
            @available(iOS 26, *)
            final class GlassHolder {
                let effect = UIGlassEffect()
            }
            #endif
            """,
        )
        bad_glass = "FlowDown/Interface/ChatView/BadGlass.swift"
        write_file(
            self.root,
            bad_glass,
            """
            func leaked() {
                if #available(iOS 26, *) {
                    _ = UIGlassEffect()
                }
                #if !targetEnvironment(macCatalyst)
                _ = UIGlassContainerEffect()
                #endif
                _ = NSClassFromString("CAFilter")
                _ = NSClassFromString("CABackdropLayer")
            }
            """,
        )
        chat = "FlowDown/Interface/ChatView/ChatView.swift"
        write_file(
            self.root,
            chat,
            """
            #if !targetEnvironment(macCatalyst)
            final class ChatHeaderGlassBackgroundContainerView: UIView {
                override init(frame: CGRect) {
                    super.init(frame: frame)
                }
            }
            #endif
            """,
        )
        fc = "FlowDown/Interface/SupplementView/FloatingChrome.swift"
        write_file(self.root, fc, "enum FloatingChrome { static let usesSystemScrollEdge = false }\n")

        violations = cri.check_ui_glass_and_header_chrome(
            self.root, [good, bad_glass, chat, fc]
        )
        self.assertFalse(any(good in v for v in violations), violations)
        self.assertTrue(any("macCatalyst" in v and bad_glass in v for v in violations), violations)
        self.assertTrue(any("#available(iOS 26" in v and bad_glass in v for v in violations), violations)
        self.assertTrue(any('"CAFilter"' in v for v in violations), violations)
        self.assertTrue(any('"CABackdropLayer"' in v for v in violations), violations)
        self.assertTrue(any("UIGlassContainerEffect" in v and chat in v for v in violations), violations)
        self.assertTrue(any("pre-iOS 26 fallback" in v and chat in v for v in violations), violations)
        self.assertTrue(any("topEdgeEffect.isHidden = true" in v for v in violations), violations)
        self.assertTrue(any("bottomEdgeEffect.isHidden = true" in v for v in violations), violations)
        self.assertTrue(any("UIBlurEffect fallback" in v for v in violations), violations)

    def test_tiled_reply_rendering_and_coalescing(self) -> None:
        good = "FlowDown/Interface/MessageListView/GoodCapture.swift"
        write_file(
            self.root,
            good,
            """
            /// Render via layer.render(in:), NOT snapshotView(afterScreenUpdates:) or drawHierarchy(in:).
            func renderFullReplyImage(for view: UIView) -> UIImage {
                UIGraphicsImageRenderer(bounds: view.bounds).image { view.layer.render(in: $0.cgContext) }
            }
            func contextMenuPreview(_ view: UIView) -> UIView? {
                view.snapshotView(afterScreenUpdates: false)
            }
            """,
        )
        bad = "FlowDown/Interface/MessageListView/BadCapture.swift"
        write_file(
            self.root,
            bad,
            """
            func renderBadHierarchy(for view: UIView) -> UIImage {
                UIGraphicsImageRenderer(bounds: view.bounds).image { _ in
                    view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
                }
            }
            func renderBadSnapshot(for view: UIView) -> UIImage {
                _ = view.snapshotView(afterScreenUpdates: true)
                return UIImage()
            }
            """,
        )
        adapter = "FlowDown/Interface/MessageListView/MessageListView+Adapter.swift"
        write_file(self.root, adapter, "func image(ofRow rowView: UIView) -> UIImage { UIImage() }\n")
        capture = "FlowDown/Interface/ConversationCaptureView/ConversationCaptureView.swift"
        write_file(self.root, capture, "final class ConversationCaptureView { func go() { _ = snapshotView(afterScreenUpdates: false) } }\n")
        md = "FlowDown/Interface/MessageListView/Components/Support/ChatMarkdownView.swift"
        write_file(self.root, md, "final class ChatMarkdownView {}\n")
        ai = "FlowDown/Interface/MessageListView/Components/AiMessageView.swift"
        write_file(self.root, ai, "final class AiMessageView { func updateTilesAfterListLayout() {} }\n")
        retaining = "FlowDown/Interface/MessageListView/MessageListView+RetainingListView.swift"
        write_file(self.root, retaining, "class RetainingListView { override func layoutContent() { super.layoutContent() } }\n")
        main_ctrl = "FlowDown/Interface/MainController/MainController.swift"
        write_file(self.root, main_ctrl, "class MainController { func scheduleSidebarLayout() { updateViewConstraints() } }\n")

        violations = cri.check_tiled_reply_rendering_and_coalescing(
            self.root, [good, bad, adapter, capture, md, ai, retaining, main_ctrl]
        )
        self.assertFalse(any(good in v for v in violations), violations)
        self.assertTrue(any("drawHierarchy" in v and bad in v for v in violations), violations)
        self.assertTrue(any("renderBadSnapshot" in v and bad in v for v in violations), violations)
        self.assertTrue(any(adapter in v for v in violations), violations)
        self.assertTrue(any(capture in v and "layer.render" in v for v in violations), violations)
        self.assertTrue(any(capture in v and "snapshotView" in v for v in violations), violations)
        self.assertTrue(any(md in v for v in violations), violations)
        self.assertTrue(any(ai in v for v in violations), violations)
        self.assertTrue(any(retaining in v for v in violations), violations)
        self.assertTrue(any(main_ctrl in v for v in violations), violations)

    def test_model_tool_definitions_and_registration(self) -> None:
        mgr = "FlowDown/Backend/ModelTools/ModelToolsManager.swift"
        write_file(self.root, mgr, "final class ModelToolsManager { let tools = [MTGoodTool()] }\n")
        good = "FlowDown/Backend/ModelTools/CalendarTools/GoodTool.swift"
        write_file(
            self.root,
            good,
            """
            final class MTGoodTool: CalendarModelTool {
                var parameters: [ModelToolParameter] { [.int("days", "Days")] }
            }
            """,
        )
        bad = "FlowDown/Backend/ModelTools/CalendarTools/BadTool.swift"
        write_file(
            self.root,
            bad,
            """
            final class MTUnregisteredTool: CalendarModelTool {
                var parameters: [ModelToolParameter] { [.str("reason", "Why")] }
            }
            """,
        )
        violations = cri.check_model_tool_definitions_and_registration(
            self.root, [mgr, good, bad]
        )
        self.assertFalse(any(good in v for v in violations), violations)
        self.assertEqual(len(violations), 2, violations)
        self.assertTrue(any("MTUnregisteredTool" in v and "not registered" in v for v in violations))
        self.assertTrue(any('"reason"' in v and bad in v for v in violations))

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

    def test_menu_unification_guards_exact_allowlist_and_violations(self) -> None:
        legacy = "FlowDown/Interface/LegacyController.swift"
        migrated = "FlowDown/Interface/MigratedController.swift"
        bad_new = "FlowDown/Interface/NewDirectMenu.swift"
        menus_host = "FlowDown/Backend/Menus/MenuHost.swift"

        write_file(
            self.root,
            legacy,
            """
            let cfg = UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in nil }
            let bar = UIBarButtonItem(title: "More", image: nil, menu: UIMenu())
            """,
        )
        write_file(
            self.root,
            migrated,
            "let ok = true\n",
        )
        write_file(
            self.root,
            bad_new,
            """
            let swipe = UISwipeActionsConfiguration(actions: [])
            let action = UIContextualAction(style: .normal, title: "X") { _, _, done in done(true) }
            let drag = UIDragItem(itemProvider: NSItemProvider())
            let implicit = { () -> UIContextMenuConfiguration? in .init(identifier: nil, previewProvider: nil) { _ in nil } }
            button.menu = UIMenu()
            menu = UIMenu(children: [])
            let preview = UITargetedPreview(view: UIView())
            """,
        )
        write_file(
            self.root,
            menus_host,
            """
            let cfg = UIContextMenuConfiguration(identifier: "id" as NSString, previewProvider: nil) { _ in nil }
            let item = UIBarButtonItem(title: "More", image: nil, menu: UIMenu())
            """,
        )

        allowlists = {
            "menus_through_host": {
                legacy: (1, "exact match"),
                migrated: (1, "stale lower count"),
                "FlowDown/Interface/DeletedController.swift": (1, "stale missing file"),
            },
            "bar_menu_through_host": {
                legacy: (1, "exact match"),
            },
            "targeted_preview_in_helper": {},
            "no_deferred_menu_cached": {},
            "no_destructive_full_swipe": {},
            "no_network_in_menu_builder": {},
        }

        violations = cri.check_menu_unification_guards(
            self.root,
            [legacy, migrated, bad_new, menus_host],
            allowlists=allowlists,
        )
        # Exact matches on legacy and Menus/MenuHost.swift pass.
        self.assertFalse(any(v.startswith(f"{legacy}:") for v in violations), violations)
        self.assertFalse(any(v.startswith(f"{menus_host}:") for v in violations), violations)
        # Stale lower count and missing file fail.
        self.assertTrue(any(migrated in v and "stale allowlist count" in v for v in violations), violations)
        self.assertTrue(
            any("DeletedController.swift" in v and "file no longer exists" in v for v in violations),
            violations,
        )
        # New violations on menus_through_host, bar_menu_through_host, and targeted_preview_in_helper fail.
        self.assertTrue(any(bad_new in v and "menus_through_host" in v for v in violations), violations)
        self.assertTrue(any(bad_new in v and "bar_menu_through_host" in v for v in violations), violations)
        self.assertTrue(any(bad_new in v and "targeted_preview_in_helper" in v for v in violations), violations)

        # Increase over exact allowlist also fails.
        write_file(
            self.root,
            legacy,
            """
            let cfg1 = UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in nil }
            let cfg2 = UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in nil }
            let bar = UIBarButtonItem(title: "More", image: nil, menu: UIMenu())
            """,
        )
        over_violations = cri.check_menu_unification_guards(
            self.root,
            [legacy],
            allowlists={
                "menus_through_host": {legacy: (1, "exact match")},
                "bar_menu_through_host": {legacy: (1, "exact match")},
            },
        )
        self.assertEqual(len(over_violations), 1, over_violations)
        self.assertIn("found 2 match(es), exact allowlist expects 1", over_violations[0])

    def test_menu_unification_guards_deferred_swipe_and_network_rules(self) -> None:
        good_deferred = "FlowDown/Backend/Menus/GoodDeferred.swift"
        bad_deferred = "FlowDown/Interface/BadDeferred.swift"
        good_swipe = "FlowDown/Backend/Menus/GoodSwipe.swift"
        bad_swipe = "FlowDown/Interface/BadSwipe.swift"
        bad_net = "FlowDown/Backend/Menus/BadNetwork.swift"
        preview_helper = "FlowDown/Backend/Menus/MenuPreview.swift"

        write_file(
            self.root,
            good_deferred,
            """
            // URLSession and UIDeferredMenuElement( in comments or strings must not trigger.
            let note = "URLSession fetchModelList UIDeferredMenuElement("
            let elem = UIDeferredMenuElement.uncached { completion in completion([]) }
            """,
        )
        write_file(
            self.root,
            bad_deferred,
            """
            let a = UIDeferredMenuElement { completion in completion([]) }
            let b = UIDeferredMenuElement({ completion in completion([]) })
            """,
        )
        write_file(
            self.root,
            good_swipe,
            """
            let del = UIContextualAction(style: .destructive, title: "Delete") { _, _, done in done(true) }
            let cfg = UISwipeActionsConfiguration(actions: [del])
            cfg.performsFirstActionWithFullSwipe = false
            """,
        )
        write_file(
            self.root,
            bad_swipe,
            """
            let del = UIContextualAction(style: .destructive, title: "Delete") { _, _, done in done(true) }
            let cfg = UISwipeActionsConfiguration(actions: [del])
            cfg.performsFirstActionWithFullSwipe = true
            """,
        )
        write_file(
            self.root,
            bad_net,
            """
            let session = URLSession.shared
            let _ = fetchModelList()
            let _ = listModels()
            """,
        )
        write_file(
            self.root,
            preview_helper,
            """
            let preview = UITargetedPreview(view: UIView())
            """,
        )

        violations = cri.check_menu_unification_guards(
            self.root,
            [good_deferred, bad_deferred, good_swipe, bad_swipe, bad_net, preview_helper],
            allowlists={
                "menus_through_host": {bad_swipe: (2, "focus test on full swipe")},
                "bar_menu_through_host": {},
                "targeted_preview_in_helper": {},
                "no_deferred_menu_cached": {},
                "no_destructive_full_swipe": {},
                "no_network_in_menu_builder": {},
            },
        )
        self.assertFalse(any(v.startswith(f"{good_deferred}:") for v in violations), violations)
        self.assertFalse(any(v.startswith(f"{good_swipe}:") for v in violations), violations)
        self.assertFalse(any(v.startswith(f"{preview_helper}:") for v in violations), violations)
        self.assertTrue(
            any(bad_deferred in v and "no_deferred_menu_cached" in v and "found 2 match(es)" in v for v in violations),
            violations,
        )
        self.assertTrue(
            any(bad_swipe in v and "no_destructive_full_swipe" in v for v in violations),
            violations,
        )
        self.assertTrue(
            any(bad_net in v and "no_network_in_menu_builder" in v and "found 3 match(es)" in v for v in violations),
            violations,
        )

    def test_log_privacy(self) -> None:
        bad = "Frameworks/Storage/Sources/Storage/Sample.swift"
        write_file(
            self.root,
            bad,
            """
            Logger.app.errorFile("cannot read: \\(error)")
            Logger.app.errorFile(
                "cannot write \\(names.map { "\\($0)" }.joined(separator: ", ")): \\(error.localizedDescription)",
            )
            logger.error("failed: \\(String(describing: readError), privacy: .public)")
            SyncLog.error("cannot upload: \\(state.uploadError, privacy: .public)")
            Logger.app.infoFile("opened \\(package.lastPathComponent) from \\(relPath)")
            Logger.app.infoFile("using \\(main.packagePath)")
            log(.error, "folder keeps its name: \\(error)")
            """,
        )
        good = "FlowDown/Backend/Sample.swift"
        write_file(
            self.root,
            good,
            """
            func errorFile(_ message: String) {}
            // Logger.app.errorFile("cannot read: \\(error)")
            Logger.app.errorFile("cannot read \\(SyncLog.package(relPath)): \\(error.logCode)")
            logger.error("failed: \\(error.code) \\(error.domain, privacy: .public)")
            Logger.app.infoFile("moved \\(packages.count) of \\(SyncLog.package(package)), errors: \\(report.errors)")
            Logger.app.infoFile("not on disk")
            show("This file cannot be opened: \\(error.localizedDescription)")
            throw Failure.unreadable("\\(package.lastPathComponent): \\(error)")
            """,
        )
        test = "FlowDownUnitTests/SampleTests.swift"
        write_file(self.root, test, 'logger.error("\\(error)")\n')
        violations = cri.check_log_privacy(self.root, [bad, good, test])
        self.assertEqual([int(v.split(":")[1]) for v in violations], [2, 4, 6, 7, 8, 8, 9, 10], violations)

    def test_current_repository_passes_all_invariants(self) -> None:
        violations = cri.run_all_checks(cri.default_repo_root())
        self.assertEqual(violations, [])


if __name__ == "__main__":
    unittest.main()
