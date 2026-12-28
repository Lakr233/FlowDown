@testable import ChatClientKit
import Combine
@preconcurrency @testable import FlowDown
import Foundation
import KWWKAI
@testable import Storage
import Testing

/// `SubscriptionModels` and what `ModelManager` does with one: known by its id everywhere, in no list that is exported,
/// shared or chosen from.
@Suite(.serialized, .globalAppState)
struct SubscriptionRequestModelsTests {
    typealias T = SubscriptionTest

    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    // MARK: Models

    @Test
    func `a model is what its account's file says of it`() throws {
        let account = T.account()
        #expect(SubscriptionModels.models(of: account).map(\.id) == [T.chat])
        #expect(SubscriptionModels.models(of: account, keeping: T.off.lowercased()).map(\.id) == [T.chat, T.off])
        let model = try #require(SubscriptionModels.model(T.chat, in: [account]))
        #expect(model.model_identifier == "gpt-6.1-sol" && model.name == "GPT-6.1 Sol" && model.endpoint == "https://api.openai.com/v1/responses")
        #expect(model.response_format == .responses && model.context == .long_200k && model.capabilities == [.visual, .tool, .developerRole])
        #expect(model.token.isEmpty && model.headers.isEmpty && model.bodyFields.isEmpty && model.model_list_endpoint.isEmpty)
        #expect(model == SubscriptionModels.model(T.chat, in: [account]), "the same one each time, so nothing sees a change")
        #expect(model.modelDisplayName == "GPT-6.1 Sol" && model.modelFullName == "gpt-6.1-sol@ChatGPT" && model.auxiliaryIdentifier == "@ChatGPT")

        #expect(SubscriptionModels.model(T.off, in: [account])?.name == "GPT-6.1 mini", "a conversation may still name a model that is off")
        #expect(SubscriptionModels.model(T.chat.lowercased(), in: [account])?.id == T.chat)
        #expect(SubscriptionModels.model(T.chat, in: []) == nil)
        #expect(SubscriptionModels.model(SubscriptionModelID(accountID: T.accountID, modelIdentifier: "gone").id, in: [account]) == nil)
        for id in ["fdmm.", "fdmm.x", "fdmm..y", UUID().uuidString, ""] { #expect(SubscriptionModels.model(id, in: [account]) == nil) }
        #expect(SubscriptionModels.models(of: T.account(provider: "another")).isEmpty)
    }

    @Test
    func `multiple accounts of the same provider disambiguate modelFullName and resolve provider from account`() throws {
        let first = ManagedModelFile(
            objectId: "AAAAAAAA-1111-4111-8111-111111111111",
            provider: SubscriptionProvider.chatGPT.rawValue,
            account: .init(subject: "sub-1", email: "work@example.com", clientID: "c1"),
            models: [.init(identifier: "gpt-6.1-sol", name: "GPT-6.1 Sol", capabilities: [.tool], contextLength: 200_000)],
        )
        let second = ManagedModelFile(
            objectId: "BBBBBBBB-2222-4222-8222-222222222222",
            provider: SubscriptionProvider.chatGPT.rawValue,
            account: .init(subject: "sub-2", email: "personal@example.com", clientID: "c2"),
            models: [.init(identifier: "gpt-6.1-sol", name: "GPT-6.1 Sol", capabilities: [.tool], contextLength: 200_000)],
        )
        let openCode = ManagedModelFile(
            objectId: "CCCCCCCC-3333-4333-8333-333333333333",
            provider: SubscriptionProvider.openCodeGo.rawValue,
            account: .init(subject: "wrk-1", email: "Studio", clientID: ""),
            models: [.init(identifier: "claude-haiku-5-5", name: "Claude Haiku 5.5", capabilities: [.tool], contextLength: 1_000_000, wireFormat: "chatCompletions")],
        )
        let accounts = [first, second, openCode]
        let firstModel = try #require(SubscriptionModels.model(SubscriptionModelID(accountID: first.objectId, modelIdentifier: "gpt-6.1-sol").id, in: accounts))
        let secondModel = try #require(SubscriptionModels.model(SubscriptionModelID(accountID: second.objectId, modelIdentifier: "gpt-6.1-sol").id, in: accounts))
        let ocModel = try #require(SubscriptionModels.model(SubscriptionModelID(accountID: openCode.objectId, modelIdentifier: "claude-haiku-5-5").id, in: accounts))

        #expect(firstModel.modelFullName == "gpt-6.1-sol@ChatGPT (work@example.com)")
        #expect(secondModel.modelFullName == "gpt-6.1-sol@ChatGPT (personal@example.com)")
        #expect(firstModel.subscriptionProvider == .chatGPT && secondModel.subscriptionProvider == .chatGPT)
        #expect(ocModel.modelFullName == "claude-haiku-5-5@OpenCode Go")
        #expect(ocModel.subscriptionProvider == .openCodeGo && ocModel.response_format == .chatCompletions)
    }

    @Test(arguments: [
        (nil, ModelContextLength.long_200k), (0, .long_200k), (1000, .short_4k), (4000, .short_4k), (128_000, .long_100k), (199_999, .long_100k), (200_000, .long_200k),
        (400_000, .long_200k), (1_050_000, .huge_1m),
    ] as [(Int?, ModelContextLength)])
    func `the context is the longest one FlowDown has that fits`(tokens: Int?, expected: ModelContextLength) {
        #expect(SubscriptionModels.contextLength(tokens) == expected)
    }

    @Test @MainActor
    func `the model manager knows it by its id`() async throws {
        try await T.with { manager in
            #expect(manager.cloudModel(identifier: T.chat)?.id == T.chat && manager.cloudModel(identifier: T.off)?.id == T.off)
            #expect(manager.modelCapabilities(identifier: T.chat) == [.visual, .tool, .developerRole] && manager.modelContextLength(identifier: T.chat) == 400_000)
            #expect(manager.modelName(identifier: T.chat) == "gpt-6.1-sol@ChatGPT" && manager.responseFormat(for: T.chat) == .responses)
            #expect(manager.subscriptionModels().map(\.id) == [T.chat])
            let kwwkModel = try #require(KWWKModelRegistry.model(for: T.chat))
            #expect(KWWKModelRegistry.route(for: T.chat) == .cloud(T.chat) && kwwkModel.provider == "fd.\(T.chat)" && kwwkModel.contextWindow == 400_000)
            #expect(manager.cloudModelSecretStatus(for: T.chat) == .available && !manager.isMissingSecret(forCloudModel: T.chat))
            try manager.ensureCloudModelSecretAvailable(for: T.chat)
        }
        #expect(ModelManager.shared.cloudModel(identifier: T.chat) == nil, "without an account there is none")
    }

    @Test @MainActor
    func `a device that is not signed in says so`() async throws {
        let problem = SubscriptionError.signInRequired(.chatGPT)
        try await T.with(problem: problem) { manager in
            #expect(manager.cloudModel(identifier: T.chat) != nil, "the model is there, only no request can go out")
            #expect(manager.cloudModelSecretStatus(for: T.chat) == .missingOnDevice && manager.isMissingSecret(forCloudModel: T.chat))
            #expect(manager.missingSecretMessage(forCloudModel: T.chat) == problem.errorDescription)
            #expect(throws: problem) { try manager.ensureCloudModelSecretAvailable(for: T.chat) }
        }
    }

    // MARK: Lists

    @Test @MainActor
    func `it is in no list, and nothing writes, exports or copies it as a cloud model`() async throws {
        try await T.with { manager in
            let before = manager.cloudModels.value.map(\.id)
            func expectUnchanged(_ what: Comment) {
                #expect(manager.cloudModels.value.map(\.id) == before, what)
                #expect(manager.cloudModel(identifier: T.chat)?.name == "GPT-6.1 Sol", what)
            }
            let model = try #require(manager.cloudModel(identifier: T.chat))
            #expect(!before.contains(T.chat))
            manager.insertCloudModel(model)
            expectUnchanged("inserted")
            manager.editCloudModel(identifier: T.chat, updatesSecrets: true) { $0.update(\.name, to: "Other") }
            expectUnchanged("edited")
            manager.updateResponseFormat(for: T.chat, to: .chatCompletions)
            expectUnchanged("another format")
            manager.removeCloudModel(identifier: T.chat)
            expectUnchanged("removed")
            #expect(ModelActions.duplicateCloud(identifier: T.chat, insertCopy: true) == nil)
            expectUnchanged("duplicated")
            #expect(throws: (any Error).self) { try manager.exportCloudModelData(identifier: T.chat) }
            var list: [String]?
            manager.fetchModelList(identifier: T.chat) { list = $0 }
            #expect(list == [], "nothing asks a server for the list with an empty token")

            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("subscription-app-group-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            manager.dumpEligibleModelsToAppGroup(into: folder)
            let shared = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            #expect(shared.count == before.count && !shared.contains { $0.lowercased().contains(SubscriptionModelID.prefix) }, "\(shared)")
            for _ in 1 ... 20 { #expect(manager.automaticSelectionCandidate()?.hasPrefix(SubscriptionModelID.prefix) != true) }
        }
    }

    // MARK: Default Model

    @Test @MainActor
    func `the default model stays while its account is there or only not here yet`() async throws {
        typealias ID = ModelManager.ModelIdentifier
        try await T.with { manager in
            ID.defaultModelForConversation = T.chat
            #expect(ID.defaultModelForConversation == T.chat && ID.availableDefaultModel == T.chat)
            ID.defaultModelForConversation = T.off
            #expect(ID.availableDefaultModel == T.off, "turned off in the list, still the one chosen")

            for accounts in [[], [T.account(models: [])], [T.account(provider: "another")]] {
                manager.subscriptionAccounts = { accounts }
                manager.checkDefaultModels()
                #expect(ID.defaultModelForConversation == T.off && ID.availableDefaultModel == "", "kept, and not used meanwhile")
            }
            manager.subscriptionAccounts = { [T.account()] }
            #expect(ID.availableDefaultModel == T.off)

            // The provider offers it no longer.
            manager.subscriptionAccounts = { [T.account(models: [.init(identifier: "gpt-7", name: "", capabilities: [], contextLength: nil)])] }
            manager.checkDefaultModels()
            #expect(ID.defaultModelForConversation == "")
        }
    }

    @Test @MainActor
    func `removing an account takes back the choice of its model and no other`() async throws {
        typealias ID = ModelManager.ModelIdentifier
        try await T.with { manager in
            ID.defaultModelForConversation = T.chat
            manager.clearDefaultModel(ofSubscriptionAccount: UUID().uuidString)
            #expect(ID.defaultModelForConversation == T.chat)
            manager.subscriptionAccounts = { [] }
            manager.clearDefaultModel(ofSubscriptionAccount: T.accountID.lowercased())
            #expect(ID.defaultModelForConversation == "")
            ID.defaultModelForConversation = PrivateCloudComputeCenter.modelIdentifier
            manager.clearDefaultModel(ofSubscriptionAccount: T.accountID)
            #expect(ID.defaultModelForConversation == PrivateCloudComputeCenter.modelIdentifier)
        }
    }

    // MARK: Shortcuts

    @Test @MainActor
    func `Shortcuts lists it and runs it when it is chosen, and never takes it on its own`() async throws {
        typealias ID = ModelManager.ModelIdentifier
        try await T.with { manager in
            ID.defaultModelForConversation = ""
            var snapshot = ShortcutsModelCatalog.Snapshot.live()
            #expect(!ShortcutsModelCatalog.availableModels(from: snapshot, source: .cloud).contains { $0.id == T.chat })
            let entity = try #require(ShortcutsModelCatalog.availableModels(from: snapshot, source: .subscription).first { $0.id == T.chat })
            #expect(entity.displayName == "GPT-6.1 Sol" && entity.source == .subscription && entity.providerLabel == "ChatGPT")
            #expect(entity.matches("GPT-6.1 Sol") && entity.matches("chatgpt") && entity.matches("subscription"))
            #expect(!ShortcutsModelCatalog.isModelAvailable(T.off, in: snapshot) && !ShortcutsModelCatalog.availableModels(from: snapshot, source: .local).contains { $0.id == T.chat })
            #expect(try ShortcutsModelCatalog.resolveModelIdentifier(explicit: entity, in: snapshot) == T.chat)

            (snapshot.cloudModels, snapshot.localModels, snapshot.appleIntelligenceEnabled, snapshot.privateCloudComputeEnabled) = ([], [], false, false)
            #expect(throws: ShortcutError.self) { try ShortcutsModelCatalog.resolveModelIdentifier(explicit: nil, in: snapshot) }
            ID.defaultModelForConversation = T.off
            snapshot = .live()
            #expect(try ShortcutsModelCatalog.resolveModelIdentifier(explicit: nil, in: snapshot) == T.off)
            _ = manager
        }
    }

    // MARK: Request Failures (Kimi Code 2 MB Precedence & Plain-Text Overflow Fallback)

    @Test
    func `Kimi Code 413 and 2097152 payload limits take precedence over generic context overflow, and non-JSON 400 or 413 falls back to UTF-8 text`() {
        let expectedKimiPayloadMessage = SubscriptionError.payloadTooLarge(.kimiCode).errorDescription

        // Kimi Code 413 with context-overflow phrasing must map to payloadTooLarge, not contextOverflow.
        let kimi413Body = Data(#"{"error":{"message":"Request too large: maximum context length 2097152 bytes exceeded","code":"context_length_exceeded"}}"#.utf8)
        let kimi413 = SubscriptionRequestFailure.failure(status: 413, body: kimi413Body, requestID: "req-k413", provider: .kimiCode)
        #expect(kimi413.message == expectedKimiPayloadMessage)
        #expect(!KWWKContextPolicy.isRemoteContextOverflow(failure: kimi413, message: kimi413.message))

        // Kimi Code 400 mentioning 2097152 with context wording also maps to payloadTooLarge.
        let kimi400Body = Data(#"{"error":{"message":"Prompt exceeds maximum context length and 2097152 byte limit"}}"#.utf8)
        let kimi400 = SubscriptionRequestFailure.failure(status: 400, body: kimi400Body, requestID: "req-k400", provider: .kimiCode)
        #expect(kimi400.message == expectedKimiPayloadMessage)
        #expect(!KWWKContextPolicy.isRemoteContextOverflow(failure: kimi400, message: kimi400.message))

        // Kimi Code 400 plain-text non-JSON body mentioning 2097152 also maps to payloadTooLarge.
        let kimi400Plain = SubscriptionRequestFailure.failure(
            status: 400,
            body: Data("  request body exceeds limit 2097152 bytes  \n".utf8),
            requestID: "req-k400p",
            provider: .kimiCode,
        )
        #expect(kimi400Plain.message == expectedKimiPayloadMessage)
        #expect(!KWWKContextPolicy.isRemoteContextOverflow(failure: kimi400Plain, message: kimi400Plain.message))

        // Kimi Code 400 genuine token context overflow (no 2097152) still classifies as contextOverflow.
        let kimiOverflowBody = Data(#"{"error":{"message":"This model's maximum context length is 262144 tokens.","code":"context_length_exceeded"}}"#.utf8)
        let kimiOverflow = SubscriptionRequestFailure.failure(status: 400, body: kimiOverflowBody, requestID: "req-kctx", provider: .kimiCode)
        #expect(kimiOverflow.category == .contextOverflow)
        #expect(KWWKContextPolicy.isRemoteContextOverflow(failure: kimiOverflow, message: kimiOverflow.message))

        // Non-JSON plain-text UTF-8 bodies on 400 and 413 fall back to trimmed text for overflow classification.
        let plain400 = SubscriptionRequestFailure.failure(
            status: 400,
            body: Data("  This model's maximum context length is 8192 tokens.  \n".utf8),
            requestID: "req-p400",
            provider: .openRouter,
        )
        #expect(plain400.category == .contextOverflow)
        #expect(plain400.message == "This model's maximum context length is 8192 tokens.")
        #expect(KWWKContextPolicy.isRemoteContextOverflow(failure: plain400, message: plain400.message))

        let plain413 = SubscriptionRequestFailure.failure(
            status: 413,
            body: Data("\n  context window exceeded: too many tokens  ".utf8),
            requestID: "req-p413",
            provider: .chatGPT,
        )
        #expect(plain413.category == .contextOverflow)
        #expect(plain413.message == "context window exceeded: too many tokens")
        #expect(KWWKContextPolicy.isRemoteContextOverflow(failure: plain413, message: plain413.message))
    }
}
