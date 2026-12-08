@testable import ChatClientKit
import Combine
@preconcurrency @testable import FlowDown
import Foundation
import Observation
@preconcurrency import Storage
import Testing

private protocol MockTranslationContext: Observable {
    var inputText: AttributedString? { get }
}

@Observable
private final class ObservableMockTranslationContext: MockTranslationContext {
    var inputText: AttributedString?

    init(inputText: AttributedString? = nil) {
        self.inputText = inputText
    }
}

@MainActor
struct TranslationProviderTests {
    @Test
    func `structured off sends no tools streams plain text and copies plain result`() async throws {
        let terminator = ChatClientConstants.additionalTerminatingTokens.first ?? ""
        let spy = ChatServiceSpy(streamHandler: { _ in
            AnyAsyncSequence(makeResponseStream([
                .text("你好，"),
                .text("**世界**"),
                .text(terminator),
            ]))
        })
        let model = TranslationModelOption.cloud(makeCloudModel(capabilities: [.tool]))
        let viewModel = TranslationProviderModel(
            serviceFactory: { _ in spy },
            additionalPromptProvider: { "" },
        )

        viewModel.translate(
            inputText: "Hello, **world**",
            model: model,
            language: "Chinese (Mandarin, Simplified)",
            structured: false,
        )
        await viewModel.waitForCurrentTranslation()

        let request = try #require(spy.receivedBodies.first)
        #expect(request.tools == nil)
        #expect(request.toolChoice == nil)
        #expect(viewModel.activeModeIsStructured == false)
        #expect(viewModel.translationError == nil)
        #expect(viewModel.translationPlainResult == "你好，**世界**")
        #expect(viewModel.translationSegmentedResult.isEmpty)
        #expect(viewModel.copyableResult == "你好，**世界**")
    }

    @Test
    func `structured on forces output_translation ignores plain text and appends multiple tool chunks`() async throws {
        let firstCall = makeToolCall(
            id: "call-1",
            json: #"{"segments":[{"input":"Line 1","translated":"第一行"}]}"#,
        )
        let secondCall = makeToolCall(
            id: "call-2",
            json: #"{"segments":[{"input":"Line 2","translated":"第二行"},{"input":"Line 3","translated":"第三行"}]}"#,
        )
        let singleObjectCall = makeToolCall(
            id: "call-3",
            json: #"{"input":"Line 4","translated":"第四行"}"#,
        )

        let spy = ChatServiceSpy(streamHandler: { _ in
            AnyAsyncSequence(makeResponseStream([
                .text("This assistant text must be ignored"),
                .tool(firstCall),
                .text("More ignored text"),
                .tool(secondCall),
                .tool(singleObjectCall),
            ]))
        })
        let model = TranslationModelOption.privateCloudCompute
        let viewModel = TranslationProviderModel(
            serviceFactory: { _ in spy },
            additionalPromptProvider: { "" },
        )

        viewModel.translate(
            inputText: "Line 1\nLine 2\nLine 3\nLine 4",
            model: model,
            language: "Chinese (Mandarin, Simplified)",
            structured: true,
        )
        await viewModel.waitForCurrentTranslation()

        let request = try #require(spy.receivedBodies.first)
        #expect(request.model == PrivateCloudComputeIdentity.modelIdentifier)
        #expect(request.tools?.count == 1)
        #expect(request.toolChoice == .function(name: TranslationProviderModel.outputTranslationToolName))
        #expect(viewModel.activeModeIsStructured == true)
        #expect(viewModel.translationError == nil)
        #expect(viewModel.translationPlainResult.isEmpty)
        #expect(viewModel.translationSegmentedResult.map(\.input) == ["Line 1", "Line 2", "Line 3", "Line 4"])
        #expect(viewModel.translationSegmentedResult.map(\.translated) == ["第一行", "第二行", "第三行", "第四行"])
        #expect(viewModel.copyableResult == "第一行\n第二行\n第三行\n第四行")
    }

