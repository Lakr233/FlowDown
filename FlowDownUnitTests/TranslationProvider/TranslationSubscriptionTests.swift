@testable import ChatClientKit
@preconcurrency @testable import FlowDown
import Foundation
import KWWKAI
import os
@preconcurrency import Storage
import Testing
import UIKit

private final class RecordingLifecycleProvider: APIProvider, APIProviderSessionLifecycle, @unchecked Sendable {
    let api = "cursor-agent"
    private struct State {
        var recordedOptions: [StreamOptions] = []
        var closedSessions: [String] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let events: [AssistantMessageEvent]
    private let delayBeforeEnd: Duration?

    init(events: [AssistantMessageEvent], delayBeforeEnd: Duration? = nil) {
        self.events = events
        self.delayBeforeEnd = delayBeforeEnd
    }

    var recordedOptions: [StreamOptions] { state.withLock { $0.recordedOptions } }
    var closedSessions: [String] { state.withLock { $0.closedSessions } }

    func stream(model _: KWWKAI.Model, context _: KWWKAI.Context, options: StreamOptions?) -> AssistantMessageStream {
        if let options { state.withLock { $0.recordedOptions.append(options) } }
        let (stream, continuation) = AssistantMessageStream.makeStream()
        let events = events
        let delay = delayBeforeEnd
        Task.detached {
            for event in events {
                if let delay, case .done = event { try? await Task.sleep(for: delay) }
                continuation.push(event)
                switch event {
                case let .done(_, msg), let .error(_, msg):
                    continuation.end(msg)
                    return
                default:
                    break
                }
            }
            continuation.end(KWWKAI.AssistantMessage(content: [], api: "cursor-agent", provider: "cursor", model: "default", stopReason: .stop))
        }
        return stream
    }

    func closeSession(sessionId: String) async {
        state.withLock { $0.closedSessions.append(sessionId) }
    }
}

private final class ReasoningThenErrorService: ChatService, @unchecked Sendable {
    let errorCollector = ErrorCollector.new()
    private let message: String

    init(errorMessage: String) { self.message = errorMessage }

    func streamingChat(body _: ChatRequestBody) async throws -> AnyAsyncSequence<ChatResponseChunk> {
        let collector = errorCollector
        let message = message
        return AnyAsyncSequence(AsyncThrowingStream { continuation in
            Task {
                continuation.yield(.reasoning("Thinking through translation..."))
                await collector.collect(message)
                continuation.finish()
            }
        })
    }
}

@Suite(.serialized)
@MainActor
struct TranslationSubscriptionTests {
    private static func sampleCredential(provider: SubscriptionProvider, tokens: SubscriptionCredential.Tokens? = .init(access: "tok-1", refresh: "ref-1", expiresAt: .now.addingTimeInterval(3600), earliestRefreshAt: nil, scopes: [ChatGPTOAuthClient.planScope])) -> SubscriptionCredential {
        SubscriptionCredential(
            tokens: tokens,
            idToken: nil,
            clientID: "c1",
            subject: "sub",
            savedAt: .now,
            provider: provider.rawValue,
        )
    }

    private static func makeSubOption(
        accountID: String,
        provider: SubscriptionProvider,
        hostLabel: String,
        identifier: String,
        displayName: String,
        capabilities: Set<ModelCapabilities> = [.tool],
        mandatoryReasoning: Bool = false,
        responseFormat: CloudModel.ResponseFormat? = nil,
    ) -> TranslationModelOption {
        .subscription(TranslationSubscriptionModel(
            id: SubscriptionModelID(accountID: accountID, modelIdentifier: identifier).id,
            accountID: accountID,
            provider: provider,
            hostLabel: hostLabel,
            modelIdentifier: identifier,
            displayName: displayName,
            endpoint: provider.endpoint(for: nil, account: nil),
            responseFormat: responseFormat ?? provider.defaultResponseFormat,
            region: nil,
            capabilities: capabilities,
            mandatoryReasoning: mandatoryReasoning,
        ))
    }

