import AlertController
import Combine
import ConfigurableKit
@preconcurrency @testable import FlowDown
import Foundation
@testable import Storage
import Testing
import UIKit

/// The models of subscriptions where one is chosen, and the pages of an account.
@Suite(.serialized, .globalAppState) @MainActor
struct SubscriptionPickerTests {
    typealias Source = SubscriptionAccountSourceTests

    private static func with(_ label: String, _ body: @MainActor (Source.Desk) async throws -> Void) async throws {
        try await Source.with("picker-\(label)") { desk in
            let shared = SubscriptionAccountSource.shared
            SubscriptionAccountSource.shared = desk.source
            defer { SubscriptionAccountSource.shared = shared }
            try await body(desk)
        }
    }

    /// The titles, a menu's children in brackets.
    private static func outline(_ elements: [UIMenuElement]) -> [String] {
        elements.map { element in
            if let menu = element as? UIMenu { return "\(menu.title)[\(outline(menu.children).joined(separator: ", "))]" }
            return element.title + ((element as? UIAction)?.state == .on ? " ✓" : "")
        }
    }

    private static func picker(_ selection: String? = nil, needs capabilities: Set<ModelCapabilities> = []) -> [String] {
        outline(ModelManager.shared.buildModelSelectionMenu(currentSelection: selection, requiresCapabilities: capabilities) { _ in }).filter { $0.contains(plan) || $0.contains(signIn) }
    }

    private static let plan = String(localized: "Using \("ChatGPT") Plan"), manageUsageTitle = String(localized: "Manage Usage"), signIn = String(localized: "Sign In on This Device")