    @Test
    func `structured on errors instead of falling back to plain text when no tool chunks arrive`() async throws {
        let spy = ChatServiceSpy(streamHandler: { _ in
            AnyAsyncSequence(makeResponseStream([
                .text("Plain text that should never be shown in structured mode"),
            ]))
        })
        let model = TranslationModelOption.cloud(makeCloudModel(capabilities: [.tool]))
        let viewModel = TranslationProviderModel(
            serviceFactory: { _ in spy },
            additionalPromptProvider: { "" },
        )

        viewModel.translate(
            inputText: "Hello",
            model: model,
            language: "Japanese",
            structured: true,
        )
        await viewModel.waitForCurrentTranslation()

        #expect(viewModel.translationPlainResult.isEmpty)
        #expect(viewModel.translationSegmentedResult.isEmpty)
        let error = try #require(viewModel.translationError)
        #expect(error.localizedDescription == String(localized: "The model did not return structured translation chunks."))
    }

    @Test
    func `structured on degrades to plain mode when selected model does not support tools`() async throws {
        let spy = ChatServiceSpy(streamHandler: { _ in
            AnyAsyncSequence(makeResponseStream([
                .text("纯译文输出"),
            ]))
        })
        let model = TranslationModelOption.cloud(makeCloudModel(capabilities: []))
        let viewModel = TranslationProviderModel(
            serviceFactory: { _ in spy },
            additionalPromptProvider: { "" },
        )

        viewModel.translate(
            inputText: "Plain translation output",
            model: model,
            language: "Chinese (Mandarin, Simplified)",
            structured: true,
        )
        await viewModel.waitForCurrentTranslation()

        let request = try #require(spy.receivedBodies.first)
        #expect(request.tools == nil)
        #expect(request.toolChoice == nil)
        #expect(viewModel.activeModeIsStructured == false)
        #expect(viewModel.translationError == nil)
        #expect(viewModel.translationPlainResult == "纯译文输出")
    }

    @Test
    func `translate reads structuredTranslationProvider dynamically on each request`() async throws {
        var settingEnabled = false
        let toolCall = makeToolCall(
            id: "call-dyn",
            json: #"{"segments":[{"input":"Hello","translated":"你好"}]}"#,
        )
        let spy = ChatServiceSpy(streamHandler: { body in
            if body.tools != nil {
                return AnyAsyncSequence(makeResponseStream([.tool(toolCall)]))
            }
            return AnyAsyncSequence(makeResponseStream([.text("你好")]))
        })
        let model = TranslationModelOption.privateCloudCompute
        let viewModel = TranslationProviderModel(
            serviceFactory: { _ in spy },
            additionalPromptProvider: { "" },
            structuredTranslationProvider: { settingEnabled },
        )

        viewModel.translate(inputText: "Hello", model: model, language: "Chinese (Mandarin, Simplified)")
        await viewModel.waitForCurrentTranslation()
        #expect(viewModel.activeModeIsStructured == false)
        #expect(viewModel.translationPlainResult == "你好")
        #expect(spy.receivedBodies.first?.tools == nil)

        settingEnabled = true
        viewModel.translate(inputText: "Hello", model: model, language: "Chinese (Mandarin, Simplified)")
        await viewModel.waitForCurrentTranslation()
        #expect(viewModel.activeModeIsStructured == true)
        #expect(viewModel.translationSegmentedResult.map(\.translated) == ["你好"])
        #expect(spy.receivedBodies.last?.tools?.count == 1)
    }