    @Test
    func `app group sync writes sanitized fdmm metadata and scanSubscriptionModels filters by live Keychain tokens`() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fd-tp-sync-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let signedInAccount = ManagedModelFile(
            objectId: "AAAAAAAA-1111-4111-8111-111111111111",
            provider: SubscriptionProvider.chatGPT.rawValue,
            account: .init(subject: "s1", email: "alice@example.com", clientID: "c1"),
            models: [
                .init(identifier: "gpt-5.4", name: "GPT-5.4", capabilities: [.tool, .developerRole], contextLength: 200_000, isEnabled: true),
                .init(identifier: "gpt-5.4-off", name: "GPT-5.4 Off", capabilities: [.tool], contextLength: 200_000, isEnabled: false),
            ],
            creation: Date(timeIntervalSince1970: 100),
        )
        let expiredAccount = ManagedModelFile(
            objectId: "BBBBBBBB-2222-4222-8222-222222222222",
            provider: SubscriptionProvider.claude.rawValue,
            account: .init(subject: "s2", email: "bob@example.com", clientID: ""),
            models: [.init(identifier: "claude-sonnet-4-6", name: "Claude Sonnet 4.6", capabilities: [.tool], contextLength: 200_000, isEnabled: true)],
            creation: Date(timeIntervalSince1970: 200),
        )
        let signedOutAccount = ManagedModelFile(
            objectId: "CCCCCCCC-3333-4333-8333-333333333333",
            provider: SubscriptionProvider.openRouter.rawValue,
            account: .init(subject: "s3", email: "carol@example.com", clientID: ""),
            models: [.init(identifier: "openai/gpt-4o-mini", name: "GPT-4o Mini", capabilities: [.tool], contextLength: 128_000, isEnabled: true)],
            creation: Date(timeIntervalSince1970: 300),
        )

        ModelManager.shared.dumpEligibleSubscriptionAccountsToAppGroup(into: dir, accounts: [signedInAccount, expiredAccount, signedOutAccount])

        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        #expect(files.count == 3)
        for file in files {
            let raw = try Data(contentsOf: file)
            #expect(!FilesManagedModelFile.hasCredentialKeys(in: raw))
        }

        let credStore = SubscriptionCredentialMemoryStore()
        try credStore.save(Self.sampleCredential(provider: .chatGPT), for: signedInAccount.objectId)
        try credStore.save(Self.sampleCredential(provider: .claude, tokens: nil), for: expiredAccount.objectId)

        let scanned = scanSubscriptionModels(directory: dir, credentialStore: credStore)
        #expect(scanned.count == 1)
        #expect(scanned[0].id == SubscriptionModelID(accountID: signedInAccount.objectId, modelIdentifier: "gpt-5.4").id)
        #expect(scanned[0].displayName == "GPT-5.4" && scanned[0].hostLabel == "ChatGPT")

        // Ordering: PCC -> Subscriptions -> Cloud
        let cloud = CloudModel(deviceId: "d", objectId: "cloud-1", model_identifier: "deepseek-flash", endpoint: "https://example.com", token: "k", name: "DeepSeek Flash")
        let all = scanTranslationModels(cloudModels: [cloud], subscriptionModels: scanned, privateCloudComputeEnabled: true, privateCloudComputeAvailable: true)
        #expect(all.map(\.id) == [PrivateCloudComputeIdentity.modelIdentifier, scanned[0].id, cloud.id])

        // Removing an account cleans its stale `.fdmm` file from the App Group directory.
        ModelManager.shared.dumpEligibleSubscriptionAccountsToAppGroup(into: dir, accounts: [signedInAccount])
        let afterPrune = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(afterPrune == ["\(signedInAccount.objectId).fdmm"])
    }

