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

    #if !targetEnvironment(macCatalyst)
        @Test
        func settingController_usesSystemNavigationControllerAndPageSheet() {
            let controller = SettingController()

            #expect(!(controller is FadeBarNavigationController))
            #expect(controller.modalPresentationStyle == .pageSheet)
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