    @Test
    func `errorState emits only when error changes and stays quiet during streaming chunks`() async throws {
        var shouldFail = false
        let spy = ChatServiceSpy(streamHandler: { _ in
            if shouldFail {
                throw NSError(
                    domain: "TestError",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Transient failure"],
                )
            }
            return AnyAsyncSequence(makeResponseStream([
                .text("Chunk 1 "),
                .text("Chunk 2 "),
                .text("Chunk 3 "),
                .text("Chunk 4"),
            ]))
        })
        let model = TranslationModelOption.cloud(makeCloudModel(capabilities: [.tool]))
        let viewModel = TranslationProviderModel(
            serviceFactory: { _ in spy },
            additionalPromptProvider: { "" },
        )

        var errorStateChangeCount = 0
        let cancellable = viewModel.errorState.objectWillChange.sink {
            errorStateChangeCount += 1
        }
        defer { cancellable.cancel() }

        // Streaming plain text across multiple chunks must not notify errorState.
        viewModel.translate(inputText: "Hello", model: model, language: "Chinese (Mandarin, Simplified)", structured: false)
        await viewModel.waitForCurrentTranslation()
        #expect(viewModel.errorState.message == nil)
        #expect(errorStateChangeCount == 0)

        // Failing request notifies errorState once with the error message.
        shouldFail = true
        viewModel.translate(inputText: "Hello", model: model, language: "Chinese (Mandarin, Simplified)", structured: false)
        await viewModel.waitForCurrentTranslation()
        #expect(viewModel.errorState.message == "Transient failure")
        #expect(errorStateChangeCount == 1)

        // Starting a clean retry clears errorState once, then stays quiet across streamed chunks.
        shouldFail = false
        viewModel.translate(inputText: "Hello", model: model, language: "Chinese (Mandarin, Simplified)", structured: false)
        await viewModel.waitForCurrentTranslation()
        #expect(viewModel.errorState.message == nil)
        #expect(errorStateChangeCount == 2)
    }

    @Test
    func `scanTranslationModels includes PCC with zero cloud models and honors AppGroup switch`() {
        let pccOnly = scanTranslationModels(
            cloudModels: [],
            privateCloudComputeEnabled: true,
            privateCloudComputeAvailable: true,
        )
        #expect(pccOnly == [.privateCloudCompute])
        #expect(pccOnly.first?.displayName == "Apple Intelligence PCC")
        #expect(pccOnly.first?.supportsTools == true)

        let pccDisabled = scanTranslationModels(
            cloudModels: [],
            privateCloudComputeEnabled: false,
            privateCloudComputeAvailable: true,
        )
        #expect(pccDisabled.isEmpty)

        let pccUnavailable = scanTranslationModels(
            cloudModels: [],
            privateCloudComputeEnabled: true,
            privateCloudComputeAvailable: false,
        )
        #expect(pccUnavailable.isEmpty)
    }

    @Test
    func `PCC error mapping produces user-friendly localized messages`() {
        let unavailableError = PrivateCloudComputeUnavailableError(reason: .systemNotReady)
        let mappedDisabled = TranslationProviderModel.mappedError(
            for: unavailableError,
            model: .privateCloudCompute,
            appleIntelligenceDisabled: true,
        )
        #expect(
            mappedDisabled.localizedDescription
                == PrivateCloudComputePresentation.failureText(
                    for: .unavailable(.systemNotReady),
                    appleIntelligenceDisabled: true,
                ),
        )