    @Test
    func `grouped model menu renders inline and nested submenus without middle dots and restores selection case-insensitively`() throws {
        let suiteName = "fd-tp-menu-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let subA1 = Self.makeSubOption(accountID: "AAAA1111-0000-4000-8000-000000000001", provider: .chatGPT, hostLabel: "ChatGPT", identifier: "gpt-5.4", displayName: "GPT-5.4")
        let subA2 = Self.makeSubOption(accountID: "AAAA1111-0000-4000-8000-000000000001", provider: .chatGPT, hostLabel: "ChatGPT", identifier: "gpt-5.4-mini", displayName: "Shared Name")
        let subB = (1 ... 4).map { idx in
            Self.makeSubOption(accountID: "BBBB2222-0000-4000-8000-000000000002", provider: .claude, hostLabel: "Claude", identifier: "claude-\(idx)", displayName: "Claude \(idx)")
        }
        let cloud = CloudModel(deviceId: "d", objectId: "cloud-1", model_identifier: "shared", endpoint: "https://example.com", token: "k", name: "Shared Name")

        // Store lowercased ID to verify case-insensitive selection persistence.
        defaults.set(subA2.id.lowercased(), forKey: TranslationProviderViewController.selectedModelKey)

        let controller = TranslationProviderViewController(
            inputText: "Hello",
            availableModels: [.privateCloudCompute, subA1, subA2] + subB + [.cloud(cloud)],
            serviceFactory: { _ in ReasoningThenErrorService(errorMessage: "noop") },
            defaults: defaults,
        )
        _ = controller.view

        #expect(controller.selectedModel?.id == subA2.id)
        let caption = controller.captionLabel.text ?? ""
        #expect(caption.contains("Shared Name (ChatGPT)"))
        #expect(!caption.contains("·") && !caption.contains("•"))

        let elements = controller.buildModelMenuElements()
        let menus = elements.compactMap { $0 as? UIMenu }
        #expect(menus.count == 4)
        #expect(menus[0].options.contains(.displayInline)) // PCC
        #expect(menus[1].title == "ChatGPT" && menus[1].options.contains(.displayInline)) // < 4 models -> inline
        #expect(menus[2].title == "Claude" && !menus[2].options.contains(.displayInline)) // >= 4 models -> submenu
        #expect(menus[3].title == String(localized: "Cloud Models") && menus[3].options.contains(.displayInline))

        let chatGPTActions = menus[1].children.compactMap { $0 as? UIAction }
        #expect(chatGPTActions.first { $0.title == "Shared Name" }?.state == .on)

        func collectTitles(_ items: [UIMenuElement]) -> [String] {
            items.flatMap { element -> [String] in
                if let menu = element as? UIMenu { return [menu.title] + collectTitles(menu.children) }
                if let action = element as? UIAction { return [action.title, action.subtitle ?? ""] }
                return []
            }
        }
        for text in collectTitles(elements) {
            #expect(!text.contains("·") && !text.contains("•"))
        }

        // Empty state uses updated localization without middle dots.
        let emptyController = TranslationProviderViewController(inputText: "Hello", availableModels: [], defaults: defaults)
        _ = emptyController.view
        let emptyText = emptyController.emptyStateLabel.text ?? ""
        #expect(emptyText == String(localized: "No models available for translation. Add a model, sign in to a subscription, or enable Private Cloud Compute in FlowDown."))
        #expect(!emptyText.contains("·") && !emptyText.contains("•"))
    }

