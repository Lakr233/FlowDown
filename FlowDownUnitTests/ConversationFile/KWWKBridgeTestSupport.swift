@testable import ChatClientKit
@preconcurrency @testable import FlowDown
import Foundation
import KWWKAI
@testable import Storage
import Testing

/// kwwk's `HTTPClient` seam for tests: records the URL, headers and body bytes each provider sends and answers with a
/// canned stream, so nothing leaves the process.
final class KWWKCapturingHTTPClient: HTTPClient, @unchecked Sendable {
    struct Captured {
        let url: URL
        let headers: [String: String]
        let body: Data
    }

    /// The smallest chat-completions stream the provider settles as a normal reply.
    static let cannedStream = Data((
        "data: {\"id\":\"canned\",\"object\":\"chat.completion.chunk\",\"created\":0,\"model\":\"canned\",\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"ok\"},\"finish_reason\":null}]}\n\n"
            + "data: {\"id\":\"canned\",\"object\":\"chat.completion.chunk\",\"created\":0,\"model\":\"canned\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n"
            + "data: [DONE]\n\n"
    ).utf8)

    private let lock = NSLock()
    private var log: [Captured] = []

    var requests: [Captured] { lock.withLock { log } }

    func stream(url: URL, method _: String, headers: [String: String], body: Data?, cancellation _: CancellationHandle?) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Swift.Error>) {
        lock.withLock { log.append(Captured(url: url, headers: headers, body: body ?? Data())) }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "text/event-stream"])!
        let data = Self.cannedStream
        let stream = AsyncThrowingStream<Data, Swift.Error> { continuation in
            continuation.yield(data)
            continuation.finish()
        }
        return (response, stream)
    }
}

/// The request one kwwk provider sends for a context: the app's provider (`KWWKModelFactory`) on a private registry,
/// through kwwk's top-level `stream` (which applies the image budget).
enum KWWKSend {
    struct Failure: Error, CustomStringConvertible { let description: String }

    static func capture(
        _ configuration: KWWKModelFactory.Configuration, context: KWWKAI.Context, tools: [ChatRequestBody.Tool]?, options: StreamOptions? = nil,
    ) async throws -> KWWKCapturingHTTPClient.Captured {
        let client = KWWKCapturingHTTPClient()
        let registry = try await KWWKModelFactory.registry(configuration, tools: tools, client: client)
        let stream = try await KWWKAI.stream(model: KWWKModelFactory.model(configuration), context: context, options: options, registry: registry)
        for await _ in stream {}
        _ = await stream.result()
        guard let captured = client.requests.last else { throw Failure(description: "kwwk sent no request") }
        return captured
    }

    /// The bridge, FlowDown's `convertToLlm` passes, then the provider.
    static func capture(
        _ projection: ConversationTree.Projection, files: [String: Data], configuration: KWWKModelFactory.Configuration,
        placement: ConversationSystemPromptBuilder.ContextPlacement = .finalUserMessage, dynamicInfo: Bool = true,
        tools: [ChatRequestBody.Tool]?, options: StreamOptions? = nil,
    ) async throws -> (captured: KWWKCapturingHTTPClient.Captured, output: KWWKProjectionBridge.Output) {
        let bridge = KWWKProjectionBridge(
            target: KWWKModelFactory.model(configuration), capabilities: configuration.capabilities, placement: placement,
            includeDynamicSystemInfo: dynamicInfo, tools: tools, attachmentData: { files[$0] },
        )
        let output = await bridge.convert(projection)
        let messages = KWWKRequestPasses.apply(output.messages, preservesThinking: configuration.capabilities.contains(.preservedThinking))
        let context = KWWKAI.Context(systemPrompt: output.systemPrompt, messages: messages, tools: tools.map(KWWKToolConversion.tools(from:)))
        return (try await capture(configuration, context: context, tools: tools, options: options), output)
    }
}

