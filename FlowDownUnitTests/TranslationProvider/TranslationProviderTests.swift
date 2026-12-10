@testable import ChatClientKit
import Combine
@preconcurrency @testable import FlowDown
import Foundation
import Observation
import os
@preconcurrency import Storage
import Testing

private protocol MockTranslationContext: Observable { var inputText: AttributedString? { get } }

@Observable
private final class ObservableMockTranslationContext: MockTranslationContext {
    var inputText: AttributedString?
    init(inputText: AttributedString? = nil) { self.inputText = inputText }
}

@MainActor
struct TranslationProviderTests {
    @Test
    func `structured off sends no tools streams plain text and copies plain result`() async throws {
        let terminator = ChatClientConstants.additionalTerminatingTokens.first ?? ""
        let (viewModel, spy) = await runTranslation([.text("你好，"), .text("**世界**"), .text(terminator)], input: "Hello, **world**", model: cloud(), structured: false)
        let request = try #require(spy.receivedBodies.first)
        #expect(request.tools == nil && request.toolChoice == nil && !viewModel.activeModeIsStructured && viewModel.translationError == nil)
        #expect(viewModel.translationPlainResult == "你好，**世界**" && viewModel.translationSegmentedResult.isEmpty && viewModel.copyableResult == "你好，**世界**")
    }