    @Test
    func `ChatGPT subscription structured translation streams namespaced flowdown output_translation chunks`() async throws {
        let argsPart1 = #"{"segments":[{"input":"Hello","translated":"你好"}"#
        let argsPart2 = #",{"input":"World","translated":"世界"}]}"#
        let fullArgs = argsPart1 + argsPart2
        let callItem: [String: Any] = [
            "type": "function_call",
            "id": "fc_trans_1",
            "call_id": "call_trans_1",
            "namespace": SubscriptionRequestRewrite.namespace,
            "name": TranslationProviderModel.outputTranslationToolName,
            "arguments": fullArgs,
            "status": "completed",
        ]
        var begunItem = callItem
        begunItem["arguments"] = ""
        let sseEvents: [String] = [
            SubscriptionEvents.event("response.created", ["response": ["id": "resp_t1", "status": "in_progress", "output": [Any]()]]),
            SubscriptionEvents.event("response.output_item.added", ["output_index": 0, "item": begunItem]),
            SubscriptionEvents.event("response.function_call_arguments.delta", ["item_id": "fc_trans_1", "output_index": 0, "delta": argsPart1]),
            SubscriptionEvents.event("response.function_call_arguments.delta", ["item_id": "fc_trans_1", "output_index": 0, "delta": argsPart2]),
            SubscriptionEvents.event("response.function_call_arguments.done", ["item_id": "fc_trans_1", "output_index": 0, "arguments": fullArgs]),
            SubscriptionEvents.event("response.output_item.done", ["output_index": 0, "item": callItem]),
            SubscriptionEvents.event("response.completed", ["response": ["id": "resp_t1", "status": "completed", "output": [callItem]]]),
        ]
        let server = SubscriptionServer([.events(sseEvents)])
        let tokens = FakeSubscriptionTokens()
        let option = Self.makeSubOption(
            accountID: SubscriptionTest.accountID,
            provider: .chatGPT,
            hostLabel: "ChatGPT",
            identifier: "gpt-6.1-sol",
            displayName: "GPT-6.1 Sol",
            capabilities: [.tool, .developerRole],
        )

        let viewModel = TranslationProviderModel(subscriptionTokens: tokens, httpClient: server, structuredTranslationProvider: { true })
        viewModel.translate(inputText: "Hello\nWorld", model: option, language: "Chinese", structured: true)
        await viewModel.waitForCurrentTranslation()

        #expect(viewModel.translationError == nil)
        #expect(viewModel.activeModeIsStructured)
        #expect(viewModel.translationSegmentedResult.map(\.input) == ["Hello", "World"])
        #expect(viewModel.translationSegmentedResult.map(\.translated) == ["你好", "世界"])
        #expect(server.requests.count == 1)
        let reqBody = try #require(server.requests.first?.body)
        let tools = try #require(reqBody["tools"] as? [[String: Any]])
        #expect(tools.first?["type"] as? String == "namespace" && tools.first?["name"] as? String == "flowdown")
        #expect(reqBody["tool_choice"] as? String == "required")
    }

