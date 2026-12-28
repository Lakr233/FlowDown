import CloudKit
@testable import FlowDown
import FlowDownModelExchange
import Foundation
import Storage
import Testing
import UIKit

@Suite(.serialized)
struct WelcomeExperienceTests {
    @Test
    func welcomePresentation_tracksSeenVersionAndExistingModels() throws {
        try withIsolatedDefaults("WelcomeExperienceTests") { defaults in
            #expect(WelcomeExperience.shouldPresentAtLaunch(defaults: defaults, hasExistingModel: { false }) && WelcomeExperience.shouldPresent(defaults: defaults))
            defaults.set("0", forKey: WelcomeExperience.seenVersionKey)
            #expect(!WelcomeExperience.shouldPresentAtLaunch(defaults: defaults, hasExistingModel: { false }))
        }
        try withIsolatedDefaults("WelcomeExperienceTests") { defaults in
            #expect(!WelcomeExperience.shouldPresentAtLaunch(defaults: defaults, hasExistingModel: { true }) && defaults.string(forKey: WelcomeExperience.seenVersionKey) == WelcomeExperience.currentVersion && !WelcomeExperience.shouldPresent(defaults: defaults))
        }
        try withIsolatedDefaults("WelcomeExperienceTests") { defaults in
            WelcomeExperience.markPresented(defaults: defaults)
            var checked = false
            let presented = WelcomeExperience.shouldPresentAtLaunch(defaults: defaults) {
                checked = true
                return false
            }
            #expect(!presented && !checked && !WelcomeExperience.shouldPresent(defaults: defaults) && !WelcomeExperience.shouldPresentAtLaunch(defaults: defaults, hasExistingModel: { false }))
        }
        withUserDefaultsKey("WelcomeExperience.lastSeenVersion") { defaults in
            defaults.removeObject(forKey: "WelcomeExperience.lastSeenVersion")
            #expect(WelcomeExperience.shouldPresent)
            WelcomeExperience.markPresented()
            #expect(!WelcomeExperience.shouldPresent)
        }
    }

    @Test
    func blankAndPendingCloudModels_areDetectedAndDiscarded() throws {
        let blank = CloudModel(deviceId: "test"), filled = CloudModel(deviceId: "test", model_identifier: "gpt-4o")
        #expect(WelcomeExperience.isBlank(blank) && !WelcomeExperience.isBlank(filled))
        #expect(!WelcomeExperience.isBlank(CloudModel(deviceId: "test", endpoint: "https://example.com/v1")) && !WelcomeExperience.isBlank(CloudModel(deviceId: "test", token: "sk-test")) && !WelcomeExperience.isBlank(CloudModel(deviceId: "test", name: "Mine")))
        #expect(!WelcomeExperience.hasExistingModel(cloudModels: [], localModelCount: 0) && !WelcomeExperience.hasExistingModel(cloudModels: [blank], localModelCount: 0))
        #expect(WelcomeExperience.hasExistingModel(cloudModels: [blank, filled], localModelCount: 0) && WelcomeExperience.hasExistingModel(cloudModels: [blank], localModelCount: 1))

        for (model, shouldDiscard) in [(blank, true), (filled, false)] {
            try withIsolatedDefaults("WelcomeExperienceTests") { defaults in
                WelcomeExperience.setPendingCloudModel(model.id, defaults: defaults)
                var removed: [CloudModel.ID] = []
                let discarded = WelcomeExperience.discardBlankPendingCloudModel(defaults: defaults, lookup: { $0 == model.id ? model : nil }, remove: { removed.append($0) })
                #expect(discarded == shouldDiscard && removed == (shouldDiscard ? [model.id] : []) && WelcomeExperience.pendingCloudModel(defaults: defaults) == nil)
            }
        }
        try withIsolatedDefaults("WelcomeExperienceTests") { defaults in
            var looked = false
            let result = WelcomeExperience.discardBlankPendingCloudModel(defaults: defaults, lookup: { _ in
                looked = true
                return blank
            }, remove: { _ in Issue.record("nothing to remove") })
            #expect(!result && !looked)
        }
    }

