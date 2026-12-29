import Combine
@testable import FlowDown
import Foundation
import MarkdownView
import Storage
import Testing
import UIKit

@Suite(.serialized, .globalAppState)
@MainActor
struct FlowDownURLRoutingTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    // MARK: - Route Parsing & Security Boundary

    @Test(arguments: [
        ("flowdown://settings", FlowDownURLAction.SettingsRoute.root),
        ("flowdown://settings/", .root),
        ("FLOWDOWN://SETTINGS", .root),
        ("FlowDown://Settings/", .root),
        ("flowdown://settings/general", .general),
        ("flowdown://SETTINGS/GENERAL/", .general),
        ("flowdown://settings/keyboard", .keyboard),
        ("flowdown://SETTINGS/KEYBOARD/", .keyboard),
        ("flowdown://settings/general/keyboard", .keyboard),
        ("flowdown://SETTINGS/GENERAL/KEYBOARD/", .keyboard),
        ("flowdown://settings/extensions/keyboard", .keyboard),
        ("flowdown://settings/extensions", .extensions),
        ("flowdown://SETTINGS/EXTENSIONS/", .extensions),
        ("flowdown://settings/inference", .inference),
        ("flowdown://settings/Inference/", .inference),
        ("flowdown://settings/models", .models),
        ("flowdown://settings/model", .models),
        ("flowdown://settings/MODELS/", .models),
        ("flowdown://settings/models/cloud", .addCloudModel),
        ("flowdown://settings/model/cloud", .addCloudModel),
        ("flowdown://settings/models/add-cloud", .addCloudModel),
        ("flowdown://settings/model/add-cloud", .addCloudModel),
        ("FLOWDOWN://Settings/Models/ADD-CLOUD/", .addCloudModel),
        ("flowdown://settings/models/local", .downloadLocalModel),
        ("flowdown://settings/model/local", .downloadLocalModel),
        ("flowdown://settings/models/download-local", .downloadLocalModel),
        ("flowdown://settings/model/download-local", .downloadLocalModel),
        ("FlowDown://settings/Model/Local/", .downloadLocalModel),
        ("flowdown://settings/tools", .tools),
        ("flowdown://settings/data", .dataControl),
        ("flowdown://settings/data-control", .dataControl),
        ("flowdown://settings/DATA-CONTROL/", .dataControl),
        ("flowdown://settings/permission", .permission),
        ("flowdown://settings/permissions", .permission),
        ("flowdown://settings/PERMISSIONS/", .permission),
        ("flowdown://settings/support", .support),
        ("flowdown://settings/unknown", .root),
        ("flowdown://settings/unknown/nested/path", .root),
        ("flowdown://settings/models/unknown", .root),
        ("flowdown://settings/models?tab=cloud#top", .models),
    ] as [(String, FlowDownURLAction.SettingsRoute)])
    func `settings routes parse aliases case-insensitively and allow both in-app and external sources`(
        row: (raw: String, expected: FlowDownURLAction.SettingsRoute),
    ) throws {
        let url = try #require(URL(string: row.raw))
        #expect(FlowDownURLRouting.settingsRoute(from: url) == row.expected, "\(row.raw)")
        #expect(FlowDownURLRouting.action(for: url, source: .inApp) == .openSettings(row.expected), "inApp: \(row.raw)")
        #expect(FlowDownURLRouting.action(for: url, source: .external) == .openSettings(row.expected), "external: \(row.raw)")
    }

    @Test
    func `in-app security boundary still refuses flowdown new and unknown flowdown links`() throws {
        let newWithMessage = try #require(URL(string: "flowdown://new/Hello%20world"))
        #expect(FlowDownURLRouting.action(for: newWithMessage, source: .external) == .newConversation(text: "Hello world", sendsImmediately: true))
        #expect(FlowDownURLRouting.action(for: newWithMessage, source: .inApp) == .refused)

        let newEmpty = try #require(URL(string: "flowdown://new/%20"))
        #expect(FlowDownURLRouting.action(for: newEmpty, source: .external) == .newConversation(text: "", sendsImmediately: false))
        #expect(FlowDownURLRouting.action(for: newEmpty, source: .inApp) == .refused)

        let keyboardFallback = try #require(URL(string: "flowdown://keyboard/record"))
        #expect(FlowDownURLRouting.action(for: keyboardFallback, source: .external) == .keyboardRecord)
        #expect(FlowDownURLRouting.action(for: keyboardFallback, source: .inApp) == .refused)

        for raw in [
            "flowdown://new",
            "flowdown://unknown",
            "flowdown://open/C1",
            "flowdown://conversation/",
            "flowdown://models/exchange?stage=handshake",
        ] {
            let url = try #require(URL(string: raw))
            #expect(FlowDownURLRouting.action(for: url, source: .inApp) == .refused, "inApp should refuse \(raw)")
            #expect(FlowDownURLRouting.action(for: url, source: .external) == nil, "external should return nil for \(raw)")
        }

        let web = try #require(URL(string: "https://flowdown.ai/docs/"))
        #expect(FlowDownURLRouting.action(for: web, source: .inApp) == nil)
        #expect(FlowDownURLRouting.action(for: web, source: .external) == nil)
    }

    @Test
    func `markdown link resolver preserves settings subpaths cleanly`() throws {
        for raw in [
            "flowdown://settings",
            "flowdown://settings/models",
            "flowdown://settings/models/cloud",
            "flowdown://settings/models/local",
            " \u{201C}flowdown://settings/data-control\u{201D} ",
        ] {
            let resolved = MarkdownLinkTapHandler.resolve(.string(raw))
            let url = try #require(resolved.url)
            #expect(FlowDownURLRouting.settingsRoute(from: url) != nil, "\(raw)")
        }
    }

    @Test
    func `markdown link resolver encodes only what a link needs encoded`() {
        for (raw, expected) in [
            ("mailto:flowdownapp@qaq.wiki", "mailto:flowdownapp@qaq.wiki"),
            ("https://example.com/a%20b/c?d=e#f", "https://example.com/a%20b/c?d=e#f"),
            ("https://example.com/文 档", "https://example.com/%E6%96%87%20%E6%A1%A3"),
        ] {
            #expect(MarkdownLinkTapHandler.resolve(.string(raw)).url?.absoluteString == expected)
        }
    }

    // MARK: - Presentation, Stack Ordering & Reuse

    @Test
    func `opening settings routes builds clean back-navigation stacks and reuses presented SettingController`() async throws {
        WelcomeExperience.discardBlankPendingCloudModel()
        let beforeCloudIDs = Set(ModelManager.shared.cloudModels.value.map(\.id))
        defer {
            WelcomeExperience.discardBlankPendingCloudModel()
            for model in ModelManager.shared.cloudModels.value where !beforeCloudIDs.contains(model.id) {
                ModelManager.shared.removeCloudModel(identifier: model.id)
            }
        }

        try await withAsyncWindow(size: CGSize(width: 430, height: 932), makeKey: true) { _, presenter in
            // 1. Open Models directly.
            FlowDownLinkRouter.openSettings(.models, from: presenter, animated: false)
            let settings = try #require(presenter.presentedViewController as? SettingController)
            let nav = settings.settingsNavigationController
            #expect(nav.viewControllers.count == 2)
            #expect(nav.viewControllers[0] is SettingController.SettingContent)
            #expect(nav.viewControllers[1] is SettingController.SettingContent.ModelController)
            let originalModelController = try #require(nav.viewControllers[1] as? SettingController.SettingContent.ModelController)

            // 2. Navigate to Add Cloud Model while Settings is already presented: reuses SettingController & ModelController underneath.
            FlowDownLinkRouter.openSettings(.addCloudModel, from: presenter, animated: false)
            #expect(presenter.presentedViewController === settings)
            #expect(nav.viewControllers.count == 3)
            #expect(nav.viewControllers[0] is SettingController.SettingContent)
            #expect(nav.viewControllers[1] === originalModelController)
            let editor = try #require(nav.viewControllers[2] as? CloudModelEditorController)
            let pendingID = editor.identifier
            #expect(ModelManager.shared.cloudModel(identifier: pendingID) != nil)

            // 3. Re-invoking Add Cloud Model while still on the untouched blank editor does not create a duplicate blank model.
            FlowDownLinkRouter.openSettings(.addCloudModel, from: presenter, animated: false)
            #expect(presenter.presentedViewController === settings)
            #expect((nav.topViewController as? CloudModelEditorController)?.identifier == pendingID)

            // 4. Navigate to Download Local Model: discards untouched blank cloud model and lands on HubModelDownloadController over ModelController.
            FlowDownLinkRouter.openSettings(.downloadLocalModel, from: presenter, animated: false)
            #expect(presenter.presentedViewController === settings)
            #expect(ModelManager.shared.cloudModel(identifier: pendingID) == nil)
            #expect(nav.viewControllers.count == 3)
            #expect(nav.viewControllers[0] is SettingController.SettingContent)
            #expect(nav.viewControllers[1] === originalModelController)
            #expect(nav.viewControllers[2] is HubModelDownloadController)

            // 5. Navigate across all remaining single-page routes while reusing the exact same SettingController instance.
            var singlePageRoutes: [(FlowDownURLAction.SettingsRoute, AnyClass)] = [
                (.general, SettingController.SettingContent.GeneralController.self),
                (.inference, SettingController.SettingContent.InferenceController.self),
                (.tools, SettingController.SettingContent.ToolsController.self),
                (.dataControl, SettingController.SettingContent.DataControlController.self),
                (.permission, SettingController.SettingContent.PermissionController.self),
                (.support, SettingController.SettingContent.SupportController.self),
            ]
            #if !targetEnvironment(macCatalyst)
                singlePageRoutes.append((.extensions, SettingController.SettingContent.ExtensionsController.self))
            #endif
            for (route, expectedType) in singlePageRoutes {
                FlowDownLinkRouter.openSettings(route, from: presenter, animated: false)
                #expect(presenter.presentedViewController === settings)
                #expect(nav.viewControllers.count == 2)
                #expect(nav.viewControllers[0] is SettingController.SettingContent)
                #expect(type(of: nav.viewControllers[1]) == expectedType)
            }

            // 6. Navigate to Extensions > Keyboard. Mac Catalyst has neither page and lands on Settings root.
            #if targetEnvironment(macCatalyst)
                for route in [FlowDownURLAction.SettingsRoute.extensions, .keyboard] {
                    FlowDownLinkRouter.openSettings(.general, from: presenter, animated: false)
                    FlowDownLinkRouter.openSettings(route, from: presenter, animated: false)
                    #expect(presenter.presentedViewController === settings)
                    #expect(nav.viewControllers.count == 1)
                    #expect(nav.viewControllers[0] is SettingController.SettingContent)
                }
            #else
                FlowDownLinkRouter.openSettings(.keyboard, from: presenter, animated: false)
                #expect(presenter.presentedViewController === settings)
                #expect(nav.viewControllers.count == 3)
                #expect(nav.viewControllers[0] is SettingController.SettingContent)
                #expect(nav.viewControllers[1] is SettingController.SettingContent.ExtensionsController)
                #expect(nav.viewControllers[2] is SettingController.SettingContent.KeyboardSettingsController)
                nav.popViewController(animated: false)
                #expect(nav.topViewController is SettingController.SettingContent.ExtensionsController)
                nav.popViewController(animated: false)
                #expect(nav.topViewController is SettingController.SettingContent)
            #endif

            // 7. Navigate back to Settings root via in-app URL router (as tapped in Markdown).
            FlowDownLinkRouter.openSettings(.general, from: presenter, animated: false)
            let rootURL = try #require(URL(string: "flowdown://settings"))
            #expect(FlowDownLinkRouter.openInApp(rootURL, referencingView: presenter.view))
            try await ConvTest.waitUntil { nav.viewControllers.count == 1 }
            #expect(presenter.presentedViewController === settings)
            #expect(nav.viewControllers[0] is SettingController.SettingContent)

            settings.dismiss(animated: false)
        }
    }

    #if !targetEnvironment(macCatalyst)
        @Test
        func `Manage Existing Subscriptions goes back to Keyboard, then to Extensions`() async throws {
            typealias Page = SettingController.SettingContent
            try await withAsyncWindow(size: CGSize(width: 430, height: 932), makeKey: true) { _, presenter in
                FlowDownLinkRouter.openSettings(.keyboard, from: presenter, animated: false)
                let settings = try #require(presenter.presentedViewController as? SettingController)
                let nav = settings.settingsNavigationController
                let keyboard = try #require(nav.topViewController as? Page.KeyboardSettingsController)
                let manage = try #require((keyboard.textActionMenu().last as? UIMenu)?.children.last as? UIAction)
                #expect(manage.title == String(localized: "Manage Existing Subscriptions"))
                manage.performWithSender(nil, target: nil)
                try await ConvTest.waitUntil { nav.topViewController is Page.ModelController }
                nav.popViewController(animated: false)
                #expect(nav.topViewController === keyboard)
                nav.popViewController(animated: false)
                #expect(nav.topViewController is Page.ExtensionsController)
                settings.dismiss(animated: false)
            }
        }
    #endif

    @Test
    func `opening settings dismisses a presented non-settings modal first`() async throws {
        try await withAsyncWindow(size: CGSize(width: 430, height: 932), makeKey: true) { _, presenter in
            let otherModal = UIViewController()
            await withCheckedContinuation { continuation in
                presenter.present(otherModal, animated: false) { continuation.resume() }
            }
            #expect(presenter.presentedViewController === otherModal)

            FlowDownLinkRouter.openSettings(.general, from: presenter, animated: false)
            try await ConvTest.waitUntil { presenter.presentedViewController is SettingController }

            let settings = try #require(presenter.presentedViewController as? SettingController)
            let nav = settings.settingsNavigationController
            #expect(nav.viewControllers.count == 2)
            #expect(nav.viewControllers[0] is SettingController.SettingContent)
            #expect(nav.viewControllers[1] is SettingController.SettingContent.GeneralController)

            settings.dismiss(animated: false)
        }
    }

    @Test
    func `reusing presented SettingController dismisses an alert presented over it before navigating`() async throws {
        try await withAsyncWindow(size: CGSize(width: 430, height: 932), makeKey: true) { _, presenter in
            FlowDownLinkRouter.openSettings(.models, from: presenter, animated: false)
            let settings = try #require(presenter.presentedViewController as? SettingController)

            let childModal = UIViewController()
            await withCheckedContinuation { continuation in
                settings.present(childModal, animated: false) { continuation.resume() }
            }
            #expect(settings.presentedViewController === childModal)

            FlowDownLinkRouter.openSettings(.support, from: presenter, animated: false)
            try await ConvTest.waitUntil {
                settings.presentedViewController == nil
                    && settings.settingsNavigationController.topViewController is SettingController.SettingContent.SupportController
            }
            #expect(presenter.presentedViewController === settings)
            #expect(settings.settingsNavigationController.viewControllers.count == 2)

            settings.dismiss(animated: false)
        }
    }

    // MARK: - Welcome Guide Message Localization

    @Test(arguments: ["de", "en", "es", "fr", "ja", "ko", "zh-Hans", "zh-Hant"])
    func `welcome guide message contains all four clickable settings links in every locale`(language: String) throws {
        let path = try #require(Bundle.main.path(forResource: language, ofType: "lproj"))
        let bundle = try #require(Bundle(path: path))
        let stringsPath = try #require(bundle.path(forResource: "Localizable", ofType: "strings"))
        let table = try #require(NSDictionary(contentsOfFile: stringsPath) as? [String: String])
        let key =
            """
            **Welcome to FlowDown🐦**, a blazing fast and smooth client app for LLMs with respect of your privacy.

            Use Apple Intelligence or [run local models](flowdown://settings/models/local) on supported devices. You can also [configure cloud models](flowdown://settings/models/cloud) with your own provider.

            💡 For more information, check out [our wiki](https://flowdown.ai/docs/).

            ---
            **What to do next?**

            1. Select or [add a new model](flowdown://settings/models), and **create a new conversation**.
            2. Later, you can go to [Settings](flowdown://settings) to customize your experience.
            3. For any issues, feel free to [contact us](https://discord.gg/UHKMRyJcgc).

            ✨ **Enjoy your FlowDown experience!**
            """
        let localized = try #require(table[key] ?? (language == "en" ? key : nil), "missing welcome guide key for \(language)")

        for expectedLink in [
            "(flowdown://settings/models/local)",
            "(flowdown://settings/models/cloud)",
            "(flowdown://settings/models)",
            "(flowdown://settings)",
            "(https://flowdown.ai/docs/)",
            "(https://discord.gg/UHKMRyJcgc)",
        ] {
            #expect(localized.contains(expectedLink), "\(language) missing \(expectedLink)")
            #expect(ConversationManager.welcomeGuideMessage.contains(expectedLink), "runtime guide missing \(expectedLink)")
        }
        #expect(!localized.contains("\u{00B7}") && !localized.contains("\u{2022}"), "\(language) must not contain middle dots")
        if language == "zh-Hans" || language == "zh-Hant" {
            #expect(localized.contains("\u{6D6E}\u{671B}"), "\(language) must use Chinese brand name")
        }
    }
}