    @Test
    func `KWWKChatServiceAdapter forwards toolChoice, streams incremental tool deltas, and closes stateful session once`() async throws {
        let model = KWWKAI.Model(id: "default", name: "Default", api: "cursor-agent", provider: "cursor")
        let part1 = #"{"segments":[{"input":"One","translated":"一"}"#
        let part2 = #",{"input":"Two","translated":"二"}]}"#
        let full = part1 + part2
        let call = KWWKAI.ToolCall(id: "tc-1", name: TranslationProviderModel.outputTranslationToolName, arguments: .object([:]), unparsedArguments: full)
        let partialMsg = KWWKAI.AssistantMessage(content: [.toolCall(KWWKAI.ToolCall(id: "tc-1", name: TranslationProviderModel.outputTranslationToolName, arguments: .object([:])))], api: model.api, provider: model.provider, model: model.id, stopReason: .toolUse)
        let finalMsg = KWWKAI.AssistantMessage(content: [.toolCall(call)], api: model.api, provider: model.provider, model: model.id, stopReason: .toolUse)

        let lifecycleProvider = RecordingLifecycleProvider(events: [
            .toolCallStart(contentIndex: 0, partial: partialMsg),
            .toolCallDelta(contentIndex: 0, delta: part1, partial: partialMsg),
            .toolCallDelta(contentIndex: 0, delta: part2, partial: partialMsg),
            .toolCallEnd(contentIndex: 0, toolCall: call, partial: finalMsg),
            .done(reason: .toolUse, message: finalMsg),
        ])

        let streamedEvents = OSAllocatedUnfairLock(initialState: [ToolCallStreamEvent]())
        let adapter = KWWKChatServiceAdapter(
            model: model,
            provider: lifecycleProvider,
            sessionID: "sess-cursor-1",
            targetToolName: TranslationProviderModel.outputTranslationToolName,
            onToolCallEvents: { events in
                streamedEvents.withLock { $0.append(contentsOf: events) }
            },
        )
        let body = ChatRequestBody(
            model: "default",
            messages: [.user(content: .text("One\nTwo"))],
            stream: true,
            tools: [TranslationProviderModel.outputTranslationTool],
            toolChoice: .function(name: TranslationProviderModel.outputTranslationToolName),
        )

        var receivedCalls: [ToolRequest] = []
        for try await chunk in try await adapter.streamingChat(body: body) {
            if case let .tool(req) = chunk { receivedCalls.append(req) }
        }

        #expect(lifecycleProvider.recordedOptions.first?.toolChoice == .tool(name: TranslationProviderModel.outputTranslationToolName))
        #expect(lifecycleProvider.closedSessions == ["sess-cursor-1"])
        #expect(receivedCalls.count == 1 && receivedCalls[0].name == TranslationProviderModel.outputTranslationToolName)

        let captured = streamedEvents.withLock { $0 }
        let deltaCount = captured.filter {
            if case .delta = $0.payload { return true }
            return false
        }.count
        #expect(deltaCount == 2)

        // Verify closeSession is also called once on error.
        let errorMsg = KWWKAI.AssistantMessage(content: [], api: model.api, provider: model.provider, model: model.id, stopReason: .error, errorMessage: "boom")
        let failingProvider = RecordingLifecycleProvider(events: [.error(reason: .error, error: errorMsg)])
        let failingAdapter = KWWKChatServiceAdapter(model: model, provider: failingProvider, sessionID: "sess-cursor-err")
        do {
            for try await _ in try await failingAdapter.streamingChat(body: body) {}
            Issue.record("Expected error from failing adapter")
        } catch {
            // Expected
        }
        #expect(failingProvider.closedSessions == ["sess-cursor-err"])

        // Verify closeSession is also called once when the consumer cancels mid-stream.
        let slowProvider = RecordingLifecycleProvider(
            events: [
                .toolCallStart(contentIndex: 0, partial: partialMsg),
                .done(reason: .stop, message: finalMsg),
            ],
            delayBeforeEnd: .seconds(5),
        )
        let cancellingAdapter = KWWKChatServiceAdapter(model: model, provider: slowProvider, sessionID: "sess-cursor-cancel")
        let cancelTask = Task {
            for try await _ in try await cancellingAdapter.streamingChat(body: body) {}
        }
        try await Task.sleep(for: .milliseconds(50))
        cancelTask.cancel()
        _ = await cancelTask.result
        try await Task.sleep(for: .milliseconds(50))
        #expect(slowProvider.closedSessions == ["sess-cursor-cancel"])
    }

    @Test
    func `mandatory reasoning and Kimi Code omit forced toolChoice and plain mode surfaces errors after reasoning`() async throws {
        let kimiOption = Self.makeSubOption(
            accountID: SubscriptionTest.accountID,
            provider: .kimiCode,
            hostLabel: "Kimi Code",
            identifier: "k3.2-flash",
            displayName: "K3.2 Flash",
            capabilities: [.tool, .preservedThinking],
            mandatoryReasoning: true,
        )
        let viewModel = TranslationProviderModel(serviceFactory: { _ in ReasoningThenErrorService(errorMessage: "Quota exceeded") })
        let structuredBody = viewModel.makeRequestBody(inputText: "Hello", model: kimiOption, language: "Japanese", useStructured: true)
        #expect(structuredBody.tools?.count == 1)
        #expect(structuredBody.toolChoice == nil)

        // Plain mode with reasoning chunks + collected error must surface error rather than showing empty content.
        viewModel.translate(inputText: "Hello", model: kimiOption, language: "Japanese", structured: false)
        await viewModel.waitForCurrentTranslation()
        #expect(viewModel.translationPlainResult.isEmpty)
        #expect(viewModel.translationError?.localizedDescription == "Quota exceeded")
    }