    @Test(arguments: [
        (true, false, .available, true), (true, true, .available, false),
        (false, false, .available, false), (true, false, .noAccount, false),
        (true, false, .restricted, false), (true, false, .couldNotDetermine, false),
        (true, false, .temporarilyUnavailable, false), (true, false, nil, false),
    ] as [(Bool, Bool, CKAccountStatus?, Bool)])
    @MainActor
    func syncPageOffersSync_matrix(row: (supported: Bool, enabled: Bool, status: CKAccountStatus?, expected: Bool)) {
        #expect(WelcomeSyncPage.offersSync(supported: row.supported, enabled: row.enabled, accountStatus: row.status) == row.expected)
    }

    @Test @MainActor
    func syncPageAndModelFooter_inTestEnvironment() async {
        #expect(await !WelcomeSyncPage.isOffered(timeout: .milliseconds(100)))
        for (local, pcc, expected) in [("Local", "PCC", "Local"), (nil, "PCC", "PCC"), ("", "PCC", "PCC"), ("Local", nil, "Local"), (nil, nil, nil)] as [(String?, String?, String?)] {
            #expect(WelcomeModelPage.footerReason(local: local, privateCloudCompute: pcc) == expected)
        }
    }

    @Test
    func `iCloud that does not answer in time counts as no iCloud`() async {
        #expect(await WelcomeSyncPage.answer(within: .seconds(30)) { true })
        #expect(await !WelcomeSyncPage.answer(within: .seconds(30)) { false })
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let began = ContinuousClock.now
        #expect(await !WelcomeSyncPage.answer(within: .milliseconds(100)) {
            _ = release.wait(timeout: .now() + 20)
            return true
        })
        #expect(began.duration(to: .now) < .seconds(10))
    }

    @Test @MainActor
    func `Next shows that something is going on while iCloud is looked up`() async throws {
        let (answers, answer) = AsyncStream.makeStream(of: Bool.self)
        let flow = WelcomeFlow(), bar = WelcomeActionBar(title: "Next") {}
        var asked = 0
        flow.isSyncOffered = {
            asked += 1
            return await answers.first { _ in true } ?? false
        }
        func isBusy() -> Bool { bar.primaryButton.configuration?.showsActivityIndicator == true }
        #expect(!isBusy())
        flow.showSync(from: bar)
        flow.showSync(from: bar)
        #expect(isBusy())
        answer.yield(true)
        for _ in 0 ..< 100 where isBusy() { try await Task.sleep(for: .milliseconds(20)) }
        #expect(!isBusy() && asked == 1)
    }
}

struct BrandingLabelTests {
    private func strings(table: String, localization: String) throws -> [String: Any] {
        let path = try #require(Bundle(for: BrandingLabel.self).path(forResource: table, ofType: "strings", inDirectory: nil, forLocalization: localization))
        return try #require(NSDictionary(contentsOfFile: path) as? [String: Any])
    }

    @Test(arguments: [("zh-Hans", "浮望"), ("zh-Hant", "浮望"), ("en", "FlowDown"), ("ja", "FlowDown"), ("de", "FlowDown")])
    func `the app name is Chinese in Chinese and FlowDown elsewhere`(localization: String, expected: String) throws {
        #expect(try strings(table: "Localizable", localization: localization)["FlowDown"] as? String == expected)
    }

    @Test(arguments: [("zh-Hans", "浮望"), ("zh-Hant", "浮望"), ("en", "FlowDown")])
    func `the home screen name follows the same rule`(localization: String, expected: String) throws {
        let table = try strings(table: "InfoPlist", localization: localization)
        #expect(table["CFBundleDisplayName"] as? String == expected && table["CFBundleName"] as? String == expected)
    }

    @Test
    func `launch deletes a custom branding name`() throws {
        try withIsolatedDefaults("retired.branding") { suite in
            suite.set("My Assistant", forKey: BrandingLabel.retiredBrandingTextKey)
            BrandingLabel.removeRetiredBrandingText(defaults: suite)
            #expect(suite.object(forKey: BrandingLabel.retiredBrandingTextKey) == nil)
        }
    }
}