        let mappedNotEligible = TranslationProviderModel.mappedError(
            for: PrivateCloudComputeUnavailableError(reason: .deviceNotEligible),
            model: .privateCloudCompute,
            appleIntelligenceDisabled: false,
        )
        #expect(
            mappedNotEligible.localizedDescription
                == PrivateCloudComputePresentation.failureText(
                    for: .unavailable(.deviceNotEligible),
                    appleIntelligenceDisabled: false,
                ),
        )
    }

    @Test
    func `outputTranslationTool schema converts cleanly for Apple Intelligence FoundationModels`() throws {
        guard #available(iOS 26.0, macCatalyst 26.0, *) else { return }

        guard case let .function(name, _, parameters, _) = TranslationProviderModel.outputTranslationTool else {
            Issue.record("Expected outputTranslationTool to be a function tool")
            return
        }
        #expect(name == TranslationProviderModel.outputTranslationToolName)

        let schema = try AppleIntelligenceToolSchema.makeGenerationSchema(from: parameters)
        #expect(!String(describing: schema).isEmpty)

        let conversion = try AppleIntelligenceToolProxy.makeProxies(
            from: [TranslationProviderModel.outputTranslationTool],
            toolChoice: .function(name: TranslationProviderModel.outputTranslationToolName),
        )
        #expect(conversion.tools.count == 1)
        #expect(conversion.skipped.isEmpty)
    }

    @Test
    func `input sync transitions from initial empty to async non-empty input and normalizes it`() {
        var syncState = TranslationInputSyncState(initialRawInputText: "")
        #expect(syncState.activeInputText.isEmpty)
        #expect(syncState.sync(incomingRawText: "") == nil)
        #expect(syncState.activeInputText.isEmpty)

        let triggered = syncState.sync(incomingRawText: "  Hello\n\n\nWorld  \n")
        #expect(triggered == "Hello\nWorld")
        #expect(syncState.activeInputText == "Hello\nWorld")
        #expect(syncState.lastTriggeredInputText == "Hello\nWorld")
    }

    @Test
    func `input sync preserves non-empty input when late empty update arrives`() {
        var syncState = TranslationInputSyncState(initialRawInputText: "Hello\n\nWorld")
        #expect(syncState.activeInputText == "Hello\nWorld")
        #expect(syncState.sync(incomingRawText: "Hello\n\nWorld") == "Hello\nWorld")

        // Late empty / whitespace-only update from host must not wipe active text or re-trigger translation.
        #expect(syncState.sync(incomingRawText: "") == nil)
        #expect(syncState.activeInputText == "Hello\nWorld")
        #expect(syncState.sync(incomingRawText: "   \n\n  ") == nil)
        #expect(syncState.activeInputText == "Hello\nWorld")
    }

    @Test
    func `input sync ignores duplicate non-empty input normalizing to the same text`() {
        var syncState = TranslationInputSyncState(initialRawInputText: "")
        #expect(syncState.sync(incomingRawText: "Hello\n\nWorld") == "Hello\nWorld")

        // Extra surrounding whitespace or blank lines normalize identically and must not restart translation.
        #expect(syncState.sync(incomingRawText: "  Hello\n\n\nWorld  ") == nil)
        #expect(syncState.sync(incomingRawText: "Hello\nWorld") == nil)

        // Even after a transient empty update, receiving the same text again must not restart translation.
        #expect(syncState.sync(incomingRawText: "") == nil)
        #expect(syncState.sync(incomingRawText: "Hello\n\nWorld") == nil)
        #expect(syncState.activeInputText == "Hello\nWorld")
    }

    @Test
    func `input sync updates active input and triggers translation when different non-empty input arrives`() {
        var syncState = TranslationInputSyncState(initialRawInputText: "First selection")
        #expect(syncState.sync(incomingRawText: "First selection") == "First selection")

        let next = syncState.sync(incomingRawText: "  Second\n\nselection  ")
        #expect(next == "Second\nselection")
        #expect(syncState.activeInputText == "Second\nselection")
        #expect(syncState.lastTriggeredInputText == "Second\nselection")

        // Repeated delivery of the new text is also deduplicated.
        #expect(syncState.sync(incomingRawText: "Second\nselection") == nil)
    }

    @Test
    func `observable mock context delivers async inputText transitions and drives translation once per distinct input`() async throws {
        let concreteContext = ObservableMockTranslationContext(inputText: nil)
        let existentialContext: any MockTranslationContext = concreteContext

        let spy = ChatServiceSpy(streamHandler: { _ in
            AnyAsyncSequence(makeResponseStream([.text("已翻译")]))
        })
        let model = TranslationModelOption.cloud(makeCloudModel(capabilities: []))
        let viewModel = TranslationProviderModel(
            serviceFactory: { _ in spy },
            additionalPromptProvider: { "" },
        )

        func recordedUserInputs() -> [String] {
            spy.receivedBodies.compactMap { body in
                guard let userMessage = body.messages.last,
                      case let .user(content, _) = userMessage,
                      case let .parts(parts) = content,
                      case let .text(text) = parts.first
                else { return nil }
                return text
            }
        }

        var syncState = TranslationInputSyncState(
            initialRawInputText: TranslationProviderView.extractInputText(from: existentialContext.inputText),
        )
        #expect(syncState.activeInputText.isEmpty)

        var observationFireCount = 0
        func readTrackedInput() -> String {
            withObservationTracking {
                TranslationProviderView.extractInputText(from: existentialContext.inputText)
            } onChange: {
                observationFireCount += 1
            }
        }

        // Initial render before XPC delivery sees empty text and does not translate.
        let initialRaw = readTrackedInput()
        #expect(initialRaw.isEmpty)
        #expect(syncState.sync(incomingRawText: initialRaw) == nil)
        #expect(recordedUserInputs().isEmpty)

        // 1. Async XPC delivery: nil -> AttributedString("Hello\n\nWorld")
        concreteContext.inputText = AttributedString("Hello\n\nWorld")
        #expect(observationFireCount == 1)
        let firstDelivered = readTrackedInput()
        if let toTranslate = syncState.sync(incomingRawText: firstDelivered) {
            viewModel.translate(inputText: toTranslate, model: model, language: "Chinese (Mandarin, Simplified)", structured: false)
            await viewModel.waitForCurrentTranslation()
        }
        #expect(syncState.activeInputText == "Hello\nWorld")
        #expect(recordedUserInputs() == ["Hello\nWorld"])
        #expect(viewModel.translationPlainResult == "已翻译")

        // 2. Host clears selection: AttributedString("Hello\n\nWorld") -> nil
        concreteContext.inputText = nil
        #expect(observationFireCount == 2)
        let clearedDelivered = readTrackedInput()
        #expect(clearedDelivered.isEmpty)
        #expect(syncState.sync(incomingRawText: clearedDelivered) == nil)
        #expect(syncState.activeInputText == "Hello\nWorld")
        #expect(recordedUserInputs() == ["Hello\nWorld"])
        #expect(viewModel.translationPlainResult == "已翻译")

        // 3. Host re-delivers equivalent text with extra whitespace -> deduplicated
        concreteContext.inputText = AttributedString("  Hello\n\n\nWorld  ")
        #expect(observationFireCount == 3)
        let duplicateDelivered = readTrackedInput()
        #expect(syncState.sync(incomingRawText: duplicateDelivered) == nil)
        #expect(recordedUserInputs() == ["Hello\nWorld"])

        // 4. Host delivers genuinely new text -> updates input and triggers translation #2
        concreteContext.inputText = AttributedString("Goodbye\n\nWorld")
        #expect(observationFireCount == 4)
        let updatedDelivered = readTrackedInput()
        if let toTranslate = syncState.sync(incomingRawText: updatedDelivered) {
            viewModel.translate(inputText: toTranslate, model: model, language: "Chinese (Mandarin, Simplified)", structured: false)
            await viewModel.waitForCurrentTranslation()
        }
        #expect(syncState.activeInputText == "Goodbye\nWorld")
        #expect(recordedUserInputs() == ["Hello\nWorld", "Goodbye\nWorld"])
    }

    private func makeCloudModel(capabilities: Set<ModelCapabilities>) -> CloudModel {
        CloudModel(
            deviceId: "unit-test",
            objectId: "cloud-model-test",
            model_identifier: "gpt-test",
            endpoint: "https://api.example.com/v1/chat/completions",
            capabilities: capabilities,
            name: "Test Cloud Model",
        )
    }

    private func makeToolCall(id: String, json: String) -> ToolRequest {
        let envelope: [String: String] = [
            "id": id,
            "name": TranslationProviderModel.outputTranslationToolName,
            "args": json,
        ]
        let data = try! JSONSerialization.data(withJSONObject: envelope)
        return try! JSONDecoder().decode(ToolRequest.self, from: data)
    }
}