    @Test
    func `deviceLocked preserves selected subscription model, shows unlock prompt, and hostLabel disambiguates only signed-in accounts`() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fd-tp-locked-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let signedInChatGPT = ManagedModelFile(
            objectId: "DDDDDDDD-1111-4111-8111-111111111111",
            provider: SubscriptionProvider.chatGPT.rawValue,
            account: .init(subject: "s1", email: "signedin@example.com", clientID: "c1"),
            models: [.init(identifier: "gpt-5.4", name: "GPT-5.4", capabilities: [.tool], contextLength: 200_000, isEnabled: true)],
            creation: Date(timeIntervalSince1970: 100),
        )
        let signedOutChatGPT = ManagedModelFile(
            objectId: "EEEEEEEE-2222-4222-8222-222222222222",
            provider: SubscriptionProvider.chatGPT.rawValue,
            account: .init(subject: "s2", email: "signedout@example.com", clientID: "c2"),
            models: [.init(identifier: "gpt-5.4", name: "GPT-5.4", capabilities: [.tool], contextLength: 200_000, isEnabled: true)],
            creation: Date(timeIntervalSince1970: 200),
        )
        ModelManager.shared.dumpEligibleSubscriptionAccountsToAppGroup(into: dir, accounts: [signedInChatGPT, signedOutChatGPT])

        // Only one ChatGPT account is signed in -> hostLabel must stay "ChatGPT" without email disambiguation.
        let credStore = SubscriptionCredentialMemoryStore()
        try credStore.save(Self.sampleCredential(provider: .chatGPT), for: signedInChatGPT.objectId)
        let unlockedScan = scanSubscriptionModelsWithStatus(directory: dir, credentialStore: credStore)
        #expect(!unlockedScan.hasLockedCredentials)
        #expect(unlockedScan.models.count == 1)
        #expect(unlockedScan.models[0].hostLabel == "ChatGPT")

        // When Keychain returns deviceLocked, status reports hasLockedCredentials == true instead of silently dropping it.
        credStore.readError = .deviceLocked
        let lockedScan = scanSubscriptionModelsWithStatus(directory: dir, credentialStore: credStore)
        #expect(lockedScan.hasLockedCredentials)
        #expect(lockedScan.models.isEmpty)

        // Controller with previously selected subscription + available fallback cloud model must NOT overwrite selectedModelKey.
        let suiteName = "fd-tp-locked-ui-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let subID = SubscriptionModelID(accountID: signedInChatGPT.objectId, modelIdentifier: "gpt-5.4").id
        defaults.set(subID, forKey: TranslationProviderViewController.selectedModelKey)
        let cloud = CloudModel(deviceId: "d", objectId: "cloud-fallback", model_identifier: "deepseek-flash", endpoint: "https://example.com", token: "k", name: "DeepSeek Flash")

        let controller = TranslationProviderViewController(
            inputText: "Hello",
            availableModels: [.cloud(cloud)],
            hasLockedSubscriptionCredentials: true,
            serviceFactory: { _ in ReasoningThenErrorService(errorMessage: "should not run") },
            defaults: defaults,
        )
        _ = controller.view

        #expect(defaults.string(forKey: TranslationProviderViewController.selectedModelKey) == subID)
        #expect(controller.selectedModel == nil)
        #expect(!controller.canTranslate)
        #expect(!controller.emptyStateLabel.isHidden)
        #expect(controller.emptyStateLabel.text == SubscriptionError.deviceLocked.errorDescription)
        #expect(controller.modelMenuButton.isEnabled)
        #expect(!controller.retryButton.isEnabled)
        #expect(!controller.copyButton.isEnabled)

        // Empty available models while locked also shows the unlock prompt instead of generic no-models copy.
        let emptyLockedSuite = "fd-tp-locked-empty-\(UUID().uuidString)"
        let emptyLockedDefaults = UserDefaults(suiteName: emptyLockedSuite)!
        defer { emptyLockedDefaults.removePersistentDomain(forName: emptyLockedSuite) }
        let emptyLocked = TranslationProviderViewController(
            inputText: "Hello",
            availableModels: [],
            hasLockedSubscriptionCredentials: true,
            defaults: emptyLockedDefaults,
        )
        _ = emptyLocked.view
        #expect(emptyLocked.emptyStateLabel.text == SubscriptionError.deviceLocked.errorDescription)
        #expect(!emptyLocked.modelMenuButton.isEnabled)