@MainActor
struct SettingsAndInterfaceScopeTests {
    @Test
    func interfaceScope_searchResultCapabilitySummaryAndTextMeasurement() {
        let conversation = Conversation(deviceId: Storage.deviceId)
        conversation.update(\.title, to: "Searchable Conversation")
        let result = ConversationSearchResult(conversation: conversation, matchType: .message, matchedText: "needle", messagePreview: "preview text")
        #expect(result.conversation.id == conversation.id && result.matchedText == "needle" && result.messagePreview == "preview text")
        switch result.matchType {
        case .message: #expect(Bool(true))
        case .title, .recent: Issue.record("Expected message match type")
        }

        let caps: [ModelExchangeCapability] = [.visual, .tool, .developerRole]
        #expect(ModelExchangeCapability.summary(from: caps) == caps.map(\.displayName).joined(separator: ", ") && !ModelExchangeCapability.summary(from: []).isEmpty)

        let helper = TextMeasurementHelper()
        let text = NSAttributedString(string: String(repeating: "FlowDown measurement ", count: 12), attributes: [.font: UIFont.systemFont(ofSize: 17)])
        let wide = helper.measureSize(of: text, usingWidth: 320), narrow = helper.measureSize(of: text, usingWidth: 120)
        #expect(narrow.height >= wide.height && helper.measureSize(of: text, usingWidth: 120, lineLimit: 1).height <= narrow.height)
    }

    @Test
    func settingFooter_versionLabelLongPressOpensWelcome() throws {
        let footer = SettingController.SettingContent.SettingFooterView()
        let label = footer.versionLabel
        #expect(label.isUserInteractionEnabled && label.gestureRecognizers?.contains { $0 is UILongPressGestureRecognizer } == true)
        var opened = 0
        footer.onShowWelcome = { opened += 1 }
        let action = try #require(label.accessibilityCustomActions?.first)
        #expect(action.name == String(localized: "Show Welcome Screen") && action.actionHandler?(action) == true && opened == 1)
    }

    private func orderedTexts(in root: UIView) -> [String] {
        var result: [String] = []
        if let label = root as? UILabel, let text = label.text, !text.isEmpty {
            result.append(text)
        }
        for subview in root.subviews {
            result.append(contentsOf: orderedTexts(in: subview))
        }
        return result
    }

    @Test
    func generalSettings_placesChatTemplateInsideChatSection() throws {
        let controller = SettingController.SettingContent.GeneralController()
        controller.loadViewIfNeeded()

        let texts = orderedTexts(in: controller.stackView)
        let chatIndex = try #require(texts.firstIndex(of: String(localized: "Chat")))
        let templateIndex = try #require(texts.firstIndex(of: String(localized: "Chat Template")))
        let editorIndex = try #require(texts.firstIndex(of: String(localized: "Editor")))

        #expect(chatIndex < templateIndex)
        #expect(templateIndex < editorIndex)
    }

    @Test
    func inferenceSettings_removesConversationSectionAndChatTemplate() {
        let controller = SettingController.SettingContent.InferenceController()
        controller.loadViewIfNeeded()

        let texts = orderedTexts(in: controller.stackView)
        #expect(!texts.contains(String(localized: "Chat Template")))
        #expect(!texts.contains(String(localized: "Conversation")))
        #expect(texts.contains(String(localized: "Parameters")))
    }

    @Test
    func keyboardAndTranslation_areInExtensionsAndNotInGeneral() {
        let keyboard = String(localized: "Keyboard")
        let translation = String(localized: "Structured Translation")
        let general = SettingController.SettingContent.GeneralController()
        general.loadViewIfNeeded()
        let generalTexts = orderedTexts(in: general.stackView)
        #expect(!generalTexts.contains(keyboard))
        #expect(!generalTexts.contains(translation))

        let root = SettingController.SettingContent()
        root.loadViewIfNeeded()
        let pages = [String(localized: "Tools"), String(localized: "Extensions"), String(localized: "Data")]
        let shown = orderedTexts(in: root.stackView).filter(pages.contains)
        #if targetEnvironment(macCatalyst)
            #expect(shown == [pages[0], pages[2]])
        #else
            #expect(shown == pages)
            let extensions = SettingController.SettingContent.ExtensionsController()
            extensions.loadViewIfNeeded()
            let rows = [keyboard, String(localized: "FlowDown Keyboard"), String(localized: "Translation"), translation]
            #expect(orderedTexts(in: extensions.stackView).filter(rows.contains) == rows)
        #endif
    }

