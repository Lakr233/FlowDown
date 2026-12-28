@testable import ChatClientKit
import Combine
@preconcurrency @testable import FlowDown
import Foundation
import Observation
import os
@preconcurrency import Storage
import Testing
import UIKit

private protocol MockTranslationContext: Observable { var inputText: AttributedString? { get } }
@Observable
private final class ObservableMockTranslationContext: MockTranslationContext {
    var inputText: AttributedString?
    init(inputText: AttributedString? = nil) { self.inputText = inputText }
}

private struct TestSSEEvent: EVEvent {
    var id, event, data, time: String?
    var other: [String: String]?
}

private final class LiveSSEEventSource: EventSourceProducing, @unchecked Sendable {
    private let stream: AsyncStream<EventSource.EventType>
    private let continuation: AsyncStream<EventSource.EventType>.Continuation
    init() {
        var captured: AsyncStream<EventSource.EventType>.Continuation!
        stream = AsyncStream { captured = $0 }
        continuation = captured
    }
    func send(_ data: String) { continuation.yield(.event(TestSSEEvent(data: data))) }
    func finish() {
        continuation.yield(.closed)
        continuation.finish()
    }
    func makeDataTask(for _: URLRequest) -> EventStreamTask { StreamTask(stream: stream) }
    private struct StreamTask: EventStreamTask {
        let stream: AsyncStream<EventSource.EventType>
        func events() -> AsyncStream<EventSource.EventType> { stream }
    }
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
        #expect(request.model == PrivateCloudComputeIdentity.modelIdentifier && request.tools?.count == 1 && request.toolChoice == .function(name: TranslationProviderModel.outputTranslationToolName))
        #expect(viewModel.activeModeIsStructured && viewModel.translationError == nil && viewModel.translationPlainResult.isEmpty)
        #expect(viewModel.translationSegmentedResult.map(\.input) == ["Line 1", "Line 2", "Line 3", "Line 4"])
        #expect(viewModel.translationSegmentedResult.map(\.translated) == ["第一行", "第二行", "第三行", "第四行"] && viewModel.copyableResult == "第一行\n第二行\n第三行\n第四行")
    }

    @Test
    func `structured on errors without tool chunks and degrades when model lacks tools`() async throws {
        let (errored, _) = await runTranslation([.text("Plain text that should never be shown in structured mode")], input: "Hello", model: cloud(), language: "Japanese", structured: true)
        #expect(errored.translationPlainResult.isEmpty && errored.translationSegmentedResult.isEmpty)
        #expect(try #require(errored.translationError).localizedDescription == String(localized: "The model did not return structured translation chunks."))

        let (degraded, spy) = await runTranslation([.text("纯译文输出")], input: "Plain translation output", model: cloud([]), structured: true)
        let request = try #require(spy.receivedBodies.first)
        #expect(request.tools == nil && request.toolChoice == nil && !degraded.activeModeIsStructured && degraded.translationError == nil && degraded.translationPlainResult == "纯译文输出")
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
        #expect(pccOnly == [.privateCloudCompute] && pccOnly.first?.displayName == "Private Cloud Compute" && pccOnly.first?.supportsTools == true)
        #expect(scanTranslationModels(cloudModels: [], privateCloudComputeEnabled: false, privateCloudComputeAvailable: true).isEmpty)
        #expect(scanTranslationModels(cloudModels: [], privateCloudComputeEnabled: true, privateCloudComputeAvailable: false).isEmpty)
        for (reason, disabled) in [(PrivateCloudComputeUnavailableReason.systemNotReady, true), (.deviceNotEligible, false)] {
            let mapped = TranslationProviderModel.mappedError(for: PrivateCloudComputeUnavailableError(reason: reason), model: .privateCloudCompute, appleIntelligenceDisabled: disabled)
            #expect(mapped.localizedDescription == PrivateCloudComputePresentation.failureText(for: .unavailable(reason), appleIntelligenceDisabled: disabled))
        }
        guard #available(iOS 26.0, macCatalyst 26.0, *) else { return }
        guard case let .function(name, _, parameters, _) = TranslationProviderModel.outputTranslationTool else {
            Issue.record("Expected function tool")
            return
        }
        #expect(try name == TranslationProviderModel.outputTranslationToolName && !String(describing: AppleIntelligenceToolSchema.makeGenerationSchema(from: parameters)).isEmpty)
        let conversion = try AppleIntelligenceToolProxy.makeProxies(from: [TranslationProviderModel.outputTranslationTool], toolChoice: .function(name: TranslationProviderModel.outputTranslationToolName))
        #expect(conversion.tools.count == 1 && conversion.skipped.isEmpty)
    }

    @Test
    func `CloudModel and ModelContextServer plist wire formats decode cleanly without database bindings`() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tp-plist-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let completionsModel = CloudModel(
            deviceId: "dev-tp",
            objectId: "MODEL-COMPLETIONS-1",
            model_identifier: "deepseek-chat",
            model_list_endpoint: "https://api.deepseek.com/v1/models",
            creation: Date(timeIntervalSince1970: 1_765_000_000),
            endpoint: "https://api.deepseek.com/v1/chat/completions",
            token: "sk-tp-secret",
            headers: ["X-Custom": "alpha", "Authorization": "Bearer custom"],
            bodyFields: #"{"top_p":0.9}"#,
            context: .long_100k,
            capabilities: [.tool, .visual, .preservedThinking],
            comment: "Primary translation model",
            name: "DeepSeek Chat",
            response_format: .chatCompletions
        )
        let responsesModel = CloudModel(
            deviceId: "dev-tp",
            objectId: "MODEL-RESPONSES-2",
            model_identifier: "gpt-5",
            endpoint: "https://api.openai.com/v1/responses",
            token: "sk-resp-secret",
            headers: ["OpenAI-Beta": "responses=v1"],
            context: .long_200k,
            capabilities: [.tool, .developerRole, .auditory],
            comment: "Responses API model",
            name: "GPT-5",
            response_format: .responses
        )

        let binaryEncoder = PropertyListEncoder()
        binaryEncoder.outputFormat = .binary
        try binaryEncoder.encode(completionsModel).write(to: dir.appendingPathComponent("01-completions.plist"))

        let xmlEncoder = PropertyListEncoder()
        xmlEncoder.outputFormat = .xml
        try xmlEncoder.encode(responsesModel).write(to: dir.appendingPathComponent("02-responses.plist"))

        // Minimal legacy plist missing newer fields (`bodyFields`, `response_format`, `name`, `temperature_preference`, `removed`, `modified`).
        let legacyPlistDict: [String: Any] = [
            "objectId": "MODEL-LEGACY-3",
            "deviceId": "dev-old",
            "model_identifier": "gpt-4o-mini",
            "model_list_endpoint": "$INFERENCE_ENDPOINT$/../../models",
            "creation": Date(timeIntervalSince1970: 1_750_000_000),
            "endpoint": "https://api.example.com/v1/chat/completions",
            "token": "sk-legacy",
            "headers": ["X-Legacy": "1"],
            "capabilities": ["tool"],
            "context": 32000,
            "comment": "Legacy export",
        ]
        let legacyData = try PropertyListSerialization.data(fromPropertyList: legacyPlistDict, format: .xml, options: 0)
        try legacyData.write(to: dir.appendingPathComponent("03-legacy.plist"))

        let scanned = scanCloudModels(directory: dir)
        #expect(scanned.count == 3)

        let decodedCompletions = try #require(scanned.first { $0.objectId == "MODEL-COMPLETIONS-1" })
        #expect(decodedCompletions.model_identifier == "deepseek-chat")
        #expect(decodedCompletions.endpoint == "https://api.deepseek.com/v1/chat/completions")
        #expect(decodedCompletions.token == "sk-tp-secret")
        #expect(decodedCompletions.headers == ["X-Custom": "alpha", "Authorization": "Bearer custom"])
        #expect(decodedCompletions.bodyFields == #"{"top_p":0.9}"#)
        #expect(decodedCompletions.capabilities == [.tool, .visual, .preservedThinking])
        #expect(decodedCompletions.context == .long_100k)
        #expect(decodedCompletions.name == "DeepSeek Chat")
        #expect(decodedCompletions.response_format == .chatCompletions)

        let decodedResponses = try #require(scanned.first { $0.objectId == "MODEL-RESPONSES-2" })
        #expect(decodedResponses.response_format == .responses)
        #expect(decodedResponses.capabilities == [.tool, .developerRole, .auditory])
        #expect(decodedResponses.context == .long_200k)

        let decodedLegacy = try #require(scanned.first { $0.objectId == "MODEL-LEGACY-3" })
        #expect(decodedLegacy.model_identifier == "gpt-4o-mini")
        #expect(decodedLegacy.bodyFields.isEmpty)
        #expect(decodedLegacy.name.isEmpty)
        #expect(decodedLegacy.response_format == .chatCompletions)
        #expect(decodedLegacy.capabilities == [.tool])

        let options = scanTranslationModels(cloudModels: scanned, privateCloudComputeEnabled: false, privateCloudComputeAvailable: false)
        #expect(options.count == 3)
        #expect(options.first { $0.id == "MODEL-COMPLETIONS-1" }?.displayName == "DeepSeek Chat")
        #expect(options.first { $0.id == "MODEL-RESPONSES-2" }?.usesDeveloperRole == true)
        #expect(options.first { $0.id == "MODEL-LEGACY-3" }?.displayName == "gpt-4o-mini")

        // Verify ModelContextServer `.fdmcp` V2 & V1 compatibility decoding too.
        let mcpV2 = ModelContextServer(
            name: "Docs MCP",
            comment: "Search docs",
            type: .http,
            endpoint: "https://mcp.example.com",
            header: "Authorization: Bearer mcp-key",
            timeout: 45,
            isEnabled: true,
            toolsEnabled: .init(value: ["search": true, "delete": false]),
            capabilities: StringArrayCodable(["tools", "resources"])
        )
        let encodedV2 = try PropertyListEncoder().encode(mcpV2)
        let decodedV2 = try ModelContextServer.decodeCompatible(from: encodedV2)
        #expect(decodedV2.objectId == mcpV2.objectId)
        #expect(decodedV2.name == "Docs MCP")
        #expect(decodedV2.toolsEnabled.value == ["search": true, "delete": false])
        #expect(decodedV2.capabilities.array == ["tools", "resources"])

        let mcpV1Dict: [String: Any] = [
            "id": "MCP-V1-LEGACY",
            "name": "Legacy MCP",
            "comment": "v1 export",
            "type": "http",
            "endpoint": "https://legacy.mcp.example.com",
            "header": "",
            "timeout": 30,
            "isEnabled": true,
            "toolsEnabled": ["value": ["fetch": true]],
            "templateEnabled": ["value": [:]],
            "resourcesEnabled": ["value": [:]],
            "connectionStatus": "connected",
            "capabilities": ["array": ["tools"]],
        ]
        let encodedV1 = try PropertyListSerialization.data(fromPropertyList: mcpV1Dict, format: .xml, options: 0)
        let decodedV1 = try ModelContextServer.decodeCompatible(from: encodedV1)
        #expect(decodedV1.objectId == "MCP-V1-LEGACY")
        #expect(decodedV1.name == "Legacy MCP")
        #expect(decodedV1.type == .http)
        #expect(decodedV1.toolsEnabled.value == ["fetch": true])
        #expect(decodedV1.capabilities.array == ["tools"])
    }

    @Test
    func `input sync normalizes deduplicates preserves active text and tracks observable context`() async {
        var emptyStart = TranslationInputSyncState(initialRawInputText: "")
        #expect(emptyStart.activeInputText.isEmpty && emptyStart.sync(incomingRawText: "") == nil && emptyStart.sync(incomingRawText: "  Hello\n\n\nWorld  \n") == "Hello\nWorld")
        var lateEmpty = TranslationInputSyncState(initialRawInputText: "Hello\n\nWorld")
        #expect(lateEmpty.sync(incomingRawText: "Hello\n\nWorld") == "Hello\nWorld")
        for blank in ["", "   \n\n  "] { #expect(lateEmpty.sync(incomingRawText: blank) == nil && lateEmpty.activeInputText == "Hello\nWorld") }
        var dedup = TranslationInputSyncState(initialRawInputText: "")
        #expect(dedup.sync(incomingRawText: "Hello\n\nWorld") == "Hello\nWorld")
        for dup in ["  Hello\n\n\nWorld  ", "Hello\nWorld", "", "Hello\n\nWorld"] { #expect(dedup.sync(incomingRawText: dup) == nil) }
        var changing = TranslationInputSyncState(initialRawInputText: "First selection")
        #expect(changing.sync(incomingRawText: "First selection") == "First selection" && changing.sync(incomingRawText: "  Second\n\nselection  ") == "Second\nselection" && changing.sync(incomingRawText: "Second\nselection") == nil)

        let concrete = ObservableMockTranslationContext(inputText: nil)
        let existential: any MockTranslationContext = concrete
        let spy = ChatServiceSpy(streamHandler: { _ in AnyAsyncSequence(makeResponseStream([.text("已翻译")])) })
        let viewModel = TranslationProviderModel(serviceFactory: { _ in spy }, additionalPromptProvider: { "" })
        var syncState = TranslationInputSyncState(initialRawInputText: TranslationProviderView.extractInputText(from: existential.inputText))
        let observationFireCount = OSAllocatedUnfairLock(initialState: 0)
        func recordedInputs() -> [String] { spy.receivedBodies.compactMap { if case let .user(.parts(parts), _)? = $0.messages.last, case let .text(text)? = parts.first { text } else { nil } } }
        func readTracked() -> String { withObservationTracking { TranslationProviderView.extractInputText(from: existential.inputText) } onChange: { observationFireCount.withLock { $0 += 1 } } }
        func deliver(_ next: String?) async {
            concrete.inputText = next.map { AttributedString($0) }
            if let text = syncState.sync(incomingRawText: readTracked()) {
                viewModel.translate(inputText: text, model: cloud([]), language: "Chinese (Mandarin, Simplified)", structured: false)
                await viewModel.waitForCurrentTranslation()
            }
        }
        #expect(syncState.sync(incomingRawText: readTracked()) == nil && recordedInputs().isEmpty)
        await deliver("Hello\n\nWorld")
        #expect(observationFireCount.withLock { $0 } == 1 && recordedInputs() == ["Hello\nWorld"] && viewModel.translationPlainResult == "已翻译")
        await deliver(nil)
        await deliver("  Hello\n\n\nWorld  ")
        #expect(observationFireCount.withLock { $0 } == 3 && recordedInputs() == ["Hello\nWorld"])
        await deliver("Goodbye\n\nWorld")
        #expect(observationFireCount.withLock { $0 } == 4 && recordedInputs() == ["Hello\nWorld", "Goodbye\nWorld"])
    }

    @Test
    func `incremental parser and accumulator stream escapes surrogate pairs single objects and multi-call reconciliation`() throws {
        var parser = IncrementalTranslationSegmentParser()
        let payload = #"  {"meta":{"ignored":[1,true,null,"x"]},"segments":[{"extra":42,"input":"Line \"1\"\n\\/\t","translated":"\u4F60\u597D \uD83D\uDE00"},{"translated":"第二\b\f\r行","input":"Line 2"}]}"#
        var (firstID, secondID, sawPartialFirst, sawPartialSecond): (UUID?, UUID?, Bool, Bool) = (nil, nil, false, false)
        for ch in payload {
            parser.append(String(ch))
            let current = parser.segments
            for seg in current { #expect(!seg.translated.contains("\u{FFFD}")) }
            if let first = current.first {
                if let id = firstID { #expect(first.id == id) } else { firstID = first.id }
                if first.input == "Line \"1\"\n\\/\t", first.translated == "你" { sawPartialFirst = true }
            }
            if current.count == 2 {
                if let id = secondID { #expect(current[1].id == id) } else { secondID = current[1].id }
                if current[1].translated == "第二", current[1].input.isEmpty { sawPartialSecond = true }
            }
        }
        #expect(sawPartialFirst && sawPartialSecond && parser.segments.map(\.input) == ["Line \"1\"\n\\/\t", "Line 2"] && parser.segments.map(\.translated) == ["你好 😀", "第二\u{08}\u{0C}\r行"])

        var single = IncrementalTranslationSegmentParser()
        var singleID: UUID?
        for piece in ["{\"in", "put\":\"Sol", "o\",\"trans", "lated\":\"单独\\uD83D", "\\uDE80\"}"] {
            single.append(piece)
            if let first = single.segments.first {
                if let id = singleID { #expect(first.id == id) } else { singleID = first.id }
            }
        }
        #expect(single.segments.count == 1 && single.segments[0].input == "Solo" && single.segments[0].translated == "单独🚀")
        var lone = IncrementalTranslationSegmentParser()
        lone.append(#"{"input":"x","translated":"\uD83Dabc"}"#)
        #expect(lone.segments.first?.translated == "\u{FFFD}abc")

        var acc = TranslationSegmentStreamAccumulator()
        let firstChanged = acc.consume(.init(key: "k1", callID: "call-1", payload: .delta(#"{"segments":[{"input":"One","translated":"一"#)))
        #expect(firstChanged)
        let id1 = try #require(acc.segments.first?.id)
        let closeChanged = acc.consume(.init(key: "k1", callID: "call-1", payload: .delta(#""}]}"#)))
        let reconcileSame = acc.reconcile(callID: "call-1", arguments: #"{"segments":[{"input":"One","translated":"一"}]}"#)
        let secondChanged = acc.consume(.init(key: "k2", callID: "call-2", payload: .delta(#"{"segments":[{"input":"Two","translated":"二"}]}"#)))
        #expect(!closeChanged && !reconcileSame && secondChanged)
        let id2 = acc.segments[1].id
        _ = acc.reconcile(callID: "call-2", arguments: #"{"segments":[{"input":"Two","translated":"二！"}]}"#)
        #expect(acc.segments.map(\.id) == [id1, id2] && acc.segments.map(\.translated) == ["一", "二！"])
    }

    @Test(arguments: [CloudModel.ResponseFormat.chatCompletions, .responses])
    func `cloud SSE streams output_translation incrementally before completion without duplicating`(format: CloudModel.ResponseFormat) async throws {
        let sse = LiveSSEEventSource()
        let viewModel = TranslationProviderModel(eventSourceFactory: sse, additionalPromptProvider: { "" })
        viewModel.translate(inputText: "Hello\nSecond", model: cloud([.tool], format: format), language: "Chinese (Mandarin, Simplified)", structured: true)

        switch format {
        case .chatCompletions:
            sse.send(Self.completionsDelta(0, id: "call-other", name: "other_tool", args: #"{"segments":[{"input":"Wrong","translated":"错"}]}"#))
            sse.send(Self.completionsDelta(1, id: "call-tr-1", name: "output_translation", args: #"{"segments":[{"input":"Hello","translated":"你"#))
        case .responses:
            sse.send(#"{"type":"response.output_item.added","output_index":0,"item":{"id":"fc_1","type":"function_call","call_id":"call_resp_1","name":"output_translation","arguments":""}}"#)
            sse.send(Self.encodeJSON(["type": "response.function_call_arguments.delta", "item_id": "fc_1", "output_index": 0, "delta": #"{"segments":[{"input":"Hello","translated":"你"#]))
        }
        #expect(await waitUntil { viewModel.translationSegmentedResult.count == 1 && viewModel.translationSegmentedResult[0].translated == "你" })
        #expect(viewModel.isTranslating)
        let firstID = try #require(viewModel.translationSegmentedResult.first?.id)

        let secondPart = #"好，世界"},{"input":"Second","translated":"第二句"}]}"#
        switch format {
        case .chatCompletions:
            sse.send(Self.completionsDelta(1, id: nil, name: nil, args: secondPart))
            sse.send(Self.completionsDelta(2, id: "call-tr-2", name: "output_translation", args: #"{"segments":[{"input":"Third","translated":"第三句"}]}"#))
            #expect(await waitUntil { viewModel.translationSegmentedResult.count == 3 })
            sse.send("[DONE]")
        case .responses:
            sse.send(Self.encodeJSON(["type": "response.function_call_arguments.delta", "item_id": "fc_1", "output_index": 0, "delta": secondPart]))
            #expect(await waitUntil { viewModel.translationSegmentedResult.count == 2 && viewModel.translationSegmentedResult[1].translated == "第二句" })
            sse.send(Self.encodeJSON(["type": "response.function_call_arguments.done", "item_id": "fc_1", "output_index": 0, "arguments": #"{"segments":[{"input":"Hello","translated":"你好，世界"},{"input":"Second","translated":"第二句"}]}"#]))
            sse.send(#"{"type":"response.completed","response":{"id":"resp_1","status":"completed"}}"#)
        }
        let expectedIDs = viewModel.translationSegmentedResult.map(\.id)
        #expect(viewModel.isTranslating && expectedIDs.first == firstID)

        sse.finish()
        await viewModel.waitForCurrentTranslation()
        let expected = format == .chatCompletions ? ["你好，世界", "第二句", "第三句"] : ["你好，世界", "第二句"]
        #expect(!viewModel.isTranslating && viewModel.translationError == nil && viewModel.translationSegmentedResult.map(\.id) == expectedIDs)
        #expect(viewModel.translationSegmentedResult.map(\.translated) == expected && viewModel.copyableResult == expected.joined(separator: "\n"))
    }

    @Test
    func `UIKit view controller handles layout menus retry copy error banner and live input sync`() async throws {
        let suiteName = "wiki.qaq.fd.tp.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let (modelA, modelB) = (cloud([.tool], id: "model-a", name: "Model Alpha"), cloud([.tool], id: "model-b", name: "Model Beta"))
        let shouldFail = OSAllocatedUnfairLock(initialState: false)
        let spy = ChatServiceSpy(streamHandler: { body in
            if shouldFail.withLock({ $0 }) { throw NSError(domain: "TestError", code: 500, userInfo: [NSLocalizedDescriptionKey: "Service unavailable"]) }
            return AnyAsyncSequence(makeResponseStream([.text("Translated by \(body.model ?? "")")]))
        })
        var finishCount = 0
        let vc = TranslationProviderViewController(
            inputText: "", availableModels: [modelA, modelB], serviceFactory: { _ in spy },
            additionalPromptProvider: { "" }, structuredTranslationProvider: { false }, defaults: defaults, onFinish: { finishCount += 1 }
        )
        vc.loadViewIfNeeded()
        vc.view.frame = CGRect(x: 0, y: 0, width: 390, height: 520)
        vc.view.layoutIfNeeded()

        #expect(vc.resultListView.isHidden && vc.emptyStateLabel.text == String(localized: "Please select text to translate") && !vc.retryButton.isEnabled && vc.dividerView.alpha == 0 && vc.copyButton.frame.height == 44)
        #expect([vc.modelMenuButton, vc.languageMenuButton, vc.retryButton, vc.copyButton].map(\.accessibilityIdentifier) == ["translation.modelMenuButton", "translation.languageMenuButton", "translation.retryButton", "translation.copyButton"])
        #expect(vc.modelMenuButton.showsMenuAsPrimaryAction && !vc.modelMenuButton.changesSelectionAsPrimaryAction && vc.languageMenuButton.showsMenuAsPrimaryAction && !vc.languageMenuButton.changesSelectionAsPrimaryAction)

        vc.updateIncomingInputText("Hello\n\nUIKit")
        await vc.translationModel.waitForCurrentTranslation()
        vc.resultListView.flushPendingUpdate()
        #expect(!vc.resultListView.isHidden && vc.emptyStateLabel.isHidden && vc.retryButton.isEnabled && vc.dividerView.alpha == 1 && vc.translationModel.translationPlainResult == "Translated by gpt-test" && vc.resultListView.entries.count == 1)

        let initialModelMenu = try #require(vc.modelMenuButton.menu)
        let initialLanguageMenu = try #require(vc.languageMenuButton.menu)
        #expect(initialModelMenu.children.first is UIDeferredMenuElement && initialLanguageMenu.children.first is UIDeferredMenuElement)

        vc.selectModel(modelB)
        await vc.translationModel.waitForCurrentTranslation()
        #expect(vc.modelMenuButton.menu === initialModelMenu)
        let modelActions = vc.buildModelMenuActions()
        #expect(defaults.string(forKey: TranslationProviderViewController.selectedModelKey) == modelB.id && vc.captionLabel.text?.hasPrefix("Model Beta - ") == true)
        #expect(modelActions.first { $0.title == "Model Alpha" }?.state == .off && modelActions.first { $0.title == "Model Beta" }?.state == .on)

        let japanese = try #require(CommonTranslationLanguage.allCases.first { $0.rawValue == "日本語" })
        vc.selectLanguage(japanese)
        await vc.translationModel.waitForCurrentTranslation()
        #expect(vc.languageMenuButton.menu === initialLanguageMenu)
        let langActions = vc.buildLanguageMenuActions()
        #expect(defaults.string(forKey: TranslationProviderViewController.selectedLanguageKey) == japanese.localizedDescription && vc.captionLabel.text == "Model Beta - \(japanese.localizedDescription)" && langActions.first { $0.title == japanese.title }?.state == .on)

        let beforeRetry = spy.receivedBodies.count
        vc.retryButton.sendActions(for: .primaryActionTriggered)
        await vc.translationModel.waitForCurrentTranslation()
        #expect(spy.receivedBodies.count == beforeRetry + 1)

        UIPasteboard.general.string = ""
        vc.copyButton.sendActions(for: .primaryActionTriggered)
        #expect(UIPasteboard.general.string == vc.translationModel.copyableResult && finishCount == 1)

        shouldFail.withLock { $0 = true }
        vc.translate()
        await vc.translationModel.waitForCurrentTranslation()
        #expect(!vc.errorLabel.isHidden && vc.errorLabel.text == "Service unavailable")
        shouldFail.withLock { $0 = false }
        vc.translate()
        await vc.translationModel.waitForCurrentTranslation()
        #expect(vc.errorLabel.isHidden && vc.errorLabel.text == nil)

        let noModelVC = TranslationProviderViewController(inputText: "Hello", availableModels: [], defaults: defaults)
        noModelVC.loadViewIfNeeded()
        #expect(noModelVC.resultListView.isHidden && noModelVC.emptyStateLabel.text == String(localized: "No models available for translation. Add a model, sign in to a subscription, or enable Private Cloud Compute in FlowDown."))
    }

    @Test(arguments: [UIUserInterfaceStyle.light, .dark])
    func `UIKit controller renders plain and structured streaming snapshots cleanly`(style: UIUserInterfaceStyle) async throws {
        let snapshotDir = ProcessInfo.processInfo.environment["FLOWDOWN_SNAPSHOT_DIR"]
        if let snapshotDir { try FileManager.default.createDirectory(atPath: snapshotDir, withIntermediateDirectories: true) }
        let suffix = style == .dark ? "dark" : "light"
        let suiteName = "wiki.qaq.fd.tp.snapshot.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(String(localized: "Chinese (Mandarin, Simplified)"), forKey: TranslationProviderViewController.selectedLanguageKey)

        let sse = LiveSSEEventSource()
        let structuredVC = TranslationProviderViewController(
            inputText: "FlowDown rewrites its translation provider in UIKit.", availableModels: [cloud([.tool], id: "gpt-4.1", name: "GPT-4.1")],
            eventSourceFactory: sse, additionalPromptProvider: { "" }, structuredTranslationProvider: { true }, defaults: defaults
        )
        let structuredHost = makePreviewWindow(for: structuredVC, style: style)
        defer { structuredHost.isHidden = true }
        sse.send(Self.completionsDelta(
            0, id: "call-snap", name: "output_translation",
            args: #"{"segments":[{"input":"FlowDown rewrites its translation provider in **UIKit**.","translated":"浮望使用 **UIKit** 重写了翻译扩展，列表滑动更顺滑。"},{"input":"Streaming `output_translation` tool calls appear segment by segment.","translated":"流式解析 `output_translation` 工具调用，译文分段实时呈现。"},{"input":"Scrolling through long documents stays responsive at 120Hz.","translated":"在长文本中快速滚动也能保持 120Hz 丝滑"#
        ))
        #expect(await waitUntil { structuredVC.translationModel.translationSegmentedResult.count == 3 })
        structuredVC.resultListView.flushPendingUpdate()
        structuredHost.layoutIfNeeded()
        structuredVC.resultListView.listView.layoutIfNeeded()
        let entries = structuredVC.resultListView.entries
        #expect(entries.count == 4)
        if case let .segment(_, _, _, sep0, s0) = entries[0], case let .segment(_, _, _, sep1, s1) = entries[1], case let .segment(_, _, _, sep2, s2) = entries[2] {
            #expect(sep0 && !s0 && sep1 && !s1 && !sep2 && s2)
        } else { Issue.record("Expected 3 segment entries followed by loading") }

        let structuredImage = renderLayerImage(of: structuredHost)
        #expect(imageHasVisibleVariance(structuredImage))
        if let snapshotDir, let png = structuredImage.pngData() { try png.write(to: URL(fileURLWithPath: snapshotDir).appendingPathComponent("structured-streaming-\(suffix).png")) }
        sse.send(Self.completionsDelta(0, id: nil, name: nil, args: #"流畅体验。"}]}"#))
        sse.send("[DONE]")
        sse.finish()
        await structuredVC.translationModel.waitForCurrentTranslation()

        let markdown = "**纯 UIKit 翻译视图** 已就绪：\n\n- 基于 `ListViewKit` 与预计算高度缓存，滚动过程零重复测量\n- 通过 `CADisplayLink` 合并高频流式刷新\n- 支持亮色与暗色模式自适应"
        let spy = ChatServiceSpy(streamHandler: { _ in AnyAsyncSequence(makeResponseStream([.text(markdown)])) })
        let plainVC = TranslationProviderViewController(
            inputText: "Pure UIKit translation view is ready.", availableModels: [cloud([.tool], id: "claude", name: "Claude Sonnet")],
            serviceFactory: { _ in spy }, additionalPromptProvider: { "" }, structuredTranslationProvider: { false }, defaults: defaults
        )
        let plainHost = makePreviewWindow(for: plainVC, style: style)
        defer { plainHost.isHidden = true }
        await plainVC.translationModel.waitForCurrentTranslation()
        plainVC.resultListView.flushPendingUpdate()
        plainHost.layoutIfNeeded()
        plainVC.resultListView.listView.layoutIfNeeded()
        let plainImage = renderLayerImage(of: plainHost)
        #expect(imageHasVisibleVariance(plainImage))
        if let snapshotDir, let png = plainImage.pngData() { try png.write(to: URL(fileURLWithPath: snapshotDir).appendingPathComponent("plain-markdown-\(suffix).png")) }
    }

    private func runTranslation(_ chunks: [ChatResponseChunk], input: String, model: TranslationModelOption, language: String = "Chinese (Mandarin, Simplified)", structured: Bool) async -> (TranslationProviderModel, ChatServiceSpy) {
        let spy = ChatServiceSpy(streamHandler: { _ in AnyAsyncSequence(makeResponseStream(chunks)) })
        let viewModel = TranslationProviderModel(serviceFactory: { _ in spy }, additionalPromptProvider: { "" })
        viewModel.translate(inputText: input, model: model, language: language, structured: structured)
        await viewModel.waitForCurrentTranslation()
        return (viewModel, spy)
    }
    private func cloud(_ capabilities: Set<ModelCapabilities> = [.tool], id: String = "cloud-model-test", name: String = "Test Cloud Model", format: CloudModel.ResponseFormat = .chatCompletions) -> TranslationModelOption {
        .cloud(CloudModel(deviceId: "unit-test", objectId: id, model_identifier: "gpt-test", endpoint: format == .responses ? "https://api.example.com/v1/responses" : "https://api.example.com/v1/chat/completions", capabilities: capabilities, name: name, response_format: format))
    }
    private func toolCall(_ id: String, _ json: String) -> ToolRequest { ToolRequest(id: id, name: TranslationProviderModel.outputTranslationToolName, args: json) }
    private func waitUntil(timeout: Duration = .seconds(3), condition: @MainActor () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }
    private func makePreviewWindow(for vc: TranslationProviderViewController, style: UIUserInterfaceStyle) -> UIWindow {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 520))
        (window.overrideUserInterfaceStyle, vc.overrideUserInterfaceStyle, window.backgroundColor, window.rootViewController, window.isHidden) = (style, style, .systemBackground, vc, false)
        vc.loadViewIfNeeded()
        vc.view.frame = window.bounds
        vc.revealContent(animated: false)
        window.layoutIfNeeded()
        return window
    }
    private func renderLayerImage(of view: UIView) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        (format.scale, format.opaque) = (2, true)
        var image: UIImage!
        view.traitCollection.performAsCurrent { image = UIGraphicsImageRenderer(bounds: view.bounds, format: format).image { view.layer.render(in: $0.cgContext) } }
        return image
    }
    private func imageHasVisibleVariance(_ image: UIImage) -> Bool {
        guard let cg = image.cgImage, cg.width > 0, cg.height > 0 else { return false }
        var pixels = [UInt8](repeating: 0, count: cg.width * cg.height * 4)
        guard let ctx = CGContext(data: &pixels, width: cg.width, height: cg.height, bitsPerComponent: 8, bytesPerRow: cg.width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
        var distinct = Set<UInt32>()
        for i in stride(from: 0, to: cg.width * cg.height, by: max(1, (cg.width * cg.height) / 4096)) {
            let b = i * 4
            distinct.insert((UInt32(pixels[b]) << 16) | (UInt32(pixels[b + 1]) << 8) | UInt32(pixels[b + 2]))
            if distinct.count > 12 { return true }
        }
        return false
    }
    private static func completionsDelta(_ index: Int, id: String?, name: String?, args: String) -> String {
        var fn: [String: Any] = ["arguments": args]
        if let name { fn["name"] = name }
        var tc: [String: Any] = ["index": index, "type": "function", "function": fn]
        if let id { tc["id"] = id }
        return encodeJSON(["choices": [["index": 0, "delta": ["tool_calls": [tc]]]]])
    }
    private static func encodeJSON(_ object: [String: Any]) -> String { String(decoding: (try? JSONSerialization.data(withJSONObject: object)) ?? Data(), as: UTF8.self) }
}