    @Test
    func `structured on forces output_translation ignores plain text and appends multiple tool chunks`() async throws {
        let chunks: [ChatResponseChunk] = [
            .text("This assistant text must be ignored"),
            .tool(toolCall("call-1", #"{"segments":[{"input":"Line 1","translated":"第一行"}]}"#)),
            .text("More ignored text"),
            .tool(toolCall("call-2", #"{"segments":[{"input":"Line 2","translated":"第二行"},{"input":"Line 3","translated":"第三行"}]}"#)),
            .tool(toolCall("call-3", #"{"input":"Line 4","translated":"第四行"}"#)),
        ]
        let (viewModel, spy) = await runTranslation(chunks, input: "Line 1\nLine 2\nLine 3\nLine 4", model: .privateCloudCompute, structured: true)
        let request = try #require(spy.receivedBodies.first)
        #expect(request.model == PrivateCloudComputeIdentity.modelIdentifier && request.tools?.count == 1)
        #expect(request.toolChoice == .function(name: TranslationProviderModel.outputTranslationToolName))
        #expect(viewModel.activeModeIsStructured && viewModel.translationError == nil && viewModel.translationPlainResult.isEmpty)
        #expect(viewModel.translationSegmentedResult.map(\.input) == ["Line 1", "Line 2", "Line 3", "Line 4"])
        #expect(viewModel.translationSegmentedResult.map(\.translated) == ["第一行", "第二行", "第三行", "第四行"])
        #expect(viewModel.copyableResult == "第一行\n第二行\n第三行\n第四行")
    }

    @Test
    func `structured on errors without tool chunks and degrades when model lacks tools`() async throws {
        let (errored, _) = await runTranslation([.text("Plain text that should never be shown in structured mode")], input: "Hello", model: cloud(), language: "Japanese", structured: true)
        #expect(errored.translationPlainResult.isEmpty && errored.translationSegmentedResult.isEmpty)
        let error = try #require(errored.translationError)
        #expect(error.localizedDescription == String(localized: "The model did not return structured translation chunks."))

        let (degraded, spy) = await runTranslation([.text("纯译文输出")], input: "Plain translation output", model: cloud([]), structured: true)
        let request = try #require(spy.receivedBodies.first)
        #expect(request.tools == nil && request.toolChoice == nil && !degraded.activeModeIsStructured && degraded.translationError == nil)
        #expect(degraded.translationPlainResult == "纯译文输出")
    }

    @Test
    func `translate reads structuredTranslationProvider dynamically on each request`() async {
        var settingEnabled = false
        let call = toolCall("call-dyn", #"{"segments":[{"input":"Hello","translated":"你好"}]}"#)
        let spy = ChatServiceSpy(streamHandler: { body in AnyAsyncSequence(makeResponseStream(body.tools != nil ? [.tool(call)] : [.text("你好")])) })
        let viewModel = TranslationProviderModel(serviceFactory: { _ in spy }, additionalPromptProvider: { "" }, structuredTranslationProvider: { settingEnabled })

        func runOnce() async {
            viewModel.translate(inputText: "Hello", model: .privateCloudCompute, language: "Chinese (Mandarin, Simplified)")
            await viewModel.waitForCurrentTranslation()
        }

        await runOnce()
        #expect(!viewModel.activeModeIsStructured && viewModel.translationPlainResult == "你好" && spy.receivedBodies.first?.tools == nil)

        settingEnabled = true
        await runOnce()
        #expect(viewModel.activeModeIsStructured && viewModel.translationSegmentedResult.map(\.translated) == ["你好"] && spy.receivedBodies.last?.tools?.count == 1)
    }

    @Test
    func `errorState emits only when error changes and stays quiet during streaming chunks`() async {
        let shouldFail = OSAllocatedUnfairLock(initialState: false)
        let spy = ChatServiceSpy(streamHandler: { _ in
            if shouldFail.withLock({ $0 }) { throw NSError(domain: "TestError", code: 1, userInfo: [NSLocalizedDescriptionKey: "Transient failure"]) }
            return AnyAsyncSequence(makeResponseStream([.text("Chunk 1 "), .text("Chunk 2 "), .text("Chunk 3 "), .text("Chunk 4")]))
        })
        let viewModel = TranslationProviderModel(serviceFactory: { _ in spy }, additionalPromptProvider: { "" })
        var changeCount = 0
        let cancellable = viewModel.errorState.objectWillChange.sink { changeCount += 1 }
        defer { cancellable.cancel() }

        func runOnce() async {
            viewModel.translate(inputText: "Hello", model: cloud(), language: "Chinese (Mandarin, Simplified)", structured: false)
            await viewModel.waitForCurrentTranslation()
        }

        await runOnce()
        #expect(viewModel.errorState.message == nil && changeCount == 0)
        shouldFail.withLock { $0 = true }
        await runOnce()
        #expect(viewModel.errorState.message == "Transient failure" && changeCount == 1)
        shouldFail.withLock { $0 = false }
        await runOnce()
        #expect(viewModel.errorState.message == nil && changeCount == 2)
    }

    @Test
    func `scanTranslationModels PCC error mapping and FoundationModels schema behave as expected`() throws {
        let pccOnly = scanTranslationModels(cloudModels: [], privateCloudComputeEnabled: true, privateCloudComputeAvailable: true)
        #expect(pccOnly == [.privateCloudCompute] && pccOnly.first?.displayName == "Apple Intelligence PCC" && pccOnly.first?.supportsTools == true)
        #expect(scanTranslationModels(cloudModels: [], privateCloudComputeEnabled: false, privateCloudComputeAvailable: true).isEmpty)
        #expect(scanTranslationModels(cloudModels: [], privateCloudComputeEnabled: true, privateCloudComputeAvailable: false).isEmpty)

        for (reason, disabled) in [(PrivateCloudComputeUnavailableReason.systemNotReady, true), (.deviceNotEligible, false)] {
            let mapped = TranslationProviderModel.mappedError(for: PrivateCloudComputeUnavailableError(reason: reason), model: .privateCloudCompute, appleIntelligenceDisabled: disabled)
            #expect(mapped.localizedDescription == PrivateCloudComputePresentation.failureText(for: .unavailable(reason), appleIntelligenceDisabled: disabled))
        }

        guard #available(iOS 26.0, macCatalyst 26.0, *) else { return }
        guard case let .function(name, _, parameters, _) = TranslationProviderModel.outputTranslationTool else {
            Issue.record("Expected outputTranslationTool to be a function tool")
            return
        }
        #expect(name == TranslationProviderModel.outputTranslationToolName)
        let schema = try AppleIntelligenceToolSchema.makeGenerationSchema(from: parameters)
        #expect(!String(describing: schema).isEmpty)
        let conversion = try AppleIntelligenceToolProxy.makeProxies(from: [TranslationProviderModel.outputTranslationTool], toolChoice: .function(name: TranslationProviderModel.outputTranslationToolName))
        #expect(conversion.tools.count == 1 && conversion.skipped.isEmpty)
    }

    @Test
    func `input sync normalizes deduplicates preserves active text and tracks observable context`() async {
        var emptyStart = TranslationInputSyncState(initialRawInputText: "")
        #expect(emptyStart.activeInputText.isEmpty && emptyStart.sync(incomingRawText: "") == nil && emptyStart.activeInputText.isEmpty)
        #expect(emptyStart.sync(incomingRawText: "  Hello\n\n\nWorld  \n") == "Hello\nWorld")
        #expect(emptyStart.activeInputText == "Hello\nWorld" && emptyStart.lastTriggeredInputText == "Hello\nWorld")

        var lateEmpty = TranslationInputSyncState(initialRawInputText: "Hello\n\nWorld")
        #expect(lateEmpty.activeInputText == "Hello\nWorld" && lateEmpty.sync(incomingRawText: "Hello\n\nWorld") == "Hello\nWorld")
        for blank in ["", "   \n\n  "] { #expect(lateEmpty.sync(incomingRawText: blank) == nil && lateEmpty.activeInputText == "Hello\nWorld") }

        var dedup = TranslationInputSyncState(initialRawInputText: "")
        #expect(dedup.sync(incomingRawText: "Hello\n\nWorld") == "Hello\nWorld")
        for duplicate in ["  Hello\n\n\nWorld  ", "Hello\nWorld", "", "Hello\n\nWorld"] { #expect(dedup.sync(incomingRawText: duplicate) == nil) }
        #expect(dedup.activeInputText == "Hello\nWorld")

        var changing = TranslationInputSyncState(initialRawInputText: "First selection")
        #expect(changing.sync(incomingRawText: "First selection") == "First selection")
        #expect(changing.sync(incomingRawText: "  Second\n\nselection  ") == "Second\nselection")
        #expect(changing.activeInputText == "Second\nselection" && changing.lastTriggeredInputText == "Second\nselection")
        #expect(changing.sync(incomingRawText: "Second\nselection") == nil)

        let concrete = ObservableMockTranslationContext(inputText: nil)
        let existential: any MockTranslationContext = concrete
        let spy = ChatServiceSpy(streamHandler: { _ in AnyAsyncSequence(makeResponseStream([.text("已翻译")])) })
        let viewModel = TranslationProviderModel(serviceFactory: { _ in spy }, additionalPromptProvider: { "" })
        var syncState = TranslationInputSyncState(initialRawInputText: TranslationProviderView.extractInputText(from: existential.inputText))
        let observationFireCount = OSAllocatedUnfairLock(initialState: 0)

        func recordedInputs() -> [String] {
            spy.receivedBodies.compactMap { body in
                guard let last = body.messages.last, case let .user(.parts(parts), _) = last,
                      let first = parts.first, case let .text(text) = first
                else { return nil }
                return text
            }
        }
        func readTracked() -> String {
            withObservationTracking { TranslationProviderView.extractInputText(from: existential.inputText) } onChange: { observationFireCount.withLock { $0 += 1 } }
        }
        func deliver(_ next: String?) async {
            concrete.inputText = next.map { AttributedString($0) }
            if let toTranslate = syncState.sync(incomingRawText: readTracked()) {
                viewModel.translate(inputText: toTranslate, model: cloud([]), language: "Chinese (Mandarin, Simplified)", structured: false)
                await viewModel.waitForCurrentTranslation()
            }
        }

        let initialRaw = readTracked()
        #expect(syncState.activeInputText.isEmpty && initialRaw.isEmpty && syncState.sync(incomingRawText: initialRaw) == nil && recordedInputs().isEmpty)
        await deliver("Hello\n\nWorld")
        #expect(observationFireCount.withLock { $0 } == 1 && syncState.activeInputText == "Hello\nWorld" && recordedInputs() == ["Hello\nWorld"] && viewModel.translationPlainResult == "已翻译")
        await deliver(nil)
        #expect(observationFireCount.withLock { $0 } == 2 && syncState.activeInputText == "Hello\nWorld" && recordedInputs() == ["Hello\nWorld"] && viewModel.translationPlainResult == "已翻译")
        await deliver("  Hello\n\n\nWorld  ")
        #expect(observationFireCount.withLock { $0 } == 3 && recordedInputs() == ["Hello\nWorld"])
        await deliver("Goodbye\n\nWorld")
        #expect(observationFireCount.withLock { $0 } == 4 && syncState.activeInputText == "Goodbye\nWorld" && recordedInputs() == ["Hello\nWorld", "Goodbye\nWorld"])
    }

    private func runTranslation(
        _ chunks: [ChatResponseChunk], input: String, model: TranslationModelOption,
        language: String = "Chinese (Mandarin, Simplified)", structured: Bool,
    ) async -> (TranslationProviderModel, ChatServiceSpy) {
        let spy = ChatServiceSpy(streamHandler: { _ in AnyAsyncSequence(makeResponseStream(chunks)) })
        let viewModel = TranslationProviderModel(serviceFactory: { _ in spy }, additionalPromptProvider: { "" })
        viewModel.translate(inputText: input, model: model, language: language, structured: structured)
        await viewModel.waitForCurrentTranslation()
        return (viewModel, spy)
    }

    private func cloud(_ capabilities: Set<ModelCapabilities> = [.tool]) -> TranslationModelOption {
        .cloud(CloudModel(deviceId: "unit-test", objectId: "cloud-model-test", model_identifier: "gpt-test", endpoint: "https://api.example.com/v1/chat/completions", capabilities: capabilities, name: "Test Cloud Model"))
    }

    private func toolCall(_ id: String, _ json: String) -> ToolRequest {
        ToolRequest(id: id, name: TranslationProviderModel.outputTranslationToolName, args: json)
    }
}
