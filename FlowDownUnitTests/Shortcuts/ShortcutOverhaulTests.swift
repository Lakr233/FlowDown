import AppIntents
import ChatClientKit
@testable import FlowDown
import Foundation
import Storage
import Testing
import UniformTypeIdentifiers

@Suite(.serialized)
struct ShortcutOverhaulTests {
    // MARK: - Legacy Compatibility Red Lines

    @Test
    func `all 20 legacy intent types and app shortcuts 10 slots remain intact`() {
        // Verify the 10 AppShortcuts slots are unchanged in count.
        #expect(Shortcuts.appShortcuts.count == 10)

        // Verify all 21 TranslationLanguage cases and raw values are unchanged.
        #expect(TranslationLanguage.allCases.count == 21)
        #expect(TranslationLanguage.chineseSimplified.rawValue == "简体中文")
        #expect(TranslationLanguage.chineseTraditional.rawValue == "繁體中文")
        #expect(TranslationLanguage.englishUS.rawValue == "English (US)")
        #expect(TranslationLanguage.japanese.rawValue == "日本語")

        // Verify all 20 legacy AppIntent struct names and existing parameters remain instantiable.
        _ = GenerateResponseIntent()
        _ = SetConversationModelIntent()
        _ = GenerateNewConversationLinkIntent()
        _ = ClassifyContentIntent()
        _ = SearchConversationsIntent()
        _ = CreateNewConversationIntent()
        _ = FillConversationMessageIntent()
        _ = ShowConversationIntent()
        _ = ShowAndSendConversationIntent()
        _ = TranslateTextIntent()
        _ = OpenAppIntent()
        _ = GetLatestConversationDetailsIntent()
        _ = SummarizeTextIntent()
        _ = SummarizeTextUsingListIntent()
        _ = ImproveWritingMoreProfessionalIntent()
        _ = ImproveWritingMoreFriendlyIntent()
        _ = ImproveWritingMoreConciseIntent()
        if #available(iOS 18.0, macCatalyst 18.0, *) {
            _ = GenerateChatResponseWithImagesIntent()
            _ = ClassifyContentWithImageIntent()
            _ = TranscribeAudioIntent()
        }
    }

    // MARK: - Utility Prompt Isolation & Conversational Precedence

    @Test
    @MainActor
    func `all text utility intents isolate prompts from user chat prompts`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()

        var preparePromptCalls = 0
        var capturedMessages: [[ChatRequestBody.Message]] = []

        try await withShortcutDependencies(
            makeDependencies(
                capabilities: [.tool],
                appPrompt: "LEAKED_CHAT_PERSONA",
                onPreparePrompt: { preparePromptCalls += 1 },
                onStream: { _, messages, tools, _ in
                    capturedMessages.append(messages)
                    if let tool = tools?.first, case let .function(name, _, _, _) = tool {
                        let call = try JSONDecoder().decode(
                            ToolRequest.self,
                            from: Data(#"{"id":"call-1","name":"\#(name)","args":"{\"label\":\"Work\"}"}"#.utf8),
                        )
                        return makeResponseStream([.tool(call)])
                    }
                    return makeResponseStream([.text("Clean output")])
                },
            ),
        ) {
            let summarizeList = SummarizeTextUsingListIntent()
            summarizeList.text = "Bullet source"
            _ = try await summarizeList.perform()

            let pro = ImproveWritingMoreProfessionalIntent()
            pro.text = "make this pro"
            _ = try await pro.perform()

            let friendly = ImproveWritingMoreFriendlyIntent()
            friendly.text = "make this friendly"
            _ = try await friendly.perform()

            let concise = ImproveWritingMoreConciseIntent()
            concise.text = "make this short"
            _ = try await concise.perform()

            let classify = ClassifyContentIntent()
            classify.content = "Quarterly earnings report"
            classify.candidateA = "Work"
            classify.candidateB = "Personal"
            let classifyResult = try await classify.perform()
            #expect(classifyResult.value == "Work")
        }

        #expect(preparePromptCalls == 0)
        #expect(capturedMessages.count == 5)
        for messages in capturedMessages {
            let system = combinedSystemText(in: messages)
            #expect(!system.isEmpty)
            #expect(!system.contains("LEAKED_CHAT_PERSONA"))
        }
    }

    @Test
    @MainActor
    func `conversational prompt precedence prefers custom system prompt over template and app default`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()

        let inheritingTemplate = ChatTemplate(
            id: UUID(),
            name: "Inheriting",
            prompt: "TEMPLATE_INHERIT_PROMPT",
            inheritApplicationPrompt: true,
        )
        let standaloneTemplate = ChatTemplate(
            id: UUID(),
            name: "Standalone",
            prompt: "TEMPLATE_STANDALONE_PROMPT",
            inheritApplicationPrompt: false,
        )

        let lookup: (ChatTemplate.ID) -> ChatTemplate? = { id in
            if id == inheritingTemplate.id { return inheritingTemplate }
            if id == standaloneTemplate.id { return standaloneTemplate }
            return nil
        }

        // Custom prompt beats template and app default.
        let customMode = try InferenceIntentHandler.resolveConversationalPromptMode(
            customSystemPrompt: "CUSTOM_SYSTEM_PROMPT",
            templateEntity: .init(template: inheritingTemplate),
            templateLookup: lookup,
        )
        #expect(customMode == .isolated("CUSTOM_SYSTEM_PROMPT"))

        // Inheriting template combines app default + template prompt.
        let inheritMode = try InferenceIntentHandler.resolveConversationalPromptMode(
            customSystemPrompt: "   ",
            templateEntity: .init(template: inheritingTemplate),
            templateLookup: lookup,
        )
        #expect(inheritMode == .template(prompt: "TEMPLATE_INHERIT_PROMPT", inheritApplicationPrompt: true))

        // Standalone template does not inherit app default.
        let standaloneMode = try InferenceIntentHandler.resolveConversationalPromptMode(
            customSystemPrompt: nil,
            templateEntity: .init(template: standaloneTemplate),
            templateLookup: lookup,
        )
        #expect(standaloneMode == .template(prompt: "TEMPLATE_STANDALONE_PROMPT", inheritApplicationPrompt: false))

        // Missing template throws templateUnavailable.
        #expect(throws: ShortcutError.self) {
            _ = try InferenceIntentHandler.resolveConversationalPromptMode(
                customSystemPrompt: nil,
                templateEntity: .init(id: UUID(), name: "Deleted"),
                templateLookup: lookup,
            )
        }

        // Verify actual request messages built for each mode.
        var captured: [[ChatRequestBody.Message]] = []
        let deps = makeDependencies(
            capabilities: [],
            appPrompt: "APP_DEFAULT_PROMPT",
            onStream: { _, messages, _, _ in
                captured.append(messages)
                return makeResponseStream([.text("OK")])
            },
        )

        _ = try await InferenceIntentHandler.execute(
            model: nil,
            message: "Hi",
            images: [],
            audio: nil,
            options: .init(allowsImages: false, systemPromptMode: inheritMode),
            dependencies: deps,
        )
        _ = try await InferenceIntentHandler.execute(
            model: nil,
            message: "Hi",
            images: [],
            audio: nil,
            options: .init(allowsImages: false, systemPromptMode: standaloneMode),
            dependencies: deps,
        )
        _ = try await InferenceIntentHandler.execute(
            model: nil,
            message: "Hi",
            images: [],
            audio: nil,
            options: .init(allowsImages: false, systemPromptMode: customMode),
            dependencies: deps,
        )

        #expect(combinedSystemText(in: captured[0]).contains("APP_DEFAULT_PROMPT"))
        #expect(combinedSystemText(in: captured[0]).contains("TEMPLATE_INHERIT_PROMPT"))
        #expect(!combinedSystemText(in: captured[1]).contains("APP_DEFAULT_PROMPT"))
        #expect(combinedSystemText(in: captured[1]).contains("TEMPLATE_STANDALONE_PROMPT"))
        #expect(combinedSystemText(in: captured[2]) == "CUSTOM_SYSTEM_PROMPT")
    }

    // MARK: - Model Catalog, PCC, Filtering, and Stale Model Validation

    @Test
    @MainActor
    func `model catalog includes PCC respects switches filters empty identifiers and validates stale models`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()

        let validCloud = CloudModel(
            deviceId: "test",
            objectId: "cloud-1",
            model_identifier: "gpt-4o-mini",
            endpoint: "https://example.com/v1/chat/completions",
            token: "tok",
            name: "Fast Cloud",
        )
        let blankCloud = CloudModel(
            deviceId: "test",
            objectId: "cloud-blank",
            model_identifier: "",
            endpoint: "https://example.com",
            token: "",
            name: "Incomplete",
        )
        let validLocal = LocalModel(
            id: "local-1",
            model_identifier: "mlx-qwen-mini",
            downloaded: Date(),
            size: 1024,
            capabilities: [],
        )

        let snapshot = ShortcutsModelCatalog.Snapshot(
            localModels: [validLocal],
            cloudModels: [validCloud, blankCloud],
            defaultModelForConversation: "cloud-1",
            appleIntelligenceEnabled: true,
            isOnDeviceAppleIntelligenceAvailable: true,
            onDeviceAppleIntelligenceIdentifier: "apple-on-device",
            onDeviceAppleIntelligenceDisplayName: "Apple Intelligence",
            privateCloudComputeEnabled: true,
            isPrivateCloudComputeAvailable: true,
            modelNameResolver: { id in
                switch id {
                case "cloud-1": "Fast Cloud"
                case "local-1": "mlx-qwen-mini"
                default: id
                }
            },
        )

        let all = ShortcutsModelCatalog.availableModels(from: snapshot, source: .all)
        let allIDs = Set(all.map(\.id))
        #expect(allIDs == ["cloud-1", "local-1", "apple-on-device", PrivateCloudComputeCenter.modelIdentifier])
        #expect(!allIDs.contains("cloud-blank"))

        let appleOnly = ShortcutsModelCatalog.availableModels(from: snapshot, source: .appleIntelligence)
        #expect(Set(appleOnly.map(\.id)) == ["apple-on-device", PrivateCloudComputeCenter.modelIdentifier])

        let localOnly = ShortcutsModelCatalog.availableModels(from: snapshot, source: .local)
        #expect(localOnly.map(\.id) == ["local-1"])

        let cloudOnly = ShortcutsModelCatalog.availableModels(from: snapshot, source: .cloud)
        #expect(cloudOnly.map(\.id) == ["cloud-1"])

        // Explicit stale model throws modelUnavailable.
        #expect(throws: ShortcutError.self) {
            _ = try ShortcutsModelCatalog.resolveModelIdentifier(
                explicit: .init(id: "deleted-model-id", displayName: "Deleted", source: .cloud),
                in: snapshot,
            )
        }

        // PCC fallback when no cloud, local, or on-device AI model is enabled/available.
        let pccOnlySnapshot = ShortcutsModelCatalog.Snapshot(
            localModels: [],
            cloudModels: [],
            defaultModelForConversation: "",
            appleIntelligenceEnabled: false,
            isOnDeviceAppleIntelligenceAvailable: true,
            onDeviceAppleIntelligenceIdentifier: "apple-on-device",
            onDeviceAppleIntelligenceDisplayName: "Apple Intelligence",
            privateCloudComputeEnabled: true,
            isPrivateCloudComputeAvailable: true,
            modelNameResolver: { $0 },
        )
        let resolvedFallback = try ShortcutsModelCatalog.resolveModelIdentifier(explicit: nil, in: pccOnlySnapshot)
        #expect(resolvedFallback == PrivateCloudComputeCenter.modelIdentifier)

        // Default model lookup returns entity or throws when unset/stale.
        let defaultEntity = try ShortcutsModelCatalog.defaultModelEntity(from: snapshot)
        #expect(defaultEntity.id == "cloud-1")

        #expect(throws: ShortcutError.self) {
            _ = try ShortcutsModelCatalog.defaultModelEntity(from: pccOnlySnapshot)
        }
    }

    @Test
    @MainActor
    func `list models and get default model intents return filtered entities`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()

        let validCloud = CloudModel(
            deviceId: "test",
            objectId: "cloud-intent-test",
            model_identifier: "fast-model",
            endpoint: "https://example.com",
            token: "t",
            name: "Cloud Intent",
        )
        let snapshot = ShortcutsModelCatalog.Snapshot(
            localModels: [],
            cloudModels: [validCloud],
            defaultModelForConversation: "cloud-intent-test",
            appleIntelligenceEnabled: false,
            isOnDeviceAppleIntelligenceAvailable: false,
            onDeviceAppleIntelligenceIdentifier: nil,
            onDeviceAppleIntelligenceDisplayName: nil,
            privateCloudComputeEnabled: true,
            isPrivateCloudComputeAvailable: true,
            modelNameResolver: { $0 == "cloud-intent-test" ? "Cloud Intent" : $0 },
        )

        let originalProvider = ShortcutsModelCatalog.snapshotProvider
        ShortcutsModelCatalog.snapshotProvider = { snapshot }
        defer { ShortcutsModelCatalog.snapshotProvider = originalProvider }

        let listAll = ListModelsIntent()
        listAll.source = .all
        let allResult = try await listAll.perform()
        #expect(Set((allResult.value ?? []).map(\.id)) == ["cloud-intent-test", PrivateCloudComputeCenter.modelIdentifier])

        let listApple = ListModelsIntent()
        listApple.source = .appleIntelligence
        let appleResult = try await listApple.perform()
        #expect((appleResult.value ?? []).map(\.id) == [PrivateCloudComputeCenter.modelIdentifier])

        let getDefault = GetDefaultModelIntent()
        let defaultResult = try await getDefault.perform()
        #expect(defaultResult.value?.id == "cloud-intent-test")

        let setStale = SetConversationModelIntent()
        setStale.model = .init(id: "nonexistent-model", displayName: "Gone", source: .cloud)
        await #expect(throws: ShortcutError.self) {
            _ = try await setStale.perform()
        }
    }

    // MARK: - Bug Fixes (Reasoning-Only Persistence, PCC Errors, Show/Send, Fill Flush, Title Search)

    @Test
    @MainActor
    func `reasoning-only response returns reasoning without duplicating it into persisted document`() async throws {
        var persistedDoc: String?
        var persistedReasoning: String?

        var deps = InferenceIntentHandler.Dependencies.live
        deps.resolveModelIdentifier = { _ in "reasoner" }
        deps.modelCapabilities = { _ in [] }
        deps.preparePrompt = { "" }
        deps.streamingInfer = { _, _, _, _ in
            makeResponseStream([.reasoning("Deep chain of thought")])
        }
        deps.persistConversation = { _, _, _, doc, reasoning, _, _ in
            persistedDoc = doc
            persistedReasoning = reasoning
        }

        let returned = try await InferenceIntentHandler.execute(
            model: nil,
            message: "Solve this",
            image: nil,
            audio: nil,
            options: .init(allowsImages: false, saveToConversation: true),
            dependencies: deps,
        )

        #expect(returned == "Deep chain of thought")
        #expect(persistedReasoning == "Deep chain of thought")
        #expect(persistedDoc != persistedReasoning)
        #expect(persistedDoc == String(localized: "Thinking finished without output any content."))
    }

    @Test
    @MainActor
    func `inference handler maps PCC errors via PrivateCloudComputeCenter failureText`() async throws {
        var deps = InferenceIntentHandler.Dependencies.live
        deps.resolveModelIdentifier = { _ in PrivateCloudComputeCenter.modelIdentifier }
        deps.modelCapabilities = { _ in [.tool] }
        deps.preparePrompt = { "" }
        deps.streamingInfer = { _, _, _, _ in
            throw PrivateCloudComputeCenter.NotEntitledError()
        }

        do {
            _ = try await InferenceIntentHandler.execute(
                model: nil,
                message: "Hello PCC",
                image: nil,
                audio: nil,
                options: .init(allowsImages: false),
                dependencies: deps,
            )
            Issue.record("Expected PCC error to be thrown.")
        } catch let ShortcutError.inferenceFailed(message) {
            #expect(message == PrivateCloudComputePresentation.notEntitledText)
        }
    }

    @Test
    @MainActor
    func `show and show-and-send intents throw on missing conversation and coordinate deterministic send`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        ShortcutPendingSendCoordinator.shared.reset()
        defer { ShortcutPendingSendCoordinator.shared.reset() }

        let missingEntity = ShortcutsEntities.ConversationEntity(id: "missing-\(UUID().uuidString)", title: "Missing")

        let showMissing = ShowConversationIntent()
        showMissing.conversation = missingEntity
        await #expect(throws: ShortcutUtilitiesError.self) {
            _ = try await showMissing.perform()
        }

        let sendMissing = ShowAndSendConversationIntent()
        sendMissing.conversation = missingEntity
        await #expect(throws: ShortcutUtilitiesError.self) {
            _ = try await sendMissing.perform()
        }

        let conversation = sdb.conversationMake { $0.update(\.title, to: "Send Ready") }
        defer { ConversationManager.shared.deleteConversation(identifier: conversation.id) }

        let sendValid = ShowAndSendConversationIntent()
        sendValid.conversation = .init(conversation: conversation)
        _ = try await sendValid.perform()

        #expect(ShortcutPendingSendCoordinator.shared.pendingConversationID == conversation.id)
        #expect(ShortcutPendingSendCoordinator.shared.consumePendingSend(for: conversation.id) == true)
        #expect(ShortcutPendingSendCoordinator.shared.consumePendingSend(for: conversation.id) == false)
    }

    @Test
    @MainActor
    func `fill conversation message reads audio from fileURL and flushes draft immediately`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()

        let conversation = sdb.conversationMake { $0.update(\.title, to: "Fill Draft Test") }
        defer { ConversationManager.shared.deleteConversation(identifier: conversation.id) }

        let tempAudioURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("shortcut-fill-\(UUID().uuidString).wav")
        try makeWAVData(sampleRate: 16000, channelCount: 1, duration: 0.1).write(to: tempAudioURL)
        defer { try? FileManager.default.removeItem(at: tempAudioURL) }

        let intent = FillConversationMessageIntent()
        intent.conversation = .init(conversation: conversation)
        intent.text = "Draft text from shortcut"
        intent.audio = IntentFile(fileURL: tempAudioURL, filename: "voice.wav", type: .wav)

        _ = try await intent.perform()

        let savedObject = try #require(ConversationManager.shared.getRichEditorObject(identifier: conversation.id))
        #expect(savedObject.text == "Draft text from shortcut")
        #expect(savedObject.attachments.count == 1)
        #expect(savedObject.attachments.first?.type == .audio)
    }

    @Test
    @MainActor
    func `search conversations intent matches by conversation title even when messages lack keyword`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()

        let uniqueTitleToken = "TitleMatch-\(UUID().uuidString.prefix(8))"
        let conversation = sdb.conversationMake { $0.update(\.title, to: "Project \(uniqueTitleToken)") }
        defer { ConversationManager.shared.deleteConversation(identifier: conversation.id) }

        let userMsg = sdb.makeMessage(with: conversation.id) {
            $0.update(\.role, to: .user)
            $0.update(\.document, to: "Unrelated body text")
        }
        sdb.messagePut(messages: [userMsg])

        let intent = SearchConversationsIntent()
        intent.keyword = uniqueTitleToken
        intent.resultLimit = 5
        let result = try await intent.perform()
        let values = result.value ?? []

        #expect(values.count == 1)
        #expect(values[0].contains(uniqueTitleToken))
    }

    // MARK: - Group 1: ContinueConversationIntent & Headless Web Reader Tool Loop

    @Test
    @MainActor
    func `continue conversation intent loads prior history appends text attachment and persists reply with reasoning`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()

        let conversation = sdb.conversationMake { $0.update(\.title, to: "Multi-turn Shortcut") }
        defer { ConversationManager.shared.deleteConversation(identifier: conversation.id) }

        let session = ConversationSessionManager.shared.session(for: conversation.id)
        session.appendNewMessage(role: .system) { $0.update(\.document, to: "Conversation System") }
        session.appendNewMessage(role: .user) { $0.update(\.document, to: "First question") }
        session.appendNewMessage(role: .assistant) { $0.update(\.document, to: "First answer") }
        session.save()

        var capturedMessages: [ChatRequestBody.Message] = []
        try await withShortcutDependencies(
            makeDependencies(
                capabilities: [],
                onStream: { _, messages, _, _ in
                    capturedMessages = messages
                    return makeResponseStream([
                        .reasoning("Step 1"),
                        .text("Second answer"),
                    ])
                },
            ),
        ) {
            let textFile = IntentFile(data: Data("Attached note body".utf8), filename: "notes.txt", type: .plainText)
            let intent = ContinueConversationIntent()
            intent.conversation = .init(conversation: conversation)
            intent.message = "Second question"
            intent.attachments = [textFile]

            let result = try await intent.perform()
            #expect(result.value == "Second answer")
        }

        // Prior system + user + assistant + text attachment + new user = 5 messages.
        #expect(capturedMessages.count == 5)

        let storedMessages = sdb.listMessages(within: conversation.id)
        let assistantMessages = storedMessages.filter { $0.role == .assistant }
        #expect(assistantMessages.count == 2)
        #expect(assistantMessages.last?.document == "Second answer")
        #expect(assistantMessages.last?.reasoningContent == "Step 1")

        let userMessages = storedMessages.filter { $0.role == .user }
        #expect(userMessages.count == 2)
        #expect(userMessages.last?.document == "Second question")
        if let lastUserID = userMessages.last?.objectId {
            #expect(session.attachments(for: lastUserID).count == 1)
        }
    }

    @Test
    @MainActor
    func `inference handler runs headless web reader tool round when enabled and supported`() async throws {
        final class FakeGeneralTool: ModelTool, @unchecked Sendable {
            var definition: ChatRequestBody.Tool {
                .function(
                    name: "scrape_web_page",
                    description: "Fetch web page",
                    parameters: [
                        "type": "object",
                        "properties": ["url": ["type": "string"]],
                        "required": ["url"],
                        "additionalProperties": false,
                    ],
                    strict: true,
                )
            }
            var interfaceName: String { "Web Reader" }
            var interfaceIcon: String { "globe" }
            var executedURLs: [String] = []
            func execute(_ arguments: ModelToolArguments, context: ModelToolContext) async throws -> ModelToolOutput {
                #expect(context.session == nil)
                #expect(context.row == nil)
                let url = arguments.string("url") ?? ""
                executedURLs.append(url)
                return ModelToolOutput(text: "Fetched content from \(url)")
            }
        }

        let fakeTool = FakeGeneralTool()
        var round = 0
        var deps = makeDependencies(
            capabilities: [.tool],
            onStream: { _, messages, tools, _ in
                round += 1
                #expect(tools?.isEmpty == false)
                if round == 1 {
                    let call = try JSONDecoder().decode(
                        ToolRequest.self,
                        from: Data(#"{"id":"call-web","name":"scrape_web_page","args":"{\"url\":\"https://example.com\"}"}"#.utf8),
                    )
                    return makeResponseStream([.tool(call)])
                } else {
                    let hasToolOutput = messages.contains { message in
                        if case let .tool(content, toolCallID) = message, toolCallID == "call-web" {
                            if case let .text(text) = content {
                                return text.contains("Fetched content from https://example.com")
                            }
                        }
                        return false
                    }
                    #expect(hasToolOutput)
                    return makeResponseStream([.text("Final web-informed answer")])
                }
            },
        )
        deps.webReaderToolSet = { ModelToolSet(tools: [fakeTool]) }

        let response = try await InferenceIntentHandler.execute(
            model: nil,
            message: "Read https://example.com",
            images: [],
            audio: nil,
            options: .init(allowsImages: false, enableWebReader: true),
            dependencies: deps,
        )

        #expect(round == 2)
        #expect(fakeTool.executedURLs == ["https://example.com"])
        #expect(response == "Final web-informed answer")
    }

    // MARK: - Group 2: GetConversationContentIntent & FindConversationsIntent

    @Test
    @MainActor
    func `get conversation content returns latest reply full transcript and throws when empty`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()

        let emptyConv = sdb.conversationMake { $0.update(\.title, to: "Empty Chat") }
        let populatedConv = sdb.conversationMake { $0.update(\.title, to: "Populated Chat") }
        defer {
            ConversationManager.shared.deleteConversation(identifier: emptyConv.id)
            ConversationManager.shared.deleteConversation(identifier: populatedConv.id)
        }

        let u1 = sdb.makeMessage(with: populatedConv.id) {
            $0.update(\.role, to: .user)
            $0.update(\.document, to: "Question 1")
        }
        let a1 = sdb.makeMessage(with: populatedConv.id) {
            $0.update(\.role, to: .assistant)
            $0.update(\.document, to: "Answer 1")
        }
        let a2 = sdb.makeMessage(with: populatedConv.id) {
            $0.update(\.role, to: .assistant)
            $0.update(\.document, to: "Answer 2")
        }
        sdb.messagePut(messages: [u1, a1, a2])

        let latestIntent = GetConversationContentIntent()
        latestIntent.conversation = .init(conversation: populatedConv)
        latestIntent.mode = .latestReply
        let latestResult = try await latestIntent.perform()
        #expect(latestResult.value == "Answer 2")

        let fullIntent = GetConversationContentIntent()
        fullIntent.conversation = .init(conversation: populatedConv)
        fullIntent.mode = .fullTranscript
        let fullResult = try await fullIntent.perform()
        #expect(fullResult.value?.contains("# Populated Chat") == true)
        #expect(fullResult.value?.contains("Question 1") == true)
        #expect(fullResult.value?.contains("Answer 2") == true)

        let emptyLatestIntent = GetConversationContentIntent()
        emptyLatestIntent.conversation = .init(conversation: emptyConv)
        emptyLatestIntent.mode = .latestReply
        await #expect(throws: ShortcutUtilitiesError.self) {
            _ = try await emptyLatestIntent.perform()
        }
    }

    @Test
    @MainActor
    func `find conversations returns entity array and empty array on zero matches`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()

        let token = "FindEntity-\(UUID().uuidString.prefix(8))"
        let conv = sdb.conversationMake { $0.update(\.title, to: "Chat \(token)") }
        defer { ConversationManager.shared.deleteConversation(identifier: conv.id) }

        let matchingIntent = FindConversationsIntent()
        matchingIntent.keyword = token
        matchingIntent.resultLimit = 5
        let matchResult = try await matchingIntent.perform()
        #expect((matchResult.value ?? []).map(\.id) == [conv.id])

        let noMatchIntent = FindConversationsIntent()
        noMatchIntent.keyword = "no-such-keyword-\(UUID().uuidString)"
        noMatchIntent.resultLimit = 5
        let emptyResult = try await noMatchIntent.perform()
        #expect((emptyResult.value ?? []).isEmpty)
    }

    // MARK: - Group 3: ClassifyWithListIntent & ExtractStructuredInfoIntent

    @Test
    @MainActor
    func `classify with list deduplicates candidates uses forced tool call and falls back to first candidate`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()

        try await withShortcutDependencies(
            makeDependencies(
                capabilities: [.tool],
                onStream: { _, _, tools, toolChoice in
                    #expect(tools?.count == 1)
                    if case .function(name: "submit_classification") = toolChoice {} else {
                        Issue.record("Expected forced submit_classification tool choice")
                    }
                    let call = try JSONDecoder().decode(
                        ToolRequest.self,
                        from: Data(#"{"id":"c1","name":"submit_classification","args":"{\"label\":\"urgent\"}"}"#.utf8),
                    )
                    return makeResponseStream([.tool(call)])
                },
            ),
        ) {
            let intent = ClassifyWithListIntent()
            intent.content = "Server is down!"
            intent.candidates = ["  Normal ", "Urgent", "urgent", ""]
            let result = try await intent.perform()
            #expect(result.value == "Urgent")
        }

        // Fallback to first candidate when model returns unrecognized label.
        try await withShortcutDependencies(
            makeDependencies(
                capabilities: [.tool],
                onStream: { _, _, _, _ in
                    let call = try JSONDecoder().decode(
                        ToolRequest.self,
                        from: Data(#"{"id":"c2","name":"submit_classification","args":"{\"label\":\"Unknown\"}"}"#.utf8),
                    )
                    return makeResponseStream([.tool(call)])
                },
            ),
        ) {
            let intent = ClassifyWithListIntent()
            intent.content = "Ambiguous text"
            intent.candidates = ["First", "Second"]
            let result = try await intent.perform()
            #expect(result.value == "First")
        }
    }

    @Test
    @MainActor
    func `extract structured info builds strict schema returns normalized json and rejects non-tool models`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()

        // Non-tool model throws toolCallNotSupportedByModel.
        try await withShortcutDependencies(
            makeDependencies(
                capabilities: [],
                onStream: { _, _, _, _ in makeResponseStream([.text("{}")]) },
            ),
        ) {
            let intent = ExtractStructuredInfoIntent()
            intent.content = "Invoice #42 for $19.99"
            intent.fields = ["invoice", "amount"]
            await #expect(throws: ShortcutError.self) {
                _ = try await intent.perform()
            }
        }

        // Tool-capable model returns clean normalized JSON with requested fields.
        var capturedSystem = ""
        try await withShortcutDependencies(
            makeDependencies(
                capabilities: [.tool],
                appPrompt: "SHOULD_NOT_LEAK",
                onStream: { _, messages, tools, _ in
                    capturedSystem = combinedSystemText(in: messages)
                    #expect(tools?.count == 1)
                    let call = try JSONDecoder().decode(
                        ToolRequest.self,
                        from: Data(#"{"id":"e1","name":"extract_structured_info","args":"{\"invoice\":\"42\",\"amount\":\"19.99\",\"extra\":\"ignored\"}"}"#.utf8),
                    )
                    return makeResponseStream([.tool(call)])
                },
            ),
        ) {
            let intent = ExtractStructuredInfoIntent()
            intent.content = "Invoice #42 for $19.99"
            intent.fields = ["invoice", "amount", "amount", "vendor"]
            intent.notes = "Return numeric amounts without currency symbol."
            let result = try await intent.perform()
            let json = try #require(result.value)

            #expect(!capturedSystem.contains("SHOULD_NOT_LEAK"))
            #expect(capturedSystem.contains("Return numeric amounts without currency symbol."))
            let parsed = try #require(
                JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: String],
            )
            #expect(parsed["invoice"] == "42")
            #expect(parsed["amount"] == "19.99")
            #expect(parsed["vendor"] == "")
            #expect(parsed["extra"] == nil)
        }
    }

    // MARK: - Group 4: ChatTemplateQuery & Extended CreateNewConversationIntent

    @Test
    @MainActor
    func `chat template query and extended create new conversation apply template model and title`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()

        let originalShowGuideMessage = ConversationManager.shouldShowGuideMessage
        ConversationManager.shouldShowGuideMessage = false
        defer { ConversationManager.shouldShowGuideMessage = originalShowGuideMessage }

        let template = ChatTemplate(
            id: UUID(),
            name: "Shortcut Spec Template \(UUID().uuidString.prefix(6))",
            prompt: "Always respond with haiku.",
            inheritApplicationPrompt: false,
        )
        ChatTemplateManager.shared.addTemplate(template)
        defer { ChatTemplateManager.shared.remove(for: template.id) }

        let query = ShortcutsEntities.ChatTemplateQuery()
        let matchedTemplates = try await query.entities(matching: template.name)
        #expect(matchedTemplates.contains { $0.id == template.id })

        let testCloud = CloudModel(
            deviceId: "test",
            objectId: "template-conv-model",
            model_identifier: "fast-1",
            endpoint: "https://example.com",
            token: "tok",
            name: "Template Model",
        )
        let originalSnapshotProvider = ShortcutsModelCatalog.snapshotProvider
        ShortcutsModelCatalog.snapshotProvider = {
            ShortcutsModelCatalog.Snapshot(
                localModels: [],
                cloudModels: [testCloud],
                defaultModelForConversation: "template-conv-model",
                appleIntelligenceEnabled: false,
                isOnDeviceAppleIntelligenceAvailable: false,
                onDeviceAppleIntelligenceIdentifier: nil,
                onDeviceAppleIntelligenceDisplayName: nil,
                privateCloudComputeEnabled: false,
                isPrivateCloudComputeAvailable: false,
                modelNameResolver: { $0 },
            )
        }
        defer { ShortcutsModelCatalog.snapshotProvider = originalSnapshotProvider }

        let intent = CreateNewConversationIntent()
        intent.switchToConversation = false
        intent.template = .init(template: template)
        intent.model = .init(id: "template-conv-model", displayName: "Template Model", source: .cloud)
        intent.title = "Custom Haiku Chat"

        let result = try await intent.perform()
        let createdEntity = try #require(result.value)
        defer { ConversationManager.shared.deleteConversation(identifier: createdEntity.id) }

        let stored = try #require(sdb.conversationWith(identifier: createdEntity.id))
        #expect(stored.title == "Custom Haiku Chat")
        #expect(stored.shouldAutoRename == false)
        #expect(stored.modelId == "template-conv-model")

        let messages = sdb.listMessages(within: stored.id)
        #expect(messages.contains { $0.role == .system && $0.document == "Always respond with haiku." })
    }

    @Test
    func `streamingInfer without UI throttling delivers text directly and throws on collected errors`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShortcutUnthrottledStreamTest")
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let manager = ModelManager(
            localModelDir: root.appendingPathComponent("Models.Local", isDirectory: true),
            localModelDownloadTempDir: root.appendingPathComponent("Models.Local.Temp", isDirectory: true),
        )

        let service = ChatServiceSpy()
        let collector = service.errorCollector
        service.streamHandler = { _ in
            AnyAsyncSequence(
                AsyncThrowingStream<ChatResponseChunk, Error> { continuation in
                    Task {
                        continuation.yield(.text("Fast "))
                        continuation.yield(.text("output"))
                        await collector.collect("Dropped mid-stream")
                        continuation.finish()
                    }
                },
            )
        }
        manager.chatServiceFactory = { _, _ in service }

        let stream = try await manager.streamingInfer(
            with: "shortcut-stream-model",
            input: [.user(content: .text("Ping"))],
            failsOnCollectedErrors: true,
            throttleForUI: false,
        )

        var received = ""
        var caughtError: (any Error)?
        do {
            for try await chunk in stream {
                if case let .text(value) = chunk {
                    received += value
                }
            }
        } catch {
            caughtError = error
        }

        #expect(received == "Fast output")
        #expect(caughtError?.localizedDescription == "Dropped mid-stream")
    }
}

