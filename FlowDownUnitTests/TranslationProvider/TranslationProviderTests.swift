@testable import ChatClientKit
import Combine
@preconcurrency @testable import FlowDown
import Foundation
@preconcurrency import Storage
import Testing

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