    #if !targetEnvironment(macCatalyst)
        @Test
        func settingController_usesSystemNavigationControllerAndFormSheet() {
            let controller = SettingController()

            #expect(!(controller is FadeBarNavigationController))
            #expect(controller.modalPresentationStyle == .formSheet)
            #expect(SettingController.preferredSize == CGSize(width: 600, height: 600))
            #expect(controller.preferredContentSize == SettingController.preferredSize)
            #if compiler(>=6.4.2)
                if #available(iOS 27.1, *) {
                    #expect(controller.preferredVerticalBarBehavior == .automatic)
                }
            #endif
        }

        @Test
        func settingContent_usesSystemCloseBarButtonItem() throws {
            let controller = SettingController()
            let root = try #require(controller.viewControllers.first as? SettingController.SettingContent)
            root.loadViewIfNeeded()

            let closeItem = try #require(root.navigationItem.rightBarButtonItem)
            #expect(closeItem.customView == nil)
        }

        @Test
        func stackScrollController_usesAutomaticInsetsInSystemNavigationController() {
            let page = SettingController.SettingContent.GeneralController()
            let nav = SettingController()
            nav.pushViewController(page, animated: false)
            page.loadViewIfNeeded()

            #expect(page.scrollView.contentInsetAdjustmentBehavior == .automatic)
        }

        @Test
        func stackScrollController_keepsManualInsetsInFadeBarNavigationController() {
            let page = StackScrollController()
            let nav = FadeBarNavigationController(rootViewController: page)
            _ = nav.view
            page.loadViewIfNeeded()

            #expect(page.scrollView.contentInsetAdjustmentBehavior == .never)
        }
    #endif
}

private final class SilentHubTransport: HubTransport {
    func data(for _: URLRequest) async throws -> (Data, HTTPURLResponse) {
        throw CancellationError()
    }

    func download(_: URLRequest, to _: URL, resumingFrom _: Int64, onLength _: @escaping (Int64) -> Void) async throws {
        throw CancellationError()
    }
}

@MainActor
struct PreferredContentSizeAuditTests {
    private func sampleHubModel() -> HubModelSummary {
        HubModelSummary(
            source: .huggingFace,
            id: "mlx-community/preferred-size-audit",
            author: "mlx-community",
            downloads: 42,
            task: "text-generation",
        )
    }

    @Test
    func settingsChildPages_leavePreferredContentSizeZero() async throws {
        let transport = SilentHubTransport()
        let model = sampleHubModel()
        let settings = SettingController()

        let childPages: [UIViewController] = [
            SettingController.SettingContent(),
            SettingController.SettingContent.GeneralController(),
            SettingController.SettingContent.InferenceController(),
            SettingController.SettingContent.ModelController(),
            SettingController.SettingContent.ToolsController(),
            SettingController.SettingContent.DataControlController(),
            SettingController.SettingContent.UpgradeIssuesController(),
            SettingController.SettingContent.MaintenanceController(),
            SettingController.SettingContent.PermissionController(),
            SettingController.SettingContent.SupportController(),
            ChatTemplateListController(),
            LogViewerController(),
            HubModelDownloadController(source: .huggingFace, transport: transport),
            HubModelDetailController(model: model, transport: transport),
            CodeEditorController(language: "markdown", text: "# Audit"),
            JsonEditorController(text: "{}"),
            JsonStringMapEditorController(text: "{}"),
            HTMLPreviewController(content: "<p>Audit</p>"),
            EvaluationHistoryController(),
            EvaluationAssistantController(identifier: "audit-model"),
        ]

        #if !targetEnvironment(macCatalyst)
            #expect(settings.modalPresentationStyle == .formSheet)
            #expect(settings.preferredContentSize == SettingController.preferredSize)
            #expect(settings.viewControllers.first?.preferredContentSize == .zero)
        #endif

        for page in childPages {
            #expect(page.preferredContentSize == .zero, "Child page \(type(of: page)) must not set preferredContentSize before load")
            #if !targetEnvironment(macCatalyst)
                settings.pushViewController(page, animated: false)
                page.loadViewIfNeeded()
                #expect(page.preferredContentSize == .zero, "Child page \(type(of: page)) must keep preferredContentSize == .zero after load")
                #expect(
                    settings.preferredContentSize == SettingController.preferredSize,
                    "SettingController preferredContentSize changed to \(settings.preferredContentSize) after pushing \(type(of: page))",
                )
            #else
                page.loadViewIfNeeded()
                #expect(page.preferredContentSize == .zero, "Child page \(type(of: page)) must keep preferredContentSize == .zero after load")
            #endif
        }