private extension ShortcutOverhaulTests {
    @MainActor
    func withShortcutDependencies(
        _ dependencies: InferenceIntentHandler.Dependencies,
        body: () async throws -> Void,
    ) async throws {
        let original = InferenceIntentHandler.defaultDependencies
        InferenceIntentHandler.defaultDependencies = dependencies
        defer { InferenceIntentHandler.defaultDependencies = original }
        try await body()
    }

    func makeDependencies(
        capabilities: Set<ModelCapabilities>,
        appPrompt: String = "",
        onPreparePrompt: (() -> Void)? = nil,
        onStream: @escaping (
            ModelManager.ModelIdentifier,
            [ChatRequestBody.Message],
            [ChatRequestBody.Tool]?,
            ChatRequestBody.ToolChoice?
        ) async throws -> AsyncThrowingStream<ChatResponseChunk, Error>,
    ) -> InferenceIntentHandler.Dependencies {
        var deps = InferenceIntentHandler.Dependencies.live
        deps.resolveModelIdentifier = { model in
            model?.id ?? "shortcut-test-model"
        }
        deps.modelCapabilities = { _ in capabilities }
        deps.preparePrompt = {
            onPreparePrompt?()
            return appPrompt
        }
        deps.streamingInfer = onStream
        return deps
    }

