import AppIntents
@testable import ChatClientKit
@testable import FlowDown
import Foundation
import Storage
import Testing
import UniformTypeIdentifiers

@Suite(.serialized, .globalAppState)
struct ShortcutOverhaulTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    @Test
    func `all 20 legacy intent types and app shortcuts 10 slots remain intact`() {
        #expect(Shortcuts.appShortcuts.count == 10 && TranslationLanguage.allCases.count == 21)
        #expect(TranslationLanguage.chineseSimplified.rawValue == "简体中文" && TranslationLanguage.chineseTraditional.rawValue == "繁體中文")
        #expect(TranslationLanguage.englishUS.rawValue == "English (US)" && TranslationLanguage.japanese.rawValue == "日本語")

        let legacyIntents: [any AppIntent] = [
            GenerateResponseIntent(), SetConversationModelIntent(), GenerateNewConversationLinkIntent(),
            ClassifyContentIntent(), SearchConversationsIntent(), CreateNewConversationIntent(),
            FillConversationMessageIntent(), ShowConversationIntent(), ShowAndSendConversationIntent(),
            TranslateTextIntent(), OpenAppIntent(), GetLatestConversationDetailsIntent(),
            SummarizeTextIntent(), SummarizeTextUsingListIntent(), ImproveWritingMoreProfessionalIntent(),
            ImproveWritingMoreFriendlyIntent(), ImproveWritingMoreConciseIntent(),
        ]
        #expect(legacyIntents.count == 17)
        if #available(iOS 18.0, macCatalyst 18.0, *) {
            let modernIntents: [any AppIntent] = [GenerateChatResponseWithImagesIntent(), ClassifyContentWithImageIntent(), TranscribeAudioIntent()]
            #expect(modernIntents.count == 3)
        }
    }

    @Test
    @MainActor
    func `text utility intents isolate prompts and conversational precedence picks custom over template and default`() async throws {
        let recorder = STTest.Recorder()
        let utilDeps = STTest.dependencies(capabilities: [.tool], appPrompt: "LEAKED_CHAT_PERSONA", recorder: recorder) { _, _, tools, _ in
            if let tool = tools?.first, case let .function(name, _, _, _) = tool {
                return makeResponseStream([.tool(ToolRequest(id: "call-1", name: name, args: #"{"label":"Work"}"#))])
            }
            return makeResponseStream([.text("Clean output")])
        }
        try await STTest.withDependencies(utilDeps) {
            _ = try await STTest.make(SummarizeTextUsingListIntent()) { $0.text = "Bullet source" }.perform()
            _ = try await STTest.make(ImproveWritingMoreProfessionalIntent()) { $0.text = "make this pro" }.perform()
            _ = try await STTest.make(ImproveWritingMoreFriendlyIntent()) { $0.text = "make this friendly" }.perform()
            _ = try await STTest.make(ImproveWritingMoreConciseIntent()) { $0.text = "make this short" }.perform()
            let classify = STTest.make(ClassifyContentIntent()) {
                $0.content = "Quarterly earnings report"
                $0.candidateA = "Work"
                $0.candidateB = "Personal"
            }
            #expect(try await classify.perform().value == "Work")
        }
        #expect(recorder.preparePromptCallCount == 0 && recorder.streamedMessages.count == 5)
        for messages in recorder.streamedMessages {
            let system = STTest.systemText(in: messages)
            #expect(!system.isEmpty && !system.contains("LEAKED_CHAT_PERSONA"))
        }

        let inheriting = ChatTemplate(id: UUID(), name: "Inheriting", prompt: "TEMPLATE_INHERIT_PROMPT", inheritApplicationPrompt: true)
        let standalone = ChatTemplate(id: UUID(), name: "Standalone", prompt: "TEMPLATE_STANDALONE_PROMPT", inheritApplicationPrompt: false)
        let lookup: (ChatTemplate.ID) -> ChatTemplate? = { $0 == inheriting.id ? inheriting : ($0 == standalone.id ? standalone : nil) }

        let customMode = try InferenceIntentHandler.resolveConversationalPromptMode(customSystemPrompt: "CUSTOM_SYSTEM_PROMPT", templateEntity: .init(template: inheriting), templateLookup: lookup)
        let inheritMode = try InferenceIntentHandler.resolveConversationalPromptMode(customSystemPrompt: "   ", templateEntity: .init(template: inheriting), templateLookup: lookup)
        let standaloneMode = try InferenceIntentHandler.resolveConversationalPromptMode(customSystemPrompt: nil, templateEntity: .init(template: standalone), templateLookup: lookup)
        #expect(customMode == .isolated("CUSTOM_SYSTEM_PROMPT"))
        #expect(inheritMode == .template(prompt: "TEMPLATE_INHERIT_PROMPT", inheritApplicationPrompt: true))
        #expect(standaloneMode == .template(prompt: "TEMPLATE_STANDALONE_PROMPT", inheritApplicationPrompt: false))
        #expect(throws: ShortcutError.self) { _ = try InferenceIntentHandler.resolveConversationalPromptMode(customSystemPrompt: nil, templateEntity: .init(id: UUID(), name: "Deleted"), templateLookup: lookup) }

        let precRecorder = STTest.Recorder()
        let precDeps = STTest.dependencies(appPrompt: "APP_DEFAULT_PROMPT", responseText: "OK", recorder: precRecorder)
        for mode in [inheritMode, standaloneMode, customMode] {
            _ = try await STTest.execute("Hi", options: .init(allowsImages: false, systemPromptMode: mode), deps: precDeps)
        }
        let systems = precRecorder.streamedMessages.map(STTest.systemText)
        #expect(systems[0].contains("APP_DEFAULT_PROMPT") && systems[0].contains("TEMPLATE_INHERIT_PROMPT"))
        #expect(!systems[1].contains("APP_DEFAULT_PROMPT") && systems[1].contains("TEMPLATE_STANDALONE_PROMPT"))
        #expect(systems[2] == "CUSTOM_SYSTEM_PROMPT")
    }

    @Test
    @MainActor
    func `model catalog and model listing intents filter sources include PCC and reject stale models`() async throws {
        let validCloud = STTest.cloudModel(id: "cloud-1", identifier: "gpt-4o-mini", endpoint: "https://example.com/v1/chat/completions", name: "Fast Cloud")
        let blankCloud = STTest.cloudModel(id: "cloud-blank", identifier: "", token: "", name: "Incomplete")
        let validLocal = LocalModel(id: "local-1", model_identifier: "mlx-qwen-mini", downloaded: Date(), size: 1024, capabilities: [])
        let snapshot = STTest.snapshot(
            localModels: [validLocal], cloudModels: [validCloud, blankCloud], defaultModel: "cloud-1",
            appleIntelligence: true, onDeviceAvailable: true, onDeviceID: "apple-on-device", onDeviceName: "Apple Intelligence",
            pccEnabled: true, pccAvailable: true, nameResolver: { $0 == "cloud-1" ? "Fast Cloud" : ($0 == "local-1" ? "mlx-qwen-mini" : $0) },
        )

        let allIDs = Set(ShortcutsModelCatalog.availableModels(from: snapshot, source: .all).map(\.id))
        #expect(allIDs == ["cloud-1", "local-1", "apple-on-device", PrivateCloudComputeCenter.modelIdentifier] && !allIDs.contains("cloud-blank"))
        #expect(Set(ShortcutsModelCatalog.availableModels(from: snapshot, source: .appleIntelligence).map(\.id)) == ["apple-on-device", PrivateCloudComputeCenter.modelIdentifier])
        #expect(ShortcutsModelCatalog.availableModels(from: snapshot, source: .local).map(\.id) == ["local-1"])
        #expect(ShortcutsModelCatalog.availableModels(from: snapshot, source: .cloud).map(\.id) == ["cloud-1"])
        #expect(throws: ShortcutError.self) { _ = try ShortcutsModelCatalog.resolveModelIdentifier(explicit: .init(id: "deleted-model-id", displayName: "Deleted", source: .cloud), in: snapshot) }

        let pccOnly = STTest.snapshot(onDeviceAvailable: true, onDeviceID: "apple-on-device", onDeviceName: "Apple Intelligence", pccEnabled: true, pccAvailable: true)
        #expect(try ShortcutsModelCatalog.resolveModelIdentifier(explicit: nil, in: pccOnly) == PrivateCloudComputeCenter.modelIdentifier)
        #expect(try ShortcutsModelCatalog.defaultModelEntity(from: snapshot).id == "cloud-1")
        #expect(throws: ShortcutError.self) { _ = try ShortcutsModelCatalog.defaultModelEntity(from: pccOnly) }

        let intentSnapshot = STTest.snapshot(
            cloudModels: [STTest.cloudModel(id: "cloud-intent-test", token: "t", name: "Cloud Intent")],
            defaultModel: "cloud-intent-test", pccEnabled: true, pccAvailable: true, nameResolver: { $0 == "cloud-intent-test" ? "Cloud Intent" : $0 },
        )
        try await STTest.withSnapshot(intentSnapshot) {
            let allModels = (try await STTest.make(ListModelsIntent()) { $0.source = .all }.perform().value) ?? []
            #expect(Set(allModels.map(\.id)) == ["cloud-intent-test", PrivateCloudComputeCenter.modelIdentifier])
            let appleModels = (try await STTest.make(ListModelsIntent()) { $0.source = .appleIntelligence }.perform().value) ?? []
            #expect(appleModels.map(\.id) == [PrivateCloudComputeCenter.modelIdentifier])
            #expect(try await GetDefaultModelIntent().perform().value?.id == "cloud-intent-test")
            await #expect(throws: ShortcutError.self) { _ = try await STTest.make(SetConversationModelIntent()) { $0.model = .init(id: "nonexistent-model", displayName: "Gone", source: .cloud) }.perform() }
        }
    }

    @Test
    @MainActor
    func `reasoning-only persistence and PCC error mapping behave deterministically`() async throws {
        let recorder = STTest.Recorder()
        let reasoningDeps = STTest.dependencies(defaultModelID: "reasoner", recorder: recorder) { _, _, _, _ in makeResponseStream([.reasoning("Deep chain of thought")]) }
        let returned = try await STTest.execute("Solve this", options: .init(allowsImages: false, saveToConversation: true), deps: reasoningDeps)
        let persisted = try #require(recorder.persisted.first)
        #expect(returned == "Deep chain of thought" && persisted.reasoning == "Deep chain of thought")
        #expect(persisted.response != persisted.reasoning && persisted.response == String(localized: "Thinking finished without output any content."))

        let pccDeps = STTest.dependencies(capabilities: [.tool], defaultModelID: PrivateCloudComputeCenter.modelIdentifier) { _, _, _, _ in throw PrivateCloudComputeCenter.NotEntitledError() }
        do {
            _ = try await STTest.execute("Hello PCC", deps: pccDeps)
            Issue.record("Expected PCC error to be thrown.")
        } catch let ShortcutError.inferenceFailed(message) {
            #expect(message == PrivateCloudComputePresentation.notEntitledText)
        }
    }

    @Test
    @MainActor
    func `show fill title-search content and find intents operate on conversations`() async throws {
        ShortcutPendingSendCoordinator.shared.reset()
        defer { ShortcutPendingSendCoordinator.shared.reset() }

        let missing = ShortcutsEntities.ConversationEntity(id: "missing-\(UUID().uuidString)", title: "Missing")
        await #expect(throws: ShortcutUtilitiesError.self) { _ = try await STTest.make(ShowConversationIntent()) { $0.conversation = missing }.perform() }
        await #expect(throws: ShortcutUtilitiesError.self) { _ = try await STTest.make(ShowAndSendConversationIntent()) { $0.conversation = missing }.perform() }

        try await STTest.withConversation(title: "Send Ready") { conversation in
            _ = try await STTest.make(ShowAndSendConversationIntent()) { $0.conversation = .init(conversation: conversation) }.perform()
            #expect(ShortcutPendingSendCoordinator.shared.pendingConversationID == conversation.id)
            #expect(ShortcutPendingSendCoordinator.shared.consumePendingSend(for: conversation.id) == true)
            #expect(ShortcutPendingSendCoordinator.shared.consumePendingSend(for: conversation.id) == false)

            let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("shortcut-fill-\(UUID().uuidString).wav")
            try STTest.wavData().write(to: tempURL)
            defer { try? FileManager.default.removeItem(at: tempURL) }
            _ = try await STTest.make(FillConversationMessageIntent()) {
                $0.conversation = .init(conversation: conversation)
                $0.text = "Draft text from shortcut"
                $0.audio = IntentFile(fileURL: tempURL, filename: "voice.wav", type: .wav)
            }.perform()
            let saved = try #require(ConversationManager.shared.getRichEditorObject(identifier: conversation.id))
            #expect(saved.text == "Draft text from shortcut" && saved.attachments.count == 1 && saved.attachments.first?.type == .audio)
        }

        let token = "TitleMatch-\(UUID().uuidString.prefix(8))"
        try await STTest.withConversation(title: "Project \(token)", messages: [(.user, "Unrelated body text", "")]) { conv in
            let searchValues = (try await STTest.make(SearchConversationsIntent()) {
                $0.keyword = token
                $0.resultLimit = 5
            }.perform().value) ?? []
            #expect(searchValues.count == 1 && searchValues[0].contains(token))
            let matched = (try await STTest.make(FindConversationsIntent()) {
                $0.keyword = token
                $0.resultLimit = 5
            }.perform().value) ?? []
            #expect(matched.map(\.id) == [conv.id])
            let unmatched = (try await STTest.make(FindConversationsIntent()) {
                $0.keyword = "no-such-keyword-\(UUID().uuidString)"
                $0.resultLimit = 5
            }.perform().value) ?? []
            #expect(unmatched.isEmpty)
        }

        try await STTest.withConversation(title: "Empty Chat") { emptyConv in
            try await STTest.withConversation(title: "Populated Chat", messages: [(.user, "Question 1", ""), (.assistant, "Answer 1", ""), (.assistant, "Answer 2", "")]) { populatedConv in
                #expect(try await STTest.make(GetConversationContentIntent()) {
                    $0.conversation = .init(conversation: populatedConv)
                    $0.mode = .latestReply
                }.perform().value == "Answer 2")
                let fullText = try #require(try await STTest.make(GetConversationContentIntent()) {
                    $0.conversation = .init(conversation: populatedConv)
                    $0.mode = .fullTranscript
                }.perform().value)
                #expect(fullText.contains("# Populated Chat") && fullText.contains("Question 1") && fullText.contains("Answer 2"))
                await #expect(throws: ShortcutUtilitiesError.self) {
                    _ = try await STTest.make(GetConversationContentIntent()) {
                        $0.conversation = .init(conversation: emptyConv)
                        $0.mode = .latestReply
                    }.perform()
                }
            }
        }
    }

    @Test
    @MainActor
    func `continue conversation and headless web reader execute multi-turn and tool loops`() async throws {
        try await STTest.withConversation(title: "Multi-turn Shortcut") { conversation in
            let session = ConversationSessionManager.shared.session(for: conversation.id)
            await session.waitUntilOpen()
            session.appendNewMessage(role: .system) { $0.update(\.document, to: "Conversation System") }
            session.appendNewMessage(role: .user) { $0.update(\.document, to: "First question") }
            session.appendNewMessage(role: .assistant) { $0.update(\.document, to: "First answer") }
            session.save()

            let recorder = STTest.Recorder()
            try await STTest.withDependencies(STTest.dependencies(recorder: recorder) { _, _, _, _ in makeResponseStream([.reasoning("Step 1"), .text("Second answer")]) }) {
                let value = try await STTest.make(ContinueConversationIntent()) {
                    $0.conversation = .init(conversation: conversation)
                    $0.message = "Second question"
                    $0.attachments = [IntentFile(data: Data("Attached note body".utf8), filename: "notes.txt", type: .plainText)]
                }.perform().value
                #expect(value == "Second answer")
            }

            #expect(recorder.streamedMessages.first?.count == 5)
            await FlowDownTestContext.flushConversation(conversation.id)
            let stored = ConversationManager.shared.message(within: conversation.id)
            let assistants = stored.filter { $0.role == .assistant }
            let users = stored.filter { $0.role == .user }
            #expect(assistants.count == 2 && assistants.last?.document == "Second answer" && assistants.last?.reasoningContent == "Step 1")
            #expect(users.count == 2 && users.last?.document == "Second question")
            if let lastUserID = users.last?.objectId { #expect(session.attachments(for: lastUserID).count == 1) }
        }

        final class FakeWebTool: ModelTool, @unchecked Sendable {
            var definition: ChatRequestBody.Tool { .function(name: "scrape_web_page", description: "Fetch web page", parameters: ["type": "object", "properties": ["url": ["type": "string"]], "required": ["url"], "additionalProperties": false], strict: true) }
            var interfaceName: String { "Web Reader" }
            var interfaceIcon: String { "globe" }
            var executedURLs: [String] = []
            func execute(_ arguments: ModelToolArguments, context: ModelToolContext) async throws -> ModelToolOutput {
                #expect(context.session == nil && context.row == nil)
                let url = arguments.string("url") ?? ""
                executedURLs.append(url)
                return ModelToolOutput(text: "Fetched content from \(url)")
            }
        }
        let fakeTool = FakeWebTool()
        var round = 0
        var webDeps = STTest.dependencies(capabilities: [.tool]) { _, messages, tools, _ in
            round += 1
            #expect(tools?.isEmpty == false)
            if round == 1 { return makeResponseStream([.tool(ToolRequest(id: "call-web", name: "scrape_web_page", args: #"{"url":"https://example.com"}"#))]) }
            let hasOutput = messages.contains {
                if case let .tool(.text(text), id) = $0, id == "call-web" { return text.contains("Fetched content from https://example.com") }
                return false
            }
            #expect(hasOutput)
            return makeResponseStream([.text("Final web-informed answer")])
        }
        webDeps.webReaderToolSet = { ModelToolSet(tools: [fakeTool]) }
        let response = try await STTest.execute("Read https://example.com", options: .init(allowsImages: false, enableWebReader: true), deps: webDeps)
        #expect(round == 2 && fakeTool.executedURLs == ["https://example.com"] && response == "Final web-informed answer")
    }

    /// The reply changes its row on the main thread while the actions read the conversation off it, so they must read
    /// copies. Thread Sanitizer (`-enableThreadSanitizer YES`) reports an action that reads the live rows; without it,
    /// this checks that both go on side by side.
    @Test
    @MainActor
    func `shortcuts read a conversation while a reply streams into it`() async throws {
        typealias Script = FDConvSessionTests.Script
        struct RequestBuilt: Error {}
        let script = Script([.stream(Script.text("Hello there.")), .stream(FDConvStreamingTests.longReply(thinking: 200, words: 1500))])
        try await FDConvSessionTests.run(script: script) { h in
            try await h.sendAndWait("Hello.")
            let recorder = STTest.Recorder()
            let finished = h.send("Write a long story.")
            // The action ends once its request is built: it adds nothing to the conversation the reply streams into.
            try await STTest.withDependencies(STTest.dependencies(recorder: recorder) { _, _, _, _ in throw RequestBuilt() }) {
                while !finished.value {
                    let transcript = try await ShortcutUtilities.conversationTranscriptAsync(for: h.conversation)
                    #expect(transcript.contains("Hello there."))
                    await #expect(throws: (any Error).self) {
                        _ = try await STTest.make(ContinueConversationIntent()) {
                            $0.conversation = .init(conversation: h.conversation)
                            $0.message = "Meanwhile"
                        }.perform()
                    }
                }
            }
            #expect(!recorder.streamedMessages.isEmpty)
            #expect(recorder.streamedMessages.allSatisfy { STTest.userText(in: $0) == "Meanwhile" })
            #expect(h.session.messages.last { $0.role == .assistant }?.document.contains("word1499") == true)
        }
    }

    @Test
    @MainActor
    func `classify with list extract structured info and template conversation creation`() async throws {
        try await STTest.withDependencies(STTest.dependencies(capabilities: [.tool]) { _, _, tools, choice in
            #expect(tools?.count == 1 && choice == nil)
            return makeResponseStream([.tool(ToolRequest(id: "c1", name: "submit_classification", args: #"{"label":"urgent"}"#))])
        }) {
            let value = try await STTest.make(ClassifyWithListIntent()) {
                $0.content = "Server is down!"
                $0.candidates = ["  Normal ", "Urgent", "urgent", ""]
            }.perform().value
            #expect(value == "Urgent")
        }

        try await STTest.withDependencies(STTest.dependencies(capabilities: [.tool]) { _, _, _, _ in
            makeResponseStream([.tool(ToolRequest(id: "c2", name: "submit_classification", args: #"{"label":"Unknown"}"#))])
        }) {
            let value = try await STTest.make(ClassifyWithListIntent()) {
                $0.content = "Ambiguous text"
                $0.candidates = ["First", "Second"]
            }.perform().value
            #expect(value == "First")
        }

        try await STTest.withDependencies(STTest.dependencies(responseText: "{}")) {
            await #expect(throws: ShortcutError.self) {
                _ = try await STTest.make(ExtractStructuredInfoIntent()) {
                    $0.content = "Invoice #42 for $19.99"
                    $0.fields = ["invoice", "amount"]
                }.perform()
            }
        }

        let extractRecorder = STTest.Recorder()
        let extractDeps = STTest.dependencies(capabilities: [.tool], appPrompt: "SHOULD_NOT_LEAK", recorder: extractRecorder) { _, _, tools, _ in
            #expect(tools?.count == 1)
            return makeResponseStream([.tool(ToolRequest(id: "e1", name: "extract_structured_info", args: #"{"invoice":"42","amount":"19.99","extra":"ignored"}"#))])
        }
        try await STTest.withDependencies(extractDeps) {
            let json = try #require(try await STTest.make(ExtractStructuredInfoIntent()) {
                $0.content = "Invoice #42 for $19.99"
                $0.fields = ["invoice", "amount", "amount", "vendor"]
                $0.notes = "Return numeric amounts without currency symbol."
            }.perform().value)
            let system = STTest.systemText(in: extractRecorder.streamedMessages.first ?? [])
            #expect(!system.contains("SHOULD_NOT_LEAK") && system.contains("Return numeric amounts without currency symbol."))
            let parsed = try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: String])
            #expect(parsed["invoice"] == "42" && parsed["amount"] == "19.99" && parsed["vendor"] == "" && parsed["extra"] == nil)
        }

        try await STTest.withNoGuideMessage {
            let template = ChatTemplate(id: UUID(), name: "Shortcut Spec Template \(UUID().uuidString.prefix(6))", prompt: "Always respond with haiku.", inheritApplicationPrompt: false)
            ChatTemplateManager.shared.addTemplate(template)
            defer { ChatTemplateManager.shared.remove(for: template.id) }
            #expect(try await ShortcutsEntities.ChatTemplateQuery().entities(matching: template.name).contains { $0.id == template.id })

            let snapshot = STTest.snapshot(cloudModels: [STTest.cloudModel(id: "template-conv-model", identifier: "fast-1", name: "Template Model")], defaultModel: "template-conv-model")
            try await STTest.withSnapshot(snapshot) {
                let created = try #require(try await STTest.make(CreateNewConversationIntent()) {
                    $0.switchToConversation = false
                    $0.template = .init(template: template)
                    $0.model = .init(id: "template-conv-model", displayName: "Template Model", source: .cloud)
                    $0.title = "Custom Haiku Chat"
                }.perform().value)
                defer { ConversationManager.shared.deleteConversation(identifier: created.id) }
                await FlowDownTestContext.flushConversation(created.id)
                let stored = try #require(ConversationManager.shared.conversation(identifier: created.id))
                #expect(stored.title == "Custom Haiku Chat" && stored.shouldAutoRename == false && stored.modelId == "template-conv-model")
                #expect(ConversationManager.shared.message(within: stored.id).contains { $0.role == .system && $0.document == "Always respond with haiku." })
            }
        }
    }

    @Test
    func `streamingInfer without UI throttling delivers text directly and throws on collected errors`() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ShortcutUnthrottledStreamTest").appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let manager = ModelManager(localModelDir: root.appendingPathComponent("Models.Local", isDirectory: true), localModelDownloadTempDir: root.appendingPathComponent("Models.Local.Temp", isDirectory: true))
        let service = ChatServiceSpy()
        let collector = service.errorCollector
        service.streamHandler = { _ in
            AnyAsyncSequence(AsyncThrowingStream<ChatResponseChunk, Error> { continuation in
                Task {
                    continuation.yield(.text("Fast "))
                    continuation.yield(.text("output"))
                    await collector.collect("Dropped mid-stream")
                    continuation.finish()
                }
            })
        }
        manager.chatServiceFactory = { _, _ in service }

        let stream = try await manager.streamingInfer(with: "shortcut-stream-model", input: [.user(content: .text("Ping"))], failsOnCollectedErrors: true, throttleForUI: false)
        var received = ""
        var caughtError: (any Error)?
        do {
            for try await chunk in stream {
                if case let .text(value) = chunk { received += value }
            }
        } catch {
            caughtError = error
        }
        #expect(received == "Fast output" && caughtError?.localizedDescription == "Dropped mid-stream")
    }
}