/// What today's client sends for a request body: `RemoteCompletionsChatClient` or `RemoteResponsesChatClient` built as
/// `ModelManager.chatService` builds it, `makeURLRequest(resolve(body))`, without sending it.
enum TodayWire {
    struct Request {
        let url: URL
        let headers: [String: String]
        let body: Data
    }

    static func request(_ body: ChatRequestBody, _ configuration: KWWKModelFactory.Configuration) throws -> Request {
        let endpoint = ModelManager.resolveEndpointComponents(from: configuration.endpoint)
        let fields = (try? JSONSerialization.jsonObject(with: Data(configuration.bodyFields.utf8))) as? [String: Any] ?? [:]
        let request: URLRequest
        switch configuration.responseFormat {
        case .chatCompletions:
            let client = RemoteCompletionsChatClient(
                model: configuration.identifier, baseURL: endpoint.baseURL, path: endpoint.path, apiKey: configuration.token,
                additionalHeaders: configuration.headers, additionalBodyField: fields,
            )
            request = try client.makeURLRequest(body: client.resolve(body: body, stream: true))
        case .responses:
            let client = RemoteResponsesChatClient(
                model: configuration.identifier, baseURL: endpoint.baseURL, path: endpoint.path, apiKey: configuration.token,
                additionalHeaders: configuration.headers, additionalBodyField: fields,
            )
            request = try client.makeURLRequest(body: client.resolve(body: body, stream: true))
        }
        return Request(url: try #require(request.url), headers: request.allHTTPHeaderFields ?? [:], body: request.httpBody ?? Data())
    }

    /// `ModelManager.makeRequest`: the developer role by capability, reasoning sent back by capability, no output limit.
    static func body(_ messages: [ChatRequestBody.Message], capabilities: Set<ModelCapabilities>, tools: [ChatRequestBody.Tool]?) -> ChatRequestBody {
        let input = capabilities.contains(.developerRole) ? messages.map { message in
            if case let .system(content, name) = message { return .developer(content: content, name: name) }
            return message
        } : messages
        var body = ChatRequestBody(messages: input, maxCompletionTokens: nil, temperature: nil, tools: tools, toolChoice: nil)
        body.preservesReasoningContent = capabilities.contains(.preservedThinking)
        return body
    }
}

/// Today's request body against kwwk's, field by field. Only the differences on the allow-list are accepted; each one is
/// counted, and every other difference is listed.
struct KWWKWireComparison {
    /// The known, harmless differences (`impl-report-c3.md`): all deterministic, so the prompt prefix is stable again
    /// from the first kwwk request on.
    enum Allowance: String, CaseIterable {
        /// kwwk writes `/` as `\/` (`JSONSerialization` without `.withoutEscapingSlashes`): same JSON, other bytes.
        case slashEscaping = "slash escaping"
        /// kwwk re-serializes tool-call arguments from JSON (sorted keys, no spaces): same JSON value, other text.
        case toolArguments = "tool arguments re-serialized"
        /// kwwk gives DeepSeek tool turns `reasoning_content: " "` (by model id or host, no compat switch).
        case deepSeekReasoning = "DeepSeek reasoning_content \" \""
        /// kwwk writes `"content": null` on an assistant turn with only tool calls; today leaves the key out.
        case nullCallContent = "content null on call-only turns"
        /// Images and audio a tool returned go in kwwk's one carrier after the results (PM decision 1), where today sends
        /// one user message per attachment: the same media in the same order, plus kwwk's carrier label. On the Responses
        /// API kwwk puts a carrier right after each result that has media, and today's messages come after all the results.
        case toolMediaCarrier = "tool media carrier"
        /// A `.developerRole` model: today's `RequestSanitizer` merges and moves only `system` messages, so the developer
        /// prompt stays where its rows are (after the welcome reply, say), untrimmed and one message per row; kwwk sends
        /// the one prompt first, trimmed and joined, as every other model gets it today.
        case developerPromptFirst = "developer prompt first"
        /// Not kwwk: today writes each web search result inside `<content>` with unsorted keys, so their order changes
        /// from one request to the next; the file keeps them sorted (step 1, `ConversationRequestParityTests`).
        case searchResultKeyOrder = "search result key order"
    }