    func combinedSystemText(in messages: [ChatRequestBody.Message]) -> String {
        messages.compactMap { message -> String? in
            guard case let .system(content, _) = message else { return nil }
            switch content {
            case let .text(text):
                return text
            case let .parts(parts):
                return parts.joined(separator: "\n")
            }
        }.joined(separator: "\n")
    }

    func makeWAVData(
        sampleRate: Int,
        channelCount: Int,
        duration: Double,
    ) -> Data {
        let frameCount = max(Int(Double(sampleRate) * duration), 1)
        let bitsPerSample = 16
        let blockAlign = channelCount * (bitsPerSample / 8)
        let byteRate = sampleRate * blockAlign
        let amplitude = Double(Int16.max) * 0.25

        var pcm = Data(capacity: frameCount * blockAlign)
        for frame in 0 ..< frameCount {
            let sample = Int16(
                (sin((2 * .pi * Double(frame) * 440.0) / Double(sampleRate)) * amplitude).rounded(),
            )
            for _ in 0 ..< channelCount {
                pcm.append(UInt8(UInt16(bitPattern: sample) & 0x00FF))
                pcm.append(UInt8((UInt16(bitPattern: sample) >> 8) & 0x00FF))
            }
        }

        func appendUInt32LE(_ value: UInt32, to data: inout Data) {
            data.append(UInt8(value & 0x0000_00FF))
            data.append(UInt8((value >> 8) & 0x0000_00FF))
            data.append(UInt8((value >> 16) & 0x0000_00FF))
            data.append(UInt8((value >> 24) & 0x0000_00FF))
        }
        func appendUInt16LE(_ value: UInt16, to data: inout Data) {
            data.append(UInt8(value & 0x00FF))
            data.append(UInt8((value >> 8) & 0x00FF))
        }

        var data = Data(capacity: 44 + pcm.count)
        data.append(Data("RIFF".utf8))
        appendUInt32LE(UInt32(36 + pcm.count), to: &data)
        data.append(Data("WAVE".utf8))
        data.append(Data("fmt ".utf8))
        appendUInt32LE(16, to: &data)
        appendUInt16LE(1, to: &data)
        appendUInt16LE(UInt16(channelCount), to: &data)
        appendUInt32LE(UInt32(sampleRate), to: &data)
        appendUInt32LE(UInt32(byteRate), to: &data)
        appendUInt16LE(UInt16(blockAlign), to: &data)
        appendUInt16LE(UInt16(bitsPerSample), to: &data)
        data.append(Data("data".utf8))
        appendUInt32LE(UInt32(pcm.count), to: &data)
        data.append(pcm)
        return data
    }
}