    @Test(.timeLimit(.minutes(1)))
    func `the picker lists the models that are on, under the plan they use`() async throws {
        try await Self.with("models") { desk in
            #expect(Self.picker().isEmpty)
            let id = try await desk.signIn(having: ["one", "two", "text"])
            func model(_ name: String) -> String { Source.model(id, name) }
            let elements = ModelManager.shared.buildModelSelectionMenu(currentSelection: model("two")) { _ in }
            let place = try #require(elements.firstIndex { $0.title == Self.plan })
            #expect(Self.outline([elements[place]]) == ["\(Self.plan)[ONE, TWO ✓, TEXT]"])
            #expect(Self.outline(elements).allSatisfy { !$0.contains(Self.manageUsageTitle) })
            #expect(Self.picker(needs: [.visual]) == ["\(Self.plan)[ONE, TWO]"])

            desk.source.setModel(model("one"), isOn: false, accountID: id)
            #expect(Self.picker() == ["\(Self.plan)[TWO, TEXT]"])
            for name in ["two", "text"] { desk.source.setModel(model(name), isOn: false, accountID: id) }
            #expect(Self.picker().isEmpty, "nothing to choose")
            _ = await desk.source.signOut(accountID: id)
            #expect(Self.picker().isEmpty, "nor anything to sign in for")
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func `four models and more go into a menu of their own`() async throws {
        try await Self.with("many") { desk in
            _ = try await desk.signIn(having: ["one", "two", "three", "four"])
            let elements = ModelManager.shared.buildModelSelectionMenu { _ in }
            #expect(Self.picker() == ["[ChatGPT[\(Self.plan)[ONE, TWO, THREE, FOUR]]]"])
            #expect(Self.outline(elements).allSatisfy { !$0.contains(Self.manageUsageTitle) })
        }
    }

    #if !targetEnvironment(macCatalyst)
        @Test(.timeLimit(.minutes(1)))
        func `the keyboard lists what it can use, and asks once per service`() async throws {
            typealias Page = SettingController.SettingContent.KeyboardSettingsController
            let defaults = AppGroup.sharedDefaults, before = KeyboardPreferences.allKeys.map { ($0, defaults?.object(forKey: $0)) }
            defer { for (key, value) in before { defaults?.set(value, forKey: key) } }
            for key in KeyboardPreferences.allKeys { defaults?.removeObject(forKey: key) }
            let manager = ModelManager.shared, local = manager.localModels.value
            let own = ["one", "two"].map { CloudModel(deviceId: "device", model_identifier: $0, endpoint: "https://models.example.invalid/v1/chat/completions") }
            manager.localModels.send([ModelTest.localModel("mlx-community/tiny", "mlx-community/tiny", context: .short_8k)])
            setenv("FLOWDOWN_PCC_FIXTURE", "available", 1)
            defer {
                unsetenv("FLOWDOWN_PCC_FIXTURE")
                manager.localModels.send(local)
            }
            try await Self.with("keyboard") { desk in
                let id = try await desk.signIn(having: ["luna"])
                for provider in ["cursor", "devin", "kiro", "qoder"] { desk.files.save(SubscriptionAccounts.file(id: UUID().uuidString, provider: provider)) }
                own.forEach(manager.insertCloudModel)
                let page = Page()
                page.sessions = desk.sessions
                @MainActor func menu() -> String { Self.outline(page.textActionMenu()).joined(separator: ", ") }
                @MainActor func asked() -> AlertViewController? { page.presentedViewController as? AlertViewController }
                #expect(Self.outline(manager.buildModelSelectionMenu { _ in }).joined().contains("tiny"))
                for absent in ["tiny", "Cursor", "Devin", "Kiro", "Qoder", AppleIntelligenceModelNames.privateCloudComputeModel] { #expect(!menu().contains(absent), "\(absent)") }
                #expect(menu().contains("LUNA") && menu().contains("one") && menu().hasSuffix("[\(String(localized: "Manage Existing Subscriptions"))]"))

                try await withAsyncWindow(root: page) { window, _ in
                    window.windowScene = try #require(UIApplication.shared.connectedScenes.first { $0 is UIWindowScene } as? UIWindowScene)
                    page.chooseTextModel(own[0].id)
                    try await ConvTest.waitUntil { asked() != nil }
                    #expect(KeyboardPreferences.textModelID() == nil, "not before the person agreed")
                    try await WrittenFileCardTests.press("Cancel", over: page)
                    #expect(KeyboardPreferences.textModelID() == nil && !KeyboardPreferences.hasAccepted("models.example.invalid", for: .text))

                    page.chooseTextModel(own[0].id)
                    try await WrittenFileCardTests.press("Continue", over: page)
                    try await ConvTest.waitUntil { KeyboardPreferences.textModelID() == own[0].id }
                    #expect(menu().contains("one ✓"))
                    page.chooseTextModel(own[1].id)
                    #expect(KeyboardPreferences.textModelID() == own[1].id && asked() == nil, "the same server")

                    page.chooseTextModel(Source.model(id, "luna"))
                    try await WrittenFileCardTests.press("Continue", over: page)
                    try await ConvTest.waitUntil { KeyboardPreferences.textModelID() == Source.model(id, "luna") }
                    #expect(menu().contains("LUNA ✓") && KeyboardPreferences.hasAccepted("chatgpt", for: .text))
                    #expect(!KeyboardPreferences.hasAccepted("chatgpt", for: .speech))

                    page.chooseTextModel(KeyboardTextModel.apple.id)
                    #expect(KeyboardPreferences.textModelID() == KeyboardTextModel.apple.id && asked() == nil, "it stays on the device")
                }
            }
        }
    #endif

    @Test(.timeLimit(.minutes(1)))
    func `more than eight enabled subscription models are not flattened to top level`() async throws {
        try await Self.with("cap-eight") { desk in
            let names = (1 ... 9).map { "m\($0)" }
            let id = try await desk.signIn(having: names)
            // Ensure >2 groups so the flattening branch is eligible.
            let extra1 = SubscriptionAccounts.file(id: UUID().uuidString, provider: "kimi-code", email: "")
            let extra2 = SubscriptionAccounts.file(id: UUID().uuidString, provider: "opencode-go", email: "Work")
            desk.files.save(extra1)
            desk.files.save(extra2)
            let selected = Source.model(id, "m1")
            let elements = ModelManager.shared.buildModelSelectionMenu(currentSelection: selected) { _ in }
            let topLevelActions = elements.compactMap { $0 as? UIAction }
            #expect(!topLevelActions.contains { $0.title == "M1" }, "9 models must remain in their submenu instead of flattening")
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func `an account that is not signed in here offers just that`() async throws {
        try await Self.with("signed-out") { desk in
            let id = try await desk.signIn().accountID
            _ = await desk.source.signOut(accountID: id)
            #expect(Self.picker() == ["ChatGPT[\(Self.signIn)]"])

            // One another device added, whose list is not known yet, is there to sign in to as well;
            // two accounts of the same provider are disambiguated by their account label (oldest first).
            var file = SubscriptionAccounts.file()
            file.models = []
            desk.files.save(file)
            let olderTitle = String(localized: "\("ChatGPT") (\("someone@example.invalid"))")
            let newerTitle = String(localized: "\("ChatGPT") (\("a+b@example.com"))")
            #expect(Self.picker() == ["\(olderTitle)[\(Self.signIn)]", "\(newerTitle)[\(Self.signIn)]"])
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func `all four providers show provider-specific picker titles, multi-account disambiguation, and token re-auth action`() async throws {
        try await Self.with("all-four-picker") { desk in
            let chatID = try await desk.signIn(having: ["one"])

            let orPersonal = ManagedModelFile(
                objectId: UUID().uuidString,
                provider: SubscriptionProvider.openRouter.rawValue,
                account: .init(subject: "or-1", email: "personal", clientID: "", keyHash: "hash1"),
                models: [
                    .init(identifier: "v/m1", name: "OR One", capabilities: [.visual], contextLength: 100_000, isEnabled: true),
                    .init(identifier: "v/m2", name: "OR Two", capabilities: [.tool], contextLength: 100_000, isEnabled: true),
                ],
            )
            let orWork = ManagedModelFile(
                objectId: UUID().uuidString,
                provider: SubscriptionProvider.openRouter.rawValue,
                account: .init(subject: "or-2", email: "work", clientID: "", keyHash: "hash2"),
                models: (1 ... 4).map {
                    .init(identifier: "v/w\($0)", name: "Work \($0)", capabilities: [.tool], contextLength: 100_000, isEnabled: true)
                },
            )
            let kimiGlobal = ManagedModelFile(
                objectId: UUID().uuidString,
                provider: SubscriptionProvider.kimiCode.rawValue,
                account: .init(subject: "global:k1", email: "", clientID: "", region: KimiCodeRegion.global.rawValue),
                models: [.init(identifier: "k3.2-flash", name: "K3.2 Flash", capabilities: [.visual, .tool], contextLength: 1_000_000, isEnabled: true)],
            )
            let kimiChina = ManagedModelFile(
                objectId: UUID().uuidString,
                provider: SubscriptionProvider.kimiCode.rawValue,
                account: .init(subject: "china:k2", email: "", clientID: "", region: KimiCodeRegion.china.rawValue),
                models: (1 ... 4).map {
                    .init(identifier: "k-cn-\($0)", name: "Kimi \($0)", capabilities: [.tool], contextLength: 200_000, isEnabled: true)
                },
            )
            let ocGo = ManagedModelFile(
                objectId: UUID().uuidString,
                provider: SubscriptionProvider.openCodeGo.rawValue,
                account: .init(subject: "wrk_1", email: "Studio", clientID: ""),
                models: [.init(identifier: "gpt-6-luna", name: "GPT-6 Luna", capabilities: [.visual, .tool], contextLength: 1_000_000, isEnabled: true)],
            )
            let ocGoLarge = ManagedModelFile(
                objectId: UUID().uuidString,
                provider: SubscriptionProvider.openCodeGo.rawValue,
                account: .init(subject: "wrk_2", email: "Team", clientID: ""),
                models: (1 ... 4).map {
                    .init(identifier: "oc-m-\($0)", name: "OC \($0)", capabilities: [.tool], contextLength: 200_000, isEnabled: true)
                },
            )
            for file in [orPersonal, orWork, kimiGlobal, kimiChina, ocGo, ocGoLarge] {
                desk.files.save(file)
                try desk.sessions.adopt(.permanentToken("tok-\(file.objectId)", provider: SubscriptionProvider(rawValue: file.provider)!, subject: file.account.subject), for: file.objectId)
            }
            await desk.expectSoon("all accounts loaded") { desk.source.accounts.value.count == 7 }

            let outlined = Self.outline(ModelManager.shared.buildModelSelectionMenu { _ in })
            let usingChatGPT = String(localized: "Using \("ChatGPT") Plan")
            let usingORPersonal = String(localized: "\(String(localized: "Using OpenRouter")) (\("personal"))")
            let usingORWork = String(localized: "\(String(localized: "Using OpenRouter")) (\("work"))")
            let orWorkGroup = String(localized: "\("OpenRouter") (\("work"))")
            let usingKimiGlobal = String(localized: "\(String(localized: "Using \("Kimi Code") Plan")) (\(String(localized: "Global")))")
            let usingKimiChina = String(localized: "\(String(localized: "Using \("Kimi Code") Plan")) (\(String(localized: "China Mainland")))")
            let kimiChinaGroup = String(localized: "\("Kimi Code") (\(String(localized: "China Mainland")))")
            let usingOpenCodeStudio = String(localized: "\(String(localized: "Using OpenCode Go")) (\("Studio"))")
            let usingOpenCodeTeam = String(localized: "\(String(localized: "Using OpenCode Go")) (\("Team"))")
            let openCodeTeamGroup = String(localized: "\("OpenCode Go") (\("Team"))")

            #expect(outlined.contains("\(usingChatGPT)[ONE]"))
            #expect(outlined.contains("\(usingORPersonal)[OR One, OR Two]"))
            #expect(outlined.contains("[\(orWorkGroup)[\(usingORWork)[Work 1, Work 2, Work 3, Work 4]]]"))
            #expect(outlined.contains("\(usingKimiGlobal)[K3.2 Flash]"))
            #expect(outlined.contains("[\(kimiChinaGroup)[\(usingKimiChina)[Kimi 1, Kimi 2, Kimi 3, Kimi 4]]]"))
            #expect(outlined.contains("\(usingOpenCodeStudio)[GPT-6 Luna]"))
            #expect(outlined.contains("[\(openCodeTeamGroup)[\(usingOpenCodeTeam)[OC 1, OC 2, OC 3, OC 4]]]"))
            #expect(outlined.allSatisfy { !$0.contains(Self.manageUsageTitle) })
            #expect(outlined.allSatisfy { !$0.contains("·") && !$0.contains("•") })

            // Verify multi-account disambiguation in CloudModel.modelFullName as well.
            let personalModelID = SubscriptionModelID(accountID: orPersonal.objectId, modelIdentifier: "v/m1").id
            let workModelID = SubscriptionModelID(accountID: orWork.objectId, modelIdentifier: "v/w1").id
            #expect(ModelManager.shared.cloudModel(identifier: personalModelID)?.modelFullName == "v/m1@OpenRouter (personal)")
            #expect(ModelManager.shared.cloudModel(identifier: workModelID)?.modelFullName == "v/w1@OpenRouter (work)")

            // Signed-out providers show OAuth "Sign In on This Device" or token "Enter Token on This Device" and never "Manage Usage".
            _ = await desk.source.signOut(accountID: kimiGlobal.objectId)
            _ = await desk.source.signOut(accountID: ocGo.objectId)
            let enterToken = String(localized: "Enter Token on This Device")
            let signInHere = String(localized: "Sign In on This Device")
            let kimiGlobalGroup = String(localized: "\("Kimi Code") (\(String(localized: "Global")))")
            let ocStudioGroup = String(localized: "\("OpenCode Go") (\("Studio"))")
            let signedOutOutline = Self.outline(ModelManager.shared.buildModelSelectionMenu { _ in })
            #expect(signedOutOutline.contains("\(kimiGlobalGroup)[\(signInHere)]"))
            #expect(signedOutOutline.contains("\(ocStudioGroup)[\(enterToken)]"))
            #expect(signedOutOutline.allSatisfy { !$0.contains(Self.manageUsageTitle) })
            #expect(chatID.isEmpty == false)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func `OpenRouter model picker loads 400 models, filters live, toggles one model into fdmm, and preserves accessibility labels`() async throws {
        try await SyncedDevice.with("picker-openrouter-400") { device in
            SyncSettings.setSyncEnabled(false)
            let erase = SubscriptionAccountStore.eraseCredentials
            let (defaults, suite) = try StorageUnitTestSupport.makeDefaults("OpenRouterPickerUI")
            let previousShared = SubscriptionAccountSource.shared
            defer {
                SubscriptionAccountSource.shared = previousShared
                SubscriptionAccountStore.eraseCredentials = erase
                defaults.removePersistentDomain(forName: suite)
            }
            try await SubscriptionTest.with(accounts: []) { manager in
                ModelManager.ModelIdentifier.defaultModelForConversation = ""
                let server = OpenRouterSubscriptionTests.FakeOpenRouterServer()
                let entries: [[String: Any]] = (0 ..< 400).map { idx in
                    [
                        "id": "vendor/model-\(idx)",
                        "name": "Vendor: Model \(idx)",
                        "context_length": 200_000,
                        "architecture": [
                            "input_modalities": idx == 0 ? ["text", "image"] : ["text"],
                            "output_modalities": ["text"],
                        ],
                        "supported_parameters": idx % 2 == 0 ? ["tools"] : ["temperature"],
                    ] as [String: Any]
                }
                server.update { $0.userModelsPayload = ["data": entries] }
                let credentials = SubscriptionCredentialMemoryStore()
                let browser = ChatGPTTestBrowser { page in try await ChatGPTTestBrowser.visit(server.allow(page)) }
                let sessions = SubscriptionSessions(store: credentials, openRouterClient: server.client)
                let signIn = SubscriptionSignIn(sessions: sessions, presenter: browser, timeLimit: .seconds(30), notifications: NotificationCenter())
                let source = SubscriptionAccountSource(sessions: sessions, signIn: signIn, defaults: defaults)
                source.connect(to: manager)
                SubscriptionAccountSource.shared = source
                _ = try await device.launch()

                let signedIn = try await source.signIn(to: .openRouter)
                let picker = SubscriptionModelPickerController(accountID: signedIn.accountID)
                try await withAsyncWindow(root: UINavigationController(rootViewController: picker)) { window, _ in
                    window.layoutIfNeeded()
                    picker.loadViewIfNeeded()
                    try await ConvTest.waitUntil(timeout: .seconds(15)) {
                        picker.displayedModels.count == 400 && !picker.loadingIndicator.isAnimating
                    }
                    #expect(picker.dataSource.snapshot().numberOfItems == 400)
                    #expect(SubscriptionAccountStore.shared.account(id: signedIn.accountID)?.models.isEmpty == true)

                    // Filter by identifier and by display name.
                    picker.applyFilter("vendor/model-399")
                    #expect(picker.displayedModels.map(\.identifier) == ["vendor/model-399"] && picker.noMatchLabel.isHidden)
                    picker.applyFilter("Model 123")
                    #expect(picker.displayedModels.map(\.identifier) == ["vendor/model-123"])
                    picker.applyFilter("definitely-missing-model")
                    #expect(picker.displayedModels.isEmpty && !picker.noMatchLabel.isHidden)

                    // Toggle model-0 on via the table cell switch and verify only 1 model is persisted in .fdmm.
                    picker.applyFilter("vendor/model-0")
                    picker.view.layoutIfNeeded()
                    picker.tableView.layoutIfNeeded()
                    let cell = try #require(picker.tableView.cellForRow(at: IndexPath(row: 0, section: 0)) as? SubscriptionCatalogModelCell)
                    #expect(cell.content.switchView.accessibilityLabel == "Vendor: Model 0")
                    let detail = cell.content.descriptionLabel.text ?? ""
                    #expect(!detail.contains("·") && !detail.contains("•"))

                    cell.content.switchView.setOn(true, animated: false)
                    cell.content.switchView.sendActions(for: .valueChanged)
                    #expect(SubscriptionAccountStore.shared.account(id: signedIn.accountID)?.models.map(\.identifier) == ["vendor/model-0"])

                    cell.content.switchView.setOn(false, animated: false)
                    cell.content.switchView.sendActions(for: .valueChanged)
                    #expect(SubscriptionAccountStore.shared.account(id: signedIn.accountID)?.models.isEmpty == true)

                    picker.applyFilter("")
                    #expect(picker.displayedModels.count == 400)
                }
            }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func `sign-in page renders browser and token forms accurately for all four providers`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()

        // ChatGPT (Form A, branded)
        let chatGPT = SubscriptionSignInController(provider: .chatGPT)
        chatGPT.loadViewIfNeeded()
        #expect(chatGPT.tokenTextField == nil && chatGPT.regionRow == nil)
        #expect(chatGPT.actionBar.primaryButton.isEnabled)
        #expect(chatGPT.actionBar.primaryButton.configuration?.title == "Continue with ChatGPT")

        // OpenRouter (Form A, plain)
        let openRouter = SubscriptionSignInController(provider: .openRouter)
        openRouter.loadViewIfNeeded()
        #expect(openRouter.tokenTextField == nil && openRouter.regionRow == nil)
        #expect(openRouter.actionBar.primaryButton.isEnabled)
        #expect(openRouter.actionBar.primaryButton.configuration?.title == String(localized: "Continue with OpenRouter"))

        // Kimi Code (OAuth device flow + region picker, no token input)
        let kimi = SubscriptionSignInController(provider: .kimiCode)
        kimi.loadViewIfNeeded()
        #expect(kimi.regionRow != nil && kimi.consoleRow == nil && kimi.tokenTextField == nil)
        #expect(kimi.selectedRegion == SubscriptionRegion.defaultRegion)
        #expect(kimi.actionBar.primaryButton.isEnabled)
        #expect(kimi.actionBar.primaryButton.configuration?.title == String(localized: "Continue with \(SubscriptionProvider.kimiCode.title)"))
        kimi.selectRegion(.china)
        #expect(kimi.consoleURL.absoluteString == "https://www.kimi.com/code/console")
        #expect(kimi.regionRow?.value == String(localized: "China Mainland"))
        kimi.selectRegion(.global)
        #expect(kimi.consoleURL.absoluteString == "https://www.kimi.ai/code/console")
        #expect(kimi.regionRow?.value == String(localized: "Global"))

        // OpenCode Go (Form B, no region picker, secure token input, disabled Continue when empty)
        let openCode = SubscriptionSignInController(provider: .openCodeGo)
        openCode.loadViewIfNeeded()
        #expect(openCode.regionRow == nil && openCode.consoleRow != nil)
        #expect(openCode.consoleURL.absoluteString == "https://opencode.ai/console")
        let ocField = try #require(openCode.tokenTextField)
        #expect(ocField.isSecureTextEntry && !openCode.actionBar.primaryButton.isEnabled)
        ocField.text = "oc_sk_test_1"
        ocField.sendActions(for: .editingChanged)
        #expect(openCode.actionBar.primaryButton.isEnabled)
    }

    @Test(.timeLimit(.minutes(1)))
    func `account page renders provider-specific copy, OpenRouter Choose Models, Kimi region status, and token re-auth`() async throws {
        try await SyncedDevice.with("picker-account-pages-all-four") { device in
            SyncSettings.setSyncEnabled(false)
            let erase = SubscriptionAccountStore.eraseCredentials
            let (defaults, suite) = try StorageUnitTestSupport.makeDefaults("AccountPagesAllFour")
            let previousShared = SubscriptionAccountSource.shared
            defer {
                SubscriptionAccountSource.shared = previousShared
                SubscriptionAccountStore.eraseCredentials = erase
                defaults.removePersistentDomain(forName: suite)
            }
            try await SubscriptionTest.with(accounts: []) { manager in
                let orServer = OpenRouterSubscriptionTests.FakeOpenRouterServer()
                let kimiServer = KimiCodeSubscriptionTests.FakeKimiServer()
                let ocServer = OpenCodeGoSubscriptionTests.FakeOpenCodeServer()
                ocServer.update {
                    $0.modelsPayload = ["data": [
                        ["id": "gpt-6-luna", "name": "GPT-6 Luna", "type": "chat", "recommended_api": "responses", "go": ["featured": true]],
                    ]]
                }
                let credentials = SubscriptionCredentialMemoryStore()
                let sessions = SubscriptionSessions(
                    store: credentials,
                    openRouterClient: orServer.client,
                    kimiCodeClient: kimiServer.client,
                    openCodeGoClient: ocServer.client,
                )
                let signIn = SubscriptionSignIn(sessions: sessions, presenter: ChatGPTTestBrowser { _ in }, notifications: NotificationCenter())
                let source = SubscriptionAccountSource(sessions: sessions, signIn: signIn, defaults: defaults)
                source.connect(to: manager)
                SubscriptionAccountSource.shared = source
                _ = try await device.launch()

                let orFile = ManagedModelFile(
                    objectId: UUID().uuidString,
                    provider: SubscriptionProvider.openRouter.rawValue,
                    account: .init(subject: "or-sub", email: "sk-or-v1-au7...890", clientID: "", keyHash: "deadbeef"),
                    models: [],
                )
                let kimiFile = ManagedModelFile(
                    objectId: UUID().uuidString,
                    provider: SubscriptionProvider.kimiCode.rawValue,
                    account: .init(subject: "china:sub", email: "", clientID: "", region: KimiCodeRegion.china.rawValue),
                    models: KimiCodeSubscriptionClient.builtInModels,
                )
                let ocFile = ManagedModelFile(
                    objectId: UUID().uuidString,
                    provider: SubscriptionProvider.openCodeGo.rawValue,
                    account: .init(subject: "wrk_9", email: "Studio Workspace", clientID: ""),
                    models: [.init(identifier: "gpt-6-luna", name: "GPT-6 Luna", capabilities: [.visual, .tool], contextLength: 1_000_000, isEnabled: true)],
                )
                for file in [orFile, kimiFile, ocFile] {
                    SubscriptionAccountStore.shared.save(file)
                    try sessions.adopt(.permanentToken("tok-\(file.objectId)", provider: SubscriptionProvider(rawValue: file.provider)!, subject: file.account.subject), for: file.objectId)
                }
                try await ConvTest.waitUntil(timeout: .seconds(10)) { source.accounts.value.count == 3 }

                // Check list descriptions & search matching for all 3 new providers.
                let orInfo = try #require(source.account(orFile.objectId))
                let kimiInfo = try #require(source.account(kimiFile.objectId))
                let ocInfo = try #require(source.account(ocFile.objectId))
                #expect(orInfo.listDescription == ["sk-or-v1-au7...890", String(localized: "\(0) models")].joinedWithLocalizedComma())
                #expect(kimiInfo.listDescription == [String(localized: "China Mainland"), String(localized: "\(5) models")].joinedWithLocalizedComma())
                #expect(kimiInfo.matches(String(localized: "China Mainland")) && kimiInfo.matches("kimi.com") && kimiInfo.matches("K3.2 Flash"))
                #expect(ocInfo.listDescription == ["Studio Workspace", String(localized: "1 model")].joinedWithLocalizedComma())
                for desc in [orInfo.listDescription, kimiInfo.listDescription, ocInfo.listDescription] {
                    #expect(!desc.contains("·") && !desc.contains("•"))
                }

                // 1. OpenRouter account page: "Using OpenRouter", empty hint, "Choose Models" when signed in,
                //    and hides "Choose Models" when signed out so user cannot tap into an unauthenticated catalog error.
                try await withAsyncWindow(root: UINavigationController(rootViewController: SubscriptionAccountController(accountID: orFile.objectId))) { _, root in
                    let page = try #require((root as? UINavigationController)?.topViewController)
                    page.loadViewIfNeeded()
                    @MainActor func pageTexts() -> [String] { Self.texts(page.view) }
                    #expect(pageTexts().contains(String(localized: "Using OpenRouter")))
                    #expect(pageTexts().contains(String(localized: "No models enabled yet. Tap Choose Models below to select models.")))
                    #expect(pageTexts().contains(String(localized: "Choose Models")))
                    #expect(pageTexts().allSatisfy { !$0.contains("·") && !$0.contains("•") })
                    _ = await source.signOut(accountID: orFile.objectId)
                    try await ConvTest.waitUntil(timeout: .seconds(10)) { pageTexts().contains(String(localized: "Sign In on This Device")) }
                    #expect(!pageTexts().contains(String(localized: "Choose Models")))
                    #expect(!pageTexts().contains(String(localized: "No models enabled yet. Tap Choose Models below to select models.")))
                }

                // 2. Kimi Code account page: China Mainland header + status, NO auto-update promise,
                //    keeps region visible and shows "Sign In on This Device" when signed out (OAuth flow).
                try await withAsyncWindow(root: UINavigationController(rootViewController: SubscriptionAccountController(accountID: kimiFile.objectId))) { _, root in
                    let page = try #require((root as? UINavigationController)?.topViewController)
                    page.loadViewIfNeeded()
                    @MainActor func pageTexts() -> [String] { Self.texts(page.view) }
                    #expect(pageTexts().contains(String(localized: "China Mainland")))
                    #expect(pageTexts().contains(String(localized: "Using Kimi Code Plan (China Mainland)")))
                    #expect(pageTexts().contains(String(localized: "Models you turn off don't appear in the model menu.")))
                    #expect(!pageTexts().contains { $0.contains("updates automatically") })
                    _ = await source.signOut(accountID: kimiFile.objectId)
                    try await ConvTest.waitUntil(timeout: .seconds(10)) { pageTexts().contains(String(localized: "Sign In on This Device")) }
                    #expect(pageTexts().contains(String(localized: "China Mainland")))
                    #expect(!pageTexts().contains(String(localized: "Enter Token on This Device")))
                }

                // 3. OpenCode Go account page: "Using OpenCode Go", OpenCode auto-update footer, "Enter Token on This Device" when signed out.
                try await withAsyncWindow(root: UINavigationController(rootViewController: SubscriptionAccountController(accountID: ocFile.objectId))) { _, root in
                    let page = try #require((root as? UINavigationController)?.topViewController)
                    page.loadViewIfNeeded()
                    @MainActor func pageTexts() -> [String] { Self.texts(page.view) }
                    #expect(pageTexts().contains("Studio Workspace"))
                    #expect(pageTexts().contains(String(localized: "Using OpenCode Go")))
                    #expect(pageTexts().contains(String(localized: "Models you turn off don't appear in the model menu. The model list comes from \("OpenCode") and updates automatically.")))
                    _ = await source.signOut(accountID: ocFile.objectId)
                    try await ConvTest.waitUntil(timeout: .seconds(10)) { pageTexts().contains(String(localized: "Enter Token on This Device")) }
                }
            }
        }
    }

    /// Everything a page says, from top to bottom.
    @MainActor private static func texts(_ view: UIView) -> [String] {
        view.subviews.flatMap { ($0 as? UILabel).flatMap(\.text).map { [$0] } ?? texts($0) }
    }

    @MainActor private static func switches(_ view: UIView) -> [UISwitch] {
        view.subviews.flatMap { ($0 as? UISwitch).map { [$0] } ?? switches($0) }
    }

    @Test(.timeLimit(.minutes(1)))
    func `the page of an account follows its sign-in`() async throws {
        try await Self.with("page") { desk in
            let id = try await desk.formerAccount(models: Source.models(["one"]))
            try await withAsyncWindow(root: UINavigationController(rootViewController: SubscriptionAccountController(accountID: id))) { _, root in
                let page = try #require((root as? UINavigationController)?.topViewController)
                page.loadViewIfNeeded()
                @MainActor func shows(_ text: String) -> Bool { Self.texts(page.view).contains { $0.contains(text) } }
                #expect(shows("a+b@example.com") && shows(Self.plan) && shows("ONE") && shows(String(localized: "Sign Out")) && !shows(Self.signIn))
                #expect(Self.switches(page.view).map(\.accessibilityLabel) == ["ONE"])
                _ = await desk.source.signOut(accountID: id)
                await desk.expectSoon("signed out") { shows(Self.signIn) && !shows(String(localized: "Sign Out")) && !shows(Self.plan) }
                #expect(shows("ONE") && shows(String(localized: "Remove Account")))
                try await desk.signIn(id)
                await desk.expectSoon("signed in") { !shows(Self.signIn) && shows(Self.plan) }
            }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func `the model list has a row for an account and not one for each of its models`() async throws {
        try await Self.with("list") { desk in
            let id = try await desk.signIn(having: ["one", "two"])
            let controller = SettingController.SettingContent.ModelController()
            controller.loadViewIfNeeded()
            @MainActor func rows() -> [String] { controller.dataSource.snapshot().itemIdentifiers(inSection: .subscription).map(\.identifier) }
            await desk.expectSoon("the row") { controller.dataSource.snapshot().sectionIdentifiers.first == .subscription && rows() == [id] }
            let models = controller.dataSource.snapshot().itemIdentifiers.map(\.identifier)
            #expect(!models.contains { SubscriptionModels.isSubscriptionModel($0) })
            _ = await desk.source.remove(accountID: id)
            await desk.expectSoon("gone") { !controller.dataSource.snapshot().sectionIdentifiers.contains(.subscription) }
        }
    }

    @Test
    func `somebody with a subscription is not greeted as if there were no model`() async throws {
        try await Self.with("welcome") { desk in
            let others = WelcomeExperience.hasExistingModel(cloudModels: ModelManager.shared.cloudModels.value, localModelCount: ModelManager.shared.localModels.value.count)
            #expect(WelcomeExperience.hasExistingModel == others)
            desk.files.save(SubscriptionAccounts.file())
            #expect(WelcomeExperience.hasExistingModel)
        }
    }

    @Test @MainActor
    func `tap-to-dismiss keyboard ignores text inputs and controls inside token sign-in pages`() throws {
        let page = SubscriptionSignInController(provider: .openCodeGo)
        page.loadViewIfNeeded()
        let field = try #require(page.tokenTextField)
        #expect(!DismissKeyboardTapDelegate.shouldDismiss(forTouchIn: field))
        #expect(!DismissKeyboardTapDelegate.shouldDismiss(forTouchIn: field.superview))
        #expect(!DismissKeyboardTapDelegate.shouldDismiss(forTouchIn: page.actionBar.primaryButton))
        let plain = UIView()
        page.view.addSubview(plain)
        #expect(DismissKeyboardTapDelegate.shouldDismiss(forTouchIn: plain))

        // Token sign-in pages place the input section ABOVE the 3 explanation rows.
        for provider in [SubscriptionProvider.openCodeGo, .openCodeZen, .fireworksNexus] {
            let signIn = SubscriptionSignInController(provider: provider)
            signIn.loadViewIfNeeded()
            let ordered = Self.texts(signIn.view)
            let tokenIdx = try #require(ordered.firstIndex(of: String(localized: "Authorization Token")))
            let consoleIdx = try #require(ordered.firstIndex(of: String(localized: "Get Authorization Token")))
            let firstPoint = String(localized: provider.page.signInPoints[0].title)
            let pointIdx = try #require(ordered.firstIndex(of: firstPoint))
            #expect(tokenIdx < pointIdx && consoleIdx < pointIdx)
        }
    }
}