        #if !targetEnvironment(macCatalyst)
            try await withAsyncWindow(size: CGSize(width: 1024, height: 768), makeKey: true) { _, presenter in
                let presentedSettings = SettingController()
                presenter.present(presentedSettings, animated: false)
                #expect(presentedSettings.modalPresentationStyle == .formSheet)
                #expect(presentedSettings.preferredContentSize == SettingController.preferredSize)
                #expect(presentedSettings.viewControllers.first?.preferredContentSize == .zero)

                let pushedPages: [UIViewController] = [
                    SettingController.SettingContent.GeneralController(),
                    SettingController.SettingContent.ModelController(),
                    LogViewerController(),
                    CodeEditorController(language: "markdown", text: "# Audit"),
                ]
                for page in pushedPages {
                    presentedSettings.pushViewController(page, animated: false)
                    presentedSettings.view.layoutIfNeeded()
                    #expect(page.preferredContentSize == .zero)
                    #expect(presentedSettings.preferredContentSize == SettingController.preferredSize)
                }

                presentedSettings.dismiss(animated: false)
            }
        #endif
    }

    @Test
    func welcomeAndMigrationPages_keepSizeOnlyOnOuterContainer() async throws {
        let transport = SilentHubTransport()
        let flow = WelcomeFlow()
        let welcomeRoot = WelcomePageViewController(onNext: {})
        let welcomeModel = WelcomeModelPage(flow: flow)
        let welcomeSync = WelcomeSyncPage(flow: flow)
        let welcomeNotice = WelcomeNoticePage(flow: flow)
        let migrationFlow = MigrationFlow(entry: .intro)
        let migrationIntro = MigrationIntroPage(flow: migrationFlow)
        let migrationProgress = MigrationProgressPage(flow: migrationFlow)

        for page in [welcomeRoot, welcomeModel, welcomeSync, welcomeNotice, migrationIntro, migrationProgress] as [UIViewController] {
            #expect(page.preferredContentSize == .zero, "\(type(of: page)) must not set preferredContentSize")
            page.loadViewIfNeeded()
            #expect(page.preferredContentSize == .zero, "\(type(of: page)) must keep preferredContentSize == .zero after load")
        }

        #if !targetEnvironment(macCatalyst)
            try await withAsyncWindow(size: CGSize(width: 1024, height: 768), makeKey: true) { _, presenter in
                WelcomeFlow.present(from: presenter)
                let nav = try #require(presenter.presentedViewController as? WelcomeNavigationController)
                #expect(nav.modalPresentationStyle == .formSheet)
                #expect(nav.preferredContentSize == WelcomeFlow.preferredSize)
                let root = try #require(nav.viewControllers.first as? WelcomePageViewController)
                #expect(root.preferredContentSize == .zero)

                nav.setNavigationBarHidden(true, animated: false)
                nav.view.layoutIfNeeded()
                #expect(nav.preferredContentSize == WelcomeFlow.preferredSize)

                let pushedPages: [UIViewController] = [
                    WelcomeModelPage(flow: flow),
                    HubModelDownloadController(source: .huggingFace, transport: transport),
                    WelcomeNoticePage(flow: flow),
                ]
                for page in pushedPages {
                    nav.setNavigationBarHidden(false, animated: false)
                    nav.pushViewController(page, animated: false)
                    nav.view.layoutIfNeeded()
                    #expect(page.preferredContentSize == .zero, "\(type(of: page)) must not set preferredContentSize")
                    #expect(
                        nav.preferredContentSize == WelcomeFlow.preferredSize,
                        "WelcomeNavigationController preferredContentSize changed to \(nav.preferredContentSize) after pushing \(type(of: page))",
                    )
                }

                nav.dismiss(animated: false)
            }

            try await withAsyncWindow(size: CGSize(width: 1024, height: 768), makeKey: true) { _, presenter in
                let migrationNav = WelcomeNavigationController(rootViewController: MigrationIntroPage(flow: migrationFlow))
                migrationNav.modalPresentationStyle = .formSheet
                migrationNav.pinnedPreferredContentSize = WelcomeFlow.preferredSize
                presenter.present(migrationNav, animated: false)
                #expect(migrationNav.preferredContentSize == WelcomeFlow.preferredSize)
                #expect(migrationNav.viewControllers.first?.preferredContentSize == .zero)

                let progress = MigrationProgressPage(flow: migrationFlow)
                migrationNav.pushViewController(progress, animated: false)
                migrationNav.view.layoutIfNeeded()
                #expect(progress.preferredContentSize == .zero)
                #expect(migrationNav.preferredContentSize == WelcomeFlow.preferredSize)

                migrationNav.dismiss(animated: false)
            }
        #endif
    }

    @Test
    func modelExchangeAndTextEditor_sizeOuterContainerOnly() throws {
        let presented = ModelExchangeSelectionController.makePresentedController(
            appName: "AuditApp",
            reason: "Testing",
            capabilities: [],
            multipleSelection: true,
            onCancel: {},
            onConfirm: { _ in },
        )

        #if targetEnvironment(macCatalyst)
            let nav = try #require(presented.children.first as? FadeBarNavigationController)
            let child = try #require(nav.viewControllers.first as? ModelExchangeSelectionController)
            #expect(nav.preferredContentSize == .zero)
            #expect(child.preferredContentSize == .zero)
        #else
            let nav = try #require(presented as? FadeBarNavigationController)
            let child = try #require(nav.viewControllers.first as? ModelExchangeSelectionController)
            #expect(nav.modalPresentationStyle == .formSheet)
            #expect(nav.preferredContentSize == CGSize(width: 500, height: 600))
            #expect(child.preferredContentSize == .zero)
        #endif

        let textEditor = TextEditorController(text: "Hello")
        #expect(textEditor.rootController.preferredContentSize == .zero)
        #if !targetEnvironment(macCatalyst)
            #expect(textEditor.modalPresentationStyle == .formSheet)
            #expect(textEditor.preferredContentSize == CGSize(width: 555, height: 555))

            let unpinned = FadeBarNavigationController(rootViewController: CodeEditorController(language: "markdown", text: "Hello"))
            #expect(unpinned.preferredContentSize == .zero)
            #expect(unpinned.viewControllers.first?.preferredContentSize == .zero)
        #endif
    }

    @Test
    func standaloneModalsAndPopovers_keepPreferredContentSize() {
        let transport = SilentHubTransport()
        let download = HubModelDownloadProgressController(model: sampleHubModel(), transport: transport)
        #expect(download.modalPresentationStyle == .formSheet)
        #expect(download.preferredContentSize == CGSize(width: 500, height: 500))

        let anchor = UIView(frame: CGRect(x: 0, y: 0, width: 100, height: 24))
        let errorPopover = ErrorDetailController(details: "Request failed.", sourceView: anchor)
        #expect(errorPopover.modalPresentationStyle == .popover)
        #expect(errorPopover.preferredContentSize.width == ErrorDetailController.width)
        #expect(errorPopover.preferredContentSize.height > 0)

        let emojiPopover = EmojiPickerViewController(sourceView: anchor) { _ in }
        #expect(emojiPopover.modalPresentationStyle == .popover)
        #expect(emojiPopover.preferredContentSize == CGSize(width: 400, height: 300))
    }
}