    static let carrierLabels: Set<String> = ["Attached image(s) from tool result:", "Attached audio from tool result:", "Attached media from tool result:"]

    var allowed: [Allowance: Int] = [:]
    var differences: [String] = []

    var description: String {
        let counts = Allowance.allCases.compactMap { allowance in allowed[allowance].map { "\(allowance.rawValue) ×\($0)" } }
        return "allowed [\(counts.joined(separator: ", "))], \(differences.count) other differences"
    }

    static func compare(today: Data, kwwk: Data, deepSeek: Bool, developerRole: Bool = false) -> KWWKWireComparison {
        var result = KWWKWireComparison()
        let escaped = occurrences(of: Array(#"\/"#.utf8), in: Array(kwwk))
        if escaped > 0 { result.allowed[.slashEscaping] = escaped }
        guard var todayRoot = (try? JSONSerialization.jsonObject(with: today)) as? [String: Any],
              var kwwkRoot = (try? JSONSerialization.jsonObject(with: kwwk)) as? [String: Any]
        else {
            result.differences.append("a body is not a JSON object")
            return result
        }
        var todayMessages = todayRoot["messages"] as? [[String: Any]] ?? []
        if developerRole { todayMessages = result.movingDeveloperPromptFirst(todayMessages) }
        var kwwkMessages = result.expandingCarriers(kwwkRoot["messages"] as? [[String: Any]] ?? [])
        if todayMessages.count == kwwkMessages.count {
            for index in todayMessages.indices {
                result.normalize(&kwwkMessages[index], against: todayMessages[index], deepSeek: deepSeek)
                result.sortSearchResultKeys(&todayMessages[index], against: kwwkMessages[index])
            }
        }
        todayRoot["messages"] = todayMessages
        kwwkRoot["messages"] = kwwkMessages
        result.listDifferences(today: todayRoot, kwwk: kwwkRoot, items: "messages")
        return result
    }

    /// What is left after the allow-list, key by key and then item by item of `items` (`messages`, or `input`).
    private mutating func listDifferences(today todayRoot: [String: Any], kwwk kwwkRoot: [String: Any], items key: String) {
        let todayMessages = todayRoot[key] as? [[String: Any]] ?? []
        let kwwkMessages = kwwkRoot[key] as? [[String: Any]] ?? []
        for other in Set(todayRoot.keys).union(kwwkRoot.keys).sorted() where other != key {
            if Self.canonical(todayRoot[other]) != Self.canonical(kwwkRoot[other]) {
                differences.append("$.\(other): today \(Self.short(todayRoot[other])), kwwk \(Self.short(kwwkRoot[other]))")
            }
        }
        if todayMessages.count != kwwkMessages.count {
            let first = (0 ..< min(todayMessages.count, kwwkMessages.count)).first { Self.canonical(todayMessages[$0]) != Self.canonical(kwwkMessages[$0]) }
                ?? min(todayMessages.count, kwwkMessages.count)
            differences.append("$.\(key): today \(todayMessages.count) items, kwwk \(kwwkMessages.count); first difference at \(first): today \(Self.short(todayMessages[safe: first])), kwwk \(Self.short(kwwkMessages[safe: first]))")
        } else {
            for index in todayMessages.indices where Self.canonical(todayMessages[index]) != Self.canonical(kwwkMessages[index]) {
                differences.append("$.\(key)[\(index)]: today \(Self.short(todayMessages[index])), kwwk \(Self.short(kwwkMessages[index]))")
            }
        }
    }

    // MARK: Responses

    /// A Responses API body: today's `ResponsesRequestTransformer` output against kwwk's after `KWWKRequestRewrite`, the
    /// top-level keys and then `input` item by item. The allow-list here: kwwk's tool media carriers
    /// (`toolMediaCarrier`), re-serialized tool-call arguments (`toolArguments`), and today's web search key order
    /// (`searchResultKeyOrder`). The prompt (`instructions`), `store`, item ids, `annotations` and image `detail` are
    /// made today's by the rewrite, so a developer-role model has no `developerPromptFirst` here; nor is there
    /// `slashEscaping`: the rewrite writes the body as today's encoder does.
    static func compareResponses(today: Data, kwwk: Data) -> KWWKWireComparison {
        var result = KWWKWireComparison()
        let escaped = writerEscapedSlashes(kwwk) - writerEscapedSlashes(today)
        if escaped != 0 { result.differences.append("escaped slashes: kwwk's writer escaped \(escaped) more than today's") }
        guard var todayRoot = (try? JSONSerialization.jsonObject(with: today)) as? [String: Any],
              var kwwkRoot = (try? JSONSerialization.jsonObject(with: kwwk)) as? [String: Any]
        else {
            result.differences.append("a body is not a JSON object")
            return result
        }
        var todayInput = todayRoot["input"] as? [[String: Any]] ?? []
        var kwwkInput = result.expandingResponsesCarriers(kwwkRoot["input"] as? [[String: Any]] ?? [])
        if todayInput.count == kwwkInput.count {
            for index in todayInput.indices {
                result.normalizeResponsesArguments(&kwwkInput[index], against: todayInput[index])
                result.sortSearchResultKeysInOutput(&todayInput[index], against: kwwkInput[index])
            }
        }
        todayRoot["input"] = todayInput
        kwwkRoot["input"] = kwwkInput
        result.listDifferences(today: todayRoot, kwwk: kwwkRoot, items: "input")
        return result
    }

    /// kwwk's carriers in today's layout: after the run of results, one user message per image or audio part.
    private mutating func expandingResponsesCarriers(_ items: [[String: Any]]) -> [[String: Any]] {
        func isResult(_ item: [String: Any]) -> Bool { item["type"] as? String == "function_call_output" }
        func carrierMedia(_ item: [String: Any]) -> [[String: Any]]? {
            guard item["type"] as? String == "message", item["role"] as? String == "user",
                  let parts = item["content"] as? [[String: Any]], parts.count > 1,
                  parts[0]["type"] as? String == "input_text", let label = parts[0]["text"] as? String, Self.carrierLabels.contains(label),
                  parts.dropFirst().allSatisfy({ ["input_image", "input_audio"].contains($0["type"] as? String ?? "") })
            else { return nil }
            return Array(parts.dropFirst())
        }
        var result: [[String: Any]] = []
        var index = 0
        while index < items.count {
            guard isResult(items[index]) else {
                result.append(items[index])
                index += 1
                continue
            }
            var media: [[String: Any]] = []
            while index < items.count {
                if isResult(items[index]) {
                    result.append(items[index])
                } else if let parts = carrierMedia(items[index]) {
                    allowed[.toolMediaCarrier, default: 0] += 1
                    media += parts
                } else {
                    break
                }
                index += 1
            }
            result += media.map { ["type": "message", "role": "user", "content": [$0]] }
        }
        return result
    }

    private mutating func normalizeResponsesArguments(_ item: inout [String: Any], against today: [String: Any]) {
        guard item["type"] as? String == "function_call", today["type"] as? String == "function_call",
              let ours = item["arguments"] as? String, let theirs = today["arguments"] as? String, ours != theirs,
              let a = try? JSONSerialization.jsonObject(with: Data(ours.utf8), options: [.fragmentsAllowed]),
              let b = try? JSONSerialization.jsonObject(with: Data(theirs.utf8), options: [.fragmentsAllowed]),
              Self.canonical(a) == Self.canonical(b)
        else { return }
        item["arguments"] = theirs
        allowed[.toolArguments, default: 0] += 1
    }

    private mutating func sortSearchResultKeysInOutput(_ item: inout [String: Any], against kwwk: [String: Any]) {
        guard item["type"] as? String == "function_call_output", kwwk["type"] as? String == "function_call_output",
              let today = item["output"] as? String, let ours = kwwk["output"] as? String, today != ours, today.contains("<content>"),
              ConversationRequestParityTests.sortingSearchResultKeys(today) == ConversationRequestParityTests.sortingSearchResultKeys(ours)
        else { return }
        item["output"] = ours
        allowed[.searchResultKeyOrder, default: 0] += 1
    }

    /// Today's developer messages as kwwk sends the prompt: one message first, the rows trimmed and joined with a blank line.
    private mutating func movingDeveloperPromptFirst(_ messages: [[String: Any]]) -> [[String: Any]] {
        let developer = messages.filter { $0["role"] as? String == "developer" }
        guard !developer.isEmpty else { return messages }
        let prompt = developer.compactMap { ($0["content"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: "\n\n")
        let moved = (prompt.isEmpty ? [] : [["role": "developer", "content": prompt]]) + messages.filter { $0["role"] as? String != "developer" }
        guard Self.canonical(moved) != Self.canonical(messages) else { return messages }
        allowed[.developerPromptFirst, default: 0] += 1
        return moved
    }

    /// A tool result whose web search results differ from kwwk's only in the order of their keys takes kwwk's text.
    private mutating func sortSearchResultKeys(_ message: inout [String: Any], against kwwk: [String: Any]) {
        guard message["role"] as? String == "tool", kwwk["role"] as? String == "tool",
              let today = message["content"] as? String, let ours = kwwk["content"] as? String, today != ours, today.contains("<content>"),
              ConversationRequestParityTests.sortingSearchResultKeys(today) == ConversationRequestParityTests.sortingSearchResultKeys(ours)
        else { return }
        message["content"] = ours
        allowed[.searchResultKeyOrder, default: 0] += 1
    }

    /// kwwk's carrier after tool results becomes today's layout: one user message per image or audio part.
    private mutating func expandingCarriers(_ messages: [[String: Any]]) -> [[String: Any]] {
        var result: [[String: Any]] = []
        for (index, message) in messages.enumerated() {
            guard message["role"] as? String == "user", index > 0, messages[index - 1]["role"] as? String == "tool",
                  let parts = message["content"] as? [[String: Any]], parts.count > 1,
                  parts[0]["type"] as? String == "text", let label = parts[0]["text"] as? String, Self.carrierLabels.contains(label),
                  parts.dropFirst().allSatisfy({ ["image_url", "input_audio"].contains($0["type"] as? String ?? "") })
            else {
                result.append(message)
                continue
            }
            allowed[.toolMediaCarrier, default: 0] += 1
            for part in parts.dropFirst() {
                result.append(["role": "user", "content": [part]])
            }
        }
        return result
    }

    private mutating func normalize(_ message: inout [String: Any], against today: [String: Any], deepSeek: Bool) {
        guard message["role"] as? String == "assistant", today["role"] as? String == "assistant" else { return }
        let calls = message["tool_calls"] as? [[String: Any]] ?? []
        if message["content"] is NSNull, today["content"] == nil, !calls.isEmpty {
            message.removeValue(forKey: "content")
            allowed[.nullCallContent, default: 0] += 1
        }
        if deepSeek, message["reasoning_content"] as? String == " ", today["reasoning_content"] == nil {
            message.removeValue(forKey: "reasoning_content")
            allowed[.deepSeekReasoning, default: 0] += 1
        }
        guard var kwwkCalls = message["tool_calls"] as? [[String: Any]], let todayCalls = today["tool_calls"] as? [[String: Any]], kwwkCalls.count == todayCalls.count else { return }
        for index in kwwkCalls.indices {
            guard var function = kwwkCalls[index]["function"] as? [String: Any],
                  let ours = function["arguments"] as? String,
                  let theirs = (todayCalls[index]["function"] as? [String: Any])?["arguments"] as? String,
                  ours != theirs,
                  let a = try? JSONSerialization.jsonObject(with: Data(ours.utf8), options: [.fragmentsAllowed]),
                  let b = try? JSONSerialization.jsonObject(with: Data(theirs.utf8), options: [.fragmentsAllowed]),
                  Self.canonical(a) == Self.canonical(b)
            else { continue }
            function["arguments"] = theirs
            kwwkCalls[index]["function"] = function
            allowed[.toolArguments, default: 0] += 1
        }
        message["tool_calls"] = kwwkCalls
    }

    static func canonical(_ value: Any?) -> String {
        guard let value else { return "<absent>" }
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed]) else { return "\(value)" }
        return String(decoding: data, as: UTF8.self)
    }

    /// A canonical form with long strings (base64) cut, for messages.
    static func short(_ value: Any?) -> String {
        let text = canonical(value)
        var result = ""
        var run = 0
        for character in text {
            if character == "\"" { run = 0 } else { run += 1 }
            if run == 120 { result += "…" }
            if run < 120 { result.append(character) }
        }
        return result.count > 1200 ? String(result.prefix(1200)) + "…" : result
    }

    static func occurrences(of needle: [UInt8], in haystack: [UInt8]) -> Int {
        guard !needle.isEmpty, haystack.count >= needle.count else { return 0 }
        var count = 0
        var index = 0
        while index <= haystack.count - needle.count {
            if haystack[index ..< index + needle.count].elementsEqual(needle) {
                count += 1
                index += needle.count
            } else {
                index += 1
            }
        }
        return count
    }

    /// The slashes the JSON writer wrote as `\/`: those after an odd run of backslashes. A `\/` inside a string (kwwk's
    /// re-serialized arguments) is written `\\/`, or `\\\/` by a writer that escapes slashes, and counts as what the
    /// writer did with its slash.
    static func writerEscapedSlashes(_ data: Data) -> Int {
        var count = 0
        var backslashes = 0
        for byte in data {
            if byte == UInt8(ascii: "/"), backslashes % 2 == 1 { count += 1 }
            backslashes = byte == UInt8(ascii: "\\") ? backslashes + 1 : 0
        }
        return count
    }

    /// kwwk's bytes with every `\/` written back as `/`.
    static func unescapingSlashes(_ data: Data) -> Data {
        Data(String(decoding: data, as: UTF8.self).replacingOccurrences(of: #"\/"#, with: "/").utf8)
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}

/// Today's request and kwwk's for a legacy conversation: the rows go into the app database for today's
/// `buildInitialRequestMessages`, and through the step-1 converter into a conversation file for the bridge.
enum KWWKParity {
    struct Pair {
        let configuration: ConversationRequestParityTests.Configuration
        let today: TodayWire.Request
        let kwwk: KWWKCapturingHTTPClient.Captured
        let output: KWWKProjectionBridge.Output
        let comparison: KWWKWireComparison
    }

    static let token = "fdseed-local-token"
    static let endpoint = "http://127.0.0.1:8080/v1/chat/completions"
    static let responsesEndpoint = "http://127.0.0.1:8080/v1/responses"

    static func flowDownTools() -> [ChatRequestBody.Tool]? {
        ModelToolSet(tools: [MTFlowDownScriptTool(sharedFolder: { nil }), MTWebScraperTool(), MTQueryCalendarTool()]).definitions
    }

    /// Today's request and kwwk's for each configuration. With `.responses`, both go to the Responses API (today's
    /// `RemoteResponsesChatClient`, kwwk's Responses provider) and are compared by `compareResponses`; the endpoint then
    /// defaults to `responsesEndpoint`.
    @MainActor
    static func pairs(
        _ name: String, _ source: LegacyConversationSnapshot, model identifier: String, tools: [ChatRequestBody.Tool]?,
        configurations: [ConversationRequestParityTests.Configuration], models: LegacyConversationConverter.ModelLookup? = nil,
        endpoint: String? = nil, bodyFields: String = "", headers: [String: String] = [:],
        responseFormat: CloudModel.ResponseFormat = .chatCompletions,
    ) async throws -> [Pair] {
        let endpoint = endpoint ?? (responseFormat == .responses ? responsesEndpoint : Self.endpoint)
        var pairs: [Pair] = []
        try await ConvTest.withSession(title: "KWWK \(name)") { conversation, session in
            ConversationRequestParityTests.insert(source, into: conversation.id)
            let snapshot = try #require(try sdb.legacyConversationSnapshot(identifier: conversation.id))
            let file = try LegacyConversationConverter.convert(snapshot, models: try models ?? sdb.legacyModelLookup())
            session.refreshContentsFromDatabase(sanitizeInterrupted: true)
            let projection = ConversationTree(data: file.jsonl).projection()
            for configuration in configurations {
                let model = KWWKModelFactory.Configuration(
                    identifier: identifier, endpoint: endpoint, token: token, headers: headers, bodyFields: bodyFields,
                    capabilities: configuration.capabilities, contextWindow: 100_000, responseFormat: responseFormat,
                )
                var app: [ChatRequestBody.Message] = []
                await session.buildInitialRequestMessages(&app, configuration.capabilities, contextPlacement: configuration.placement, includeDynamicSystemInfo: configuration.dynamicInfo)
                let today = try TodayWire.request(TodayWire.body(app, capabilities: configuration.capabilities, tools: tools), model)
                let sent = try await KWWKSend.capture(
                    projection, files: file.attachments, configuration: model, placement: configuration.placement,
                    dynamicInfo: configuration.dynamicInfo, tools: tools,
                )
                let deepSeek = identifier.lowercased().contains("deepseek") || endpoint.lowercased().contains("deepseek")
                let comparison = responseFormat == .responses
                    ? KWWKWireComparison.compareResponses(today: today.body, kwwk: sent.captured.body)
                    : KWWKWireComparison.compare(
                        today: today.body, kwwk: sent.captured.body, deepSeek: deepSeek, developerRole: configuration.capabilities.contains(.developerRole),
                    )
                pairs.append(Pair(configuration: configuration, today: today, kwwk: sent.captured, output: sent.output, comparison: comparison))
            }
        }
        return pairs
    }

    /// Records every difference outside the allow-list and every bridge loss as an issue.
    static func expectNoOtherDifferences(_ name: String, _ pairs: [Pair], sourceLocation: SourceLocation = #_sourceLocation) {
        for pair in pairs {
            for difference in pair.comparison.differences {
                Issue.record("\(name) \(pair.configuration): \(difference)", sourceLocation: sourceLocation)
            }
            for loss in pair.output.losses {
                Issue.record("\(name) \(pair.configuration): bridge loss \(loss)", sourceLocation: sourceLocation)
            }
        }
    }

    static func allowedTotals(_ pairs: [Pair]) -> [KWWKWireComparison.Allowance: Int] {
        var totals: [KWWKWireComparison.Allowance: Int] = [:]
        for pair in pairs {
            for (allowance, count) in pair.comparison.allowed {
                totals[allowance, default: 0] += count
            }
        }
        return totals
    }

    static func describe(_ totals: [KWWKWireComparison.Allowance: Int]) -> String {
        KWWKWireComparison.Allowance.allCases.compactMap { allowance in totals[allowance].map { "\(allowance.rawValue) ×\($0)" } }.joined(separator: ", ")
    }
}
