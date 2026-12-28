import AppIntents
@testable import ChatClientKit
import Combine
@preconcurrency @testable import FlowDown
import Foundation
import os
@testable import Storage
import Testing
import UniformTypeIdentifiers

@Suite(.serialized, .globalAppState)
struct ShortcutSubscriptionTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    private static let signedInAccountID = "11111111-2222-4333-8444-555555555551"
    private static let signedInAccount2ID = "11111111-2222-4333-8444-555555555552"
    private static let signedOutAccountID = "22222222-2222-4333-8444-555555555555"
    private static let expiredAccountID = "33333333-2222-4333-8444-555555555555"
    private static let lockedAccountID = "44444444-2222-4333-8444-555555555555"

    private static func makeAccounts() -> [ManagedModelFile] {
        [
            ManagedModelFile(
                objectId: signedInAccountID,
                provider: SubscriptionProvider.chatGPT.rawValue,
                account: .init(subject: "s1", email: "work@example.com", clientID: "c1"),
                models: [
                    .init(identifier: "gpt-5.4", name: "GPT-5.4", capabilities: [.visual, .tool, .developerRole], contextLength: 200_000, isEnabled: true),
                    .init(identifier: "gpt-5.4-hidden", name: "GPT-5.4 Hidden", capabilities: [.tool], contextLength: 200_000, isEnabled: false),
                ],
                creation: Date(timeIntervalSince1970: 100),
            ),
            ManagedModelFile(
                objectId: signedInAccount2ID,
                provider: SubscriptionProvider.chatGPT.rawValue,
                account: .init(subject: "s1b", email: "personal@example.com", clientID: "c1b"),
                models: [
                    .init(identifier: "gpt-5.4", name: "GPT-5.4", capabilities: [.tool], contextLength: 200_000, isEnabled: true),
                ],
                creation: Date(timeIntervalSince1970: 150),
            ),
            ManagedModelFile(
                objectId: signedOutAccountID,
                provider: SubscriptionProvider.claude.rawValue,
                account: .init(subject: "s2", email: "claude@example.com", clientID: ""),
                models: [
                    .init(identifier: "claude-sonnet-4-6", name: "Claude Sonnet 4.6", capabilities: [.tool], contextLength: 200_000, isEnabled: true),
                ],
                creation: Date(timeIntervalSince1970: 200),
            ),
            ManagedModelFile(
                objectId: expiredAccountID,
                provider: SubscriptionProvider.openRouter.rawValue,
                account: .init(subject: "s3", email: "or@example.com", clientID: ""),
                models: [
                    .init(identifier: "openai/gpt-4o-mini", name: "GPT-4o Mini", capabilities: [.tool], contextLength: 128_000, isEnabled: true),
                ],
                creation: Date(timeIntervalSince1970: 300),
            ),
            ManagedModelFile(
                objectId: lockedAccountID,
                provider: SubscriptionProvider.kimiCode.rawValue,
                account: .init(subject: "s4", email: "kimi@example.com", clientID: ""),
                models: [
                    .init(identifier: "k3.2-flash", name: "K3.2 Flash", capabilities: [.tool], contextLength: 200_000, isEnabled: true),
                ],
                creation: Date(timeIntervalSince1970: 400),
            ),
        ]
    }

    private static func makeSnapshot(defaultModel: String = "") -> ShortcutsModelCatalog.Snapshot {
        let cloud = STTest.cloudModel(id: "cloud-classic-1", identifier: "deepseek-chat", name: "DeepSeek Chat")
        let accounts = makeAccounts()
        return ShortcutsModelCatalog.Snapshot(
            localModels: [],
            cloudModels: [cloud],
            defaultModelForConversation: defaultModel,
            appleIntelligenceEnabled: false,
            isOnDeviceAppleIntelligenceAvailable: false,
            onDeviceAppleIntelligenceIdentifier: nil,
            onDeviceAppleIntelligenceDisplayName: nil,
            privateCloudComputeEnabled: false,
            isPrivateCloudComputeAvailable: false,
            modelNameResolver: { $0 == cloud.id ? "DeepSeek Chat" : $0 },
            subscriptionModels: [],
            subscriptionAccounts: accounts,
            subscriptionProblemResolver: { id in
                guard let parsed = SubscriptionModelID(id) else { return nil }
                switch parsed.accountID.lowercased() {
                case signedOutAccountID.lowercased(): return .signInRequired(.claude)
                case expiredAccountID.lowercased(): return .signInExpired(.openRouter)
                case lockedAccountID.lowercased(): return .deviceLocked
                default: return nil
                }
            },
        )
    }

    @Test
    @MainActor
    func `source filter separates subscription from cloud, displays clean provider subtitle without middle dots, and matches keywords`() throws {
        let snapshot = Self.makeSnapshot()
        let subModels = ShortcutsModelCatalog.availableModels(from: snapshot, source: .subscription)
        let cloudModels = ShortcutsModelCatalog.availableModels(from: snapshot, source: .cloud)
        let allModels = ShortcutsModelCatalog.availableModels(from: snapshot, source: .all)

        #expect(cloudModels.map(\.id) == ["cloud-classic-1"])
        #expect(subModels.count == 2)
        #expect(allModels.count == 3)

        let workID = SubscriptionModelID(accountID: Self.signedInAccountID, modelIdentifier: "gpt-5.4").id
        let workEntity = try #require(subModels.first { $0.id == workID })
        #expect(workEntity.displayName == "GPT-5.4")
        #expect(workEntity.source == .subscription)
        #expect(workEntity.providerLabel == "ChatGPT (work@example.com)")
        #expect(!workEntity.displayName.contains("·") && !workEntity.displayName.contains("•"))
        #expect(!(workEntity.providerLabel ?? "").contains("·") && !(workEntity.providerLabel ?? "").contains("•"))
        #expect(workEntity.matches("chatgpt"))
        #expect(workEntity.matches("work@example.com"))
        #expect(workEntity.matches("subscription"))
        #expect(workEntity.matches(String(localized: "Subscription")))

        // Signed-out, expired, locked, and disabled models are excluded from availableModels.
        let excludedIDs = [
            SubscriptionModelID(accountID: Self.signedInAccountID, modelIdentifier: "gpt-5.4-hidden").id,
            SubscriptionModelID(accountID: Self.signedOutAccountID, modelIdentifier: "claude-sonnet-4-6").id,
            SubscriptionModelID(accountID: Self.expiredAccountID, modelIdentifier: "openai/gpt-4o-mini").id,
            SubscriptionModelID(accountID: Self.lockedAccountID, modelIdentifier: "k3.2-flash").id,
        ]
        for excluded in excludedIDs {
            #expect(!allModels.contains { $0.id == excluded })
        }
    }

    @Test
    @MainActor
    func `saved shortcut entities resolve case-insensitively and surface clear SubscriptionError on inference`() throws {
        let snapshot = Self.makeSnapshot()
        let signedInID = SubscriptionModelID(accountID: Self.signedInAccountID, modelIdentifier: "gpt-5.4").id
        let disabledID = SubscriptionModelID(accountID: Self.signedInAccountID, modelIdentifier: "gpt-5.4-hidden").id
        let signedOutID = SubscriptionModelID(accountID: Self.signedOutAccountID, modelIdentifier: "claude-sonnet-4-6").id
        let expiredID = SubscriptionModelID(accountID: Self.expiredAccountID, modelIdentifier: "openai/gpt-4o-mini").id
        let lockedID = SubscriptionModelID(accountID: Self.lockedAccountID, modelIdentifier: "k3.2-flash").id

        // Case-insensitive lookup preserves configured chips even for disabled/signed-out/expired accounts.
        let resolvedEntities = ShortcutsModelCatalog.entities(
            for: [signedInID.uppercased(), disabledID.lowercased(), signedOutID.uppercased(), expiredID.lowercased()],
            in: snapshot,
        )
        #expect(resolvedEntities.map(\.id) == [signedInID, disabledID, signedOutID, expiredID])
        #expect(ShortcutsModelCatalog.isModelAvailable(signedInID.uppercased(), in: snapshot))
        #expect(ShortcutsModelCatalog.canonicalAvailableIdentifier(signedInID.lowercased(), in: snapshot) == signedInID)

        // Signed-in disabled model can still be executed when explicitly referenced in a saved shortcut.
        let disabledEntity = ShortcutsEntities.ModelEntity(id: disabledID.uppercased(), displayName: "GPT-5.4 Hidden", source: .subscription)
        #expect(try ShortcutsModelCatalog.resolveModelIdentifier(explicit: disabledEntity, in: snapshot) == disabledID)

        // Signed-out, expired, and locked accounts throw specific SubscriptionError instead of modelUnavailable or fallback.
        let signedOutEntity = ShortcutsEntities.ModelEntity(id: signedOutID, displayName: "Claude Sonnet 4.6", source: .subscription)
        #expect(throws: SubscriptionError.signInRequired(.claude)) {
            _ = try ShortcutsModelCatalog.resolveModelIdentifier(explicit: signedOutEntity, in: snapshot)
        }
        let expiredEntity = ShortcutsEntities.ModelEntity(id: expiredID, displayName: "GPT-4o Mini", source: .subscription)
        #expect(throws: SubscriptionError.signInExpired(.openRouter)) {
            _ = try ShortcutsModelCatalog.resolveModelIdentifier(explicit: expiredEntity, in: snapshot)
        }
        let lockedEntity = ShortcutsEntities.ModelEntity(id: lockedID, displayName: "K3.2 Flash", source: .subscription)
        #expect(throws: SubscriptionError.deviceLocked) {
            _ = try ShortcutsModelCatalog.resolveModelIdentifier(explicit: lockedEntity, in: snapshot)
        }

        // Default model pointing to an expired subscription also propagates SubscriptionError instead of falling back to cloud.
        let expiredDefaultSnapshot = Self.makeSnapshot(defaultModel: expiredID.lowercased())
        #expect(throws: SubscriptionError.signInExpired(.openRouter)) {
            _ = try ShortcutsModelCatalog.resolveModelIdentifier(explicit: nil, in: expiredDefaultSnapshot)
        }
    }

    @Test
    @MainActor
    func `TranscribeAudioIntent rejects subscription models with audioNotSupportedByModel`() async throws {
        guard #available(iOS 18.0, macCatalyst 18.0, *) else { return }
        try await SubscriptionTest.with { _ in
            let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("shortcut-sub-audio-\(UUID().uuidString).wav")
            try STTest.wavData().write(to: tempURL)
            defer { try? FileManager.default.removeItem(at: tempURL) }

            let subEntity = ShortcutsEntities.ModelEntity(id: SubscriptionTest.chat, displayName: "GPT-6.1 Sol", source: .subscription, providerLabel: "ChatGPT")
            let intent = STTest.make(TranscribeAudioIntent()) {
                $0.model = subEntity
                $0.audio = IntentFile(fileURL: tempURL, filename: "clip.wav", type: .wav)
            }
            do {
                _ = try await intent.perform()
                Issue.record("Expected ShortcutError.audioNotSupportedByModel")
            } catch let error as ShortcutError {
                guard case .audioNotSupportedByModel = error else {
                    Issue.record("Expected audioNotSupportedByModel, got \(error)")
                    return
                }
            }
        }
    }

    @Test
    @MainActor
    func `disabled default subscription model stays selectable, GetDefaultModelIntent includes provider label, and configuration intents surface SubscriptionError`() async throws {
        let disabledID = SubscriptionModelID(accountID: Self.signedInAccountID, modelIdentifier: "gpt-5.4-hidden").id
        let signedInID = SubscriptionModelID(accountID: Self.signedInAccountID, modelIdentifier: "gpt-5.4").id
        let signedOutID = SubscriptionModelID(accountID: Self.signedOutAccountID, modelIdentifier: "claude-sonnet-4-6").id
        let expiredID = SubscriptionModelID(accountID: Self.expiredAccountID, modelIdentifier: "openai/gpt-4o-mini").id
        let lockedID = SubscriptionModelID(accountID: Self.lockedAccountID, modelIdentifier: "k3.2-flash").id

        // Disabled default model of a signed-in account stays in availableModels and defaultModelEntity.
        let disabledDefaultSnapshot = Self.makeSnapshot(defaultModel: disabledID.lowercased())
        let subModels = ShortcutsModelCatalog.availableModels(from: disabledDefaultSnapshot, source: .subscription)
        #expect(subModels.contains { $0.id == disabledID })
        let defaultEntity = try ShortcutsModelCatalog.defaultModelEntity(from: disabledDefaultSnapshot)
        #expect(defaultEntity.id == disabledID)
        #expect(GetDefaultModelIntent.dialogText(for: defaultEntity) == "GPT-5.4 Hidden (ChatGPT (work@example.com))")

        // GetDefaultModelIntent live perform returns the entity with subscription provider label.
        let activeDefaultSnapshot = Self.makeSnapshot(defaultModel: signedInID)
        try await STTest.withSnapshot(activeDefaultSnapshot) {
            let result = try await GetDefaultModelIntent().perform()
            let returned = try #require(result.value)
            #expect(returned.id == signedInID && returned.providerLabel == "ChatGPT (work@example.com)")
            #expect(GetDefaultModelIntent.dialogText(for: returned) == "GPT-5.4 (ChatGPT (work@example.com))")

            // SetConversationModelIntent & CreateNewConversationIntent surface explicit SubscriptionError instead of modelUnavailable.
            await #expect(throws: SubscriptionError.signInRequired(.claude)) {
                _ = try await STTest.make(SetConversationModelIntent()) {
                    $0.model = .init(id: signedOutID, displayName: "Claude Sonnet 4.6", source: .subscription)
                }.perform()
            }
            await #expect(throws: SubscriptionError.signInExpired(.openRouter)) {
                _ = try await STTest.make(SetConversationModelIntent()) {
                    $0.model = .init(id: expiredID, displayName: "GPT-4o Mini", source: .subscription)
                }.perform()
            }
            await #expect(throws: SubscriptionError.deviceLocked) {
                _ = try await STTest.make(SetConversationModelIntent()) {
                    $0.model = .init(id: lockedID, displayName: "K3.2 Flash", source: .subscription)
                }.perform()
            }
            await #expect(throws: SubscriptionError.signInRequired(.claude)) {
                _ = try await STTest.make(CreateNewConversationIntent()) {
                    $0.model = .init(id: signedOutID, displayName: "Claude Sonnet 4.6", source: .subscription)
                    $0.switchToConversation = false
                }.perform()
            }
            await #expect(throws: SubscriptionError.signInExpired(.openRouter)) {
                _ = try await STTest.make(CreateNewConversationIntent()) {
                    $0.model = .init(id: expiredID, displayName: "GPT-4o Mini", source: .subscription)
                    $0.switchToConversation = false
                }.perform()
            }
            await #expect(throws: SubscriptionError.deviceLocked) {
                _ = try await STTest.make(CreateNewConversationIntent()) {
                    $0.model = .init(id: lockedID, displayName: "K3.2 Flash", source: .subscription)
                    $0.switchToConversation = false
                }.perform()
            }
        }
    }

    @Test
    @MainActor
    func `cold-start Shortcut calls wait for real DataAreaMigrationCoordinator launch pipeline before listing or translating`() async throws {
        let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent("fd-shortcut-cold-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let area = LocalDataArea(rootURL: tempRoot, versions: FDConvDataArea.versionProviderFactory())
        let account = ManagedModelFile(
            objectId: "99999999-1111-4111-8111-111111111111",
            provider: SubscriptionProvider.chatGPT.rawValue,
            account: .init(subject: "cold-1", email: "cold@example.com", clientID: "c1"),
            models: [.init(identifier: "gpt-5.4", name: "GPT-5.4", capabilities: [.tool], contextLength: 200_000, isEnabled: true)],
        )
        try SmallFileStore.save(account, in: area)

        let beforePrepare = ConversationManager.prepareDataAreaAtLaunch
        let beforePackageRoot = FDConvSession.packageRoot
        let beforeAccounts = ModelManager.shared.subscriptionAccounts
        let beforeStatus = ModelManager.shared.subscriptionStatus
        defer {
            ConversationManager.prepareDataAreaAtLaunch = beforePrepare
            FDConvSession.packageRoot = beforePackageRoot
            ModelManager.shared.subscriptionAccounts = beforeAccounts
            ModelManager.shared.subscriptionStatus = beforeStatus
        }

        await DataAreaMigrationCoordinator.shared.resetForTesting()
        await SmallFilesCoordinator.shared.deactivate()
        DataAreaRegistry.register(area)
        defer { DataAreaRegistry.unregister(area) }

        FDConvSession.packageRoot = { area.conversationsURL }
        ModelManager.shared.subscriptionAccounts = { SubscriptionAccountStore.shared.accounts.value }
        ModelManager.shared.subscriptionStatus = { _ in nil }
        DataAreaMigrationCoordinator.shared.legacyDatabaseExistsProvider = { false }
        DataAreaMigrationCoordinator.shared.isCloudSyncSupported = { false }
        ConversationManager.prepareDataAreaAtLaunch = {
            // Simulate prepare completing and turning rootState ready well before SmallFilesCoordinator.activate finishes.
            Thread.sleep(forTimeInterval: 0.12)
        }

        DataAreaMigrationCoordinator.shared.startAtLaunch(awaitUserConfirmationOnFirstUpgrade: false)
        #expect(DataAreaMigrationCoordinator.shared.isLaunchPipelineInFlight)
        #expect(!SubscriptionAccountStore.shared.hasLoaded)

        let listed = (try await STTest.make(ListModelsIntent()) { $0.source = .subscription }.perform().value) ?? []
        let expectedID = SubscriptionModelID(accountID: account.objectId, modelIdentifier: "gpt-5.4").id
        #expect(listed.map(\.id) == [expectedID])

        let queried = try await ShortcutsEntities.ModelQuery().entities(for: [expectedID.lowercased()])
        #expect(queried.map(\.id) == [expectedID])

        let translatedModel = OSAllocatedUnfairLock<String?>(initialState: nil)
        var deps = InferenceIntentHandler.Dependencies.live
        deps.streamingInfer = { modelID, _, _, _ in
            translatedModel.withLock { $0 = modelID }
            return makeResponseStream([.text("你好")])
        }
        try await STTest.withDependencies(deps) {
            let result = try await STTest.make(TranslateTextIntent()) {
                $0.model = ShortcutsEntities.ModelEntity(id: expectedID.lowercased(), displayName: "GPT-5.4", source: .subscription)
                $0.text = "Hello"
                $0.targetLanguage = .chineseSimplified
            }.perform().value
            #expect(result == "你好")
            #expect(translatedModel.withLock { $0 } == expectedID)
        }

        await DataAreaMigrationCoordinator.shared.waitForBackgroundMigration()
        await DataAreaMigrationCoordinator.shared.resetForTesting()
        await SmallFilesCoordinator.shared.deactivate()
    }

    @Test
    @MainActor
    func `modelsLoaded aborts immediately on first-upgrade confirmation and propagates task cancellation`() async throws {
        let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent("fd-shortcut-upgrade-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let area = LocalDataArea(rootURL: tempRoot, versions: FDConvDataArea.versionProviderFactory())
        let beforePrepare = ConversationManager.prepareDataAreaAtLaunch
        let beforePackageRoot = FDConvSession.packageRoot
        defer {
            ConversationManager.prepareDataAreaAtLaunch = beforePrepare
            FDConvSession.packageRoot = beforePackageRoot
        }

        await DataAreaMigrationCoordinator.shared.resetForTesting()
        await SmallFilesCoordinator.shared.deactivate()
        DataAreaRegistry.register(area)
        defer { DataAreaRegistry.unregister(area) }

        FDConvSession.packageRoot = { area.conversationsURL }
        DataAreaMigrationCoordinator.shared.legacyDatabaseExistsProvider = { true }
        DataAreaMigrationCoordinator.shared.isCloudSyncSupported = { false }
        ConversationManager.prepareDataAreaAtLaunch = {
            Thread.sleep(forTimeInterval: 0.05)
        }

        // First-upgrade launch pauses on intro confirmation; modelsLoaded must fail fast with appNotReady instead of stalling 10s.
        let startedAt = ContinuousClock.now
        DataAreaMigrationCoordinator.shared.startAtLaunch(awaitUserConfirmationOnFirstUpgrade: true)
        do {
            try await ShortcutEnvironmentGuard.modelsLoaded()
            Issue.record("Expected ShortcutError.appNotReady")
        } catch let error as ShortcutError {
            guard case .appNotReady = error else {
                Issue.record("Expected appNotReady, got \(error)")
                return
            }
        }
        #expect(startedAt.duration(to: ContinuousClock.now) < .seconds(2))

        await DataAreaMigrationCoordinator.shared.resetForTesting()
        await SmallFilesCoordinator.shared.deactivate()

        // Cancelling a waiting caller propagates CancellationError promptly instead of swallowing sleep cancellation.
        ConversationManager.prepareDataAreaAtLaunch = {
            Thread.sleep(forTimeInterval: 0.6)
        }
        SmallFilesCoordinator.shared.startAtLaunch()
        let waiter = Task {
            try await SmallFilesCoordinator.shared.waitForInitialLoad(
                kinds: [.managedModel],
                timeout: .seconds(10),
                checkReady: ShortcutEnvironmentGuard.ensureBootstrapped,
            )
        }
        try await Task.sleep(for: .milliseconds(40))
        let cancelStarted = ContinuousClock.now
        waiter.cancel()
        do {
            try await waiter.value
            Issue.record("Expected CancellationError")
        } catch is CancellationError {
            // Expected
        }
        #expect(cancelStarted.duration(to: ContinuousClock.now) < .seconds(1))

        await SmallFilesCoordinator.shared.deactivate()
    }
}