        // User manually picking the cloud model from the menu switches cleanly and persists the new choice.
        controller.selectModel(.cloud(cloud))
        #expect(defaults.string(forKey: TranslationProviderViewController.selectedModelKey) == cloud.id)
        #expect(controller.selectedModel == .cloud(cloud))
        #expect(controller.canTranslate)
    }

    @Test
    func `KWWKChatServiceAdapter matches namespaced tool names, falls back from blank unparsedArguments, and maps aborted to CancellationError`() async throws {
        let model = KWWKAI.Model(id: "default", name: "Default", api: "cursor-agent", provider: "cursor")
        let parsedArgs: JSONValue = .object([
            "segments": .array([
                .object(["input": .string("Hi"), "translated": .string("你好")]),
            ]),
        ])
        let namespacedName = "flowdown.\(TranslationProviderModel.outputTranslationToolName)"
        let call = KWWKAI.ToolCall(id: "tc-ns", name: namespacedName, arguments: parsedArgs, unparsedArguments: "   ")
        let partialMsg = KWWKAI.AssistantMessage(
            content: [.toolCall(KWWKAI.ToolCall(id: "tc-ns", name: namespacedName, arguments: .object([:])))],
            api: model.api, provider: model.provider, model: model.id, stopReason: .toolUse,
        )
        let finalMsg = KWWKAI.AssistantMessage(
            content: [.toolCall(call)],
            api: model.api, provider: model.provider, model: model.id, stopReason: .toolUse,
        )

        let streamedEvents = OSAllocatedUnfairLock(initialState: [ToolCallStreamEvent]())
        let provider = RecordingLifecycleProvider(events: [
            .toolCallStart(contentIndex: 0, partial: partialMsg),
            .toolCallEnd(contentIndex: 0, toolCall: call, partial: finalMsg),
            .done(reason: .toolUse, message: finalMsg),
        ])
        let adapter = KWWKChatServiceAdapter(
            model: model,
            provider: provider,
            targetToolName: TranslationProviderModel.outputTranslationToolName,
            onToolCallEvents: { events in streamedEvents.withLock { $0.append(contentsOf: events) } },
        )
        let body = ChatRequestBody(
            model: "default",
            messages: [.user(content: .text("Hi"))],
            stream: true,
            tools: [TranslationProviderModel.outputTranslationTool],
            toolChoice: .function(name: TranslationProviderModel.outputTranslationToolName),
        )

        var receivedCalls: [ToolRequest] = []
        for try await chunk in try await adapter.streamingChat(body: body) {
            if case let .tool(req) = chunk { receivedCalls.append(req) }
        }
        #expect(receivedCalls.count == 1)
        #expect(receivedCalls[0].args.contains("\"translated\":\"你好\""))
        let captured = streamedEvents.withLock { $0 }
        let completedPayloads: [String] = captured.compactMap {
            if case let .completed(json) = $0.payload { return json }
            return nil
        }
        #expect(completedPayloads.count == 1 && completedPayloads[0].contains("\"translated\":\"你好\""))

        // `.error(reason: .aborted, ...)` throws CancellationError without recording into errorCollector.
        let abortedMsg = KWWKAI.AssistantMessage(content: [], api: model.api, provider: model.provider, model: model.id, stopReason: .aborted, errorMessage: "Request aborted")
        let abortedProvider = RecordingLifecycleProvider(events: [.error(reason: .aborted, error: abortedMsg)])
        let abortedAdapter = KWWKChatServiceAdapter(model: model, provider: abortedProvider)
        do {
            for try await _ in try await abortedAdapter.streamingChat(body: body) {}
            Issue.record("Expected CancellationError")
        } catch is CancellationError {
            // Expected
        }
        #expect(await abortedAdapter.errorCollector.getError() == nil)
    }
}
