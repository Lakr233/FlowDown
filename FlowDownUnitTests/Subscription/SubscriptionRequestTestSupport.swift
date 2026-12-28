@testable import ChatClientKit
@preconcurrency @testable import FlowDown
import Foundation
import KWWKAI
@testable import Storage
import Testing

/// Hands out "token-1", "token-2", … one for each time it is asked, and remembers what it was asked. `failures` are thrown
/// first, one for each time.
final class FakeSubscriptionTokens: SubscriptionTokenProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var log: [String] = []
    private var failures: [any Error]
    private var count = 0
    /// Never answers, as a renewal on a network that does not get through.
    let hangs: Bool
    /// Signed in before `kwwk` did it, as the requests of these tests are. The new ones are in `ChatGPTCodexTests`.
    let isFormer: Bool

    init(failures: [any Error] = [], hangs: Bool = false, isFormer: Bool = true) {
        self.failures = failures
        self.hangs = hangs
        self.isFormer = isFormer
    }

    func isFormerChatGPTSignIn(for _: String) -> Bool { isFormer }

    /// "account" for a plain request, "account replacing token-1" for one after a refusal.
    var asked: [String] { lock.withLock { log } }

    func accessToken(for accountID: String) async throws -> String { try await next(accountID) }
    func accessToken(for accountID: String, replacing rejected: String) async throws -> String { try await next("\(accountID) replacing \(rejected)") }

    private func next(_ entry: String) async throws -> String {
        let result: Result<String, any Error> = lock.withLock {
            log.append(entry)
            if !failures.isEmpty { return .failure(failures.removeFirst()) }
            count += 1
            return .success("token-\(count)")
        }
        if hangs { try? await Task.sleep(for: .seconds(600)) }
        return try result.get()
    }
}

/// The provider's server: records every request and gives request `n` answer `n`, then "Done.".
final class SubscriptionServer: HTTPClient, @unchecked Sendable {
    struct Request {
        let url: URL
        let method: String
        let headers: [String: String]
        let data: Data
        var body: [String: Any] { (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:] }
        var input: [[String: Any]] { body["input"] as? [[String: Any]] ?? [] }
        var authorization: [String] { headers.filter { $0.key.lowercased() == "authorization" }.map(\.value) }
    }

    enum Answer {
        case events([String])
        case status(Int, String)
        /// Sends the events, then the connection breaks.
        case lost([String])
        /// Sends the events and never ends.
        case hanging([String])
    }

    private let lock = NSLock()
    private var answers: [Answer]
    private var log: [Request] = []

    init(_ answers: [Answer] = []) { self.answers = answers }

    var requests: [Request] { lock.withLock { log } }

    func stream(url: URL, method: String, headers: [String: String], body: Data?, cancellation _: CancellationHandle?) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, any Error>) {
        let answer: Answer = lock.withLock {
            log.append(Request(url: url, method: method, headers: headers, data: body ?? Data()))
            return answers.isEmpty ? .events(SubscriptionEvents.text("Done.")) : answers.removeFirst()
        }
        var status = 200, chunks: [Data] = [], isLost = false, hangs = false
        switch answer {
        case let .events(events): chunks = events.map { Data($0.utf8) }
        case let .status(code, body): (status, chunks) = (code, body.isEmpty ? [] : [Data(body.utf8)])
        case let .lost(events): (chunks, isLost) = (events.map { Data($0.utf8) }, true)
        case let .hanging(events): (chunks, hangs) = (events.map { Data($0.utf8) }, true)
        }
        let type = status == 200 ? "text/event-stream" : "application/json"
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": type, "x-request-id": "req_1"])!
        let (sent, lost, goesOn) = (chunks, isLost, hangs)
        return (response, AsyncThrowingStream { continuation in
            for chunk in sent { continuation.yield(chunk) }
            if goesOn { return }
            if lost { continuation.finish(throwing: URLError(.networkConnectionLost)) } else { continuation.finish() }
        })
    }
}

/// Events of the Responses API as the server sends them.
enum SubscriptionEvents {
    static func event(_ type: String, _ fields: [String: Any] = [:]) -> String {
        let root = fields.merging(["type": type]) { old, _ in old }
        let data = try! JSONSerialization.data(withJSONObject: root, options: [.sortedKeys, .withoutEscapingSlashes])
        return "event: \(type)\ndata: \(String(decoding: data, as: UTF8.self))\n\n"
    }

    static func reasoningItem(_ index: Int, sealed: String) -> [String: Any] {
        ["type": "reasoning", "id": "rs_\(index)", "summary": [["type": "summary_text", "text": "Thinking \(index)."]], "encrypted_content": sealed]
    }

    static func callItem(_ call: KWWKToolBridgeTests.Call) -> [String: Any] {
        ["type": "function_call", "id": "fc_\(call.id)", "call_id": call.id, "namespace": SubscriptionRequestRewrite.namespace, "name": call.name, "arguments": call.args, "status": "completed"]
    }

    static func messageItem(_ index: Int, _ text: String) -> [String: Any] {
        ["type": "message", "id": "msg_\(index)", "role": "assistant", "status": "completed", "content": [["type": "output_text", "text": text, "annotations": [Any]()]]]
    }

    /// The events of one finished item.
    static func item(_ index: Int, _ item: [String: Any]) -> [String] {
        var events: [String] = []
        var begun = item
        func add(_ type: String, _ fields: [String: Any]) { events.append(event(type, fields.merging(["item_id": item["id"]!, "output_index": index]) { old, _ in old })) }
        switch item["type"] as? String {
        case "reasoning":
            begun["summary"] = [Any]()
            begun["encrypted_content"] = nil
            events.append(event("response.output_item.added", ["output_index": index, "item": begun]))
            let text = (item["summary"] as? [[String: Any]])?.first?["text"] as? String ?? ""
            add("response.reasoning_summary_part.added", ["summary_index": 0, "part": ["type": "summary_text", "text": ""]])
            add("response.reasoning_summary_text.delta", ["summary_index": 0, "delta": text])
            add("response.reasoning_summary_text.done", ["summary_index": 0, "text": text])
        case "function_call":
            begun["arguments"] = ""
            events.append(event("response.output_item.added", ["output_index": index, "item": begun]))
            add("response.function_call_arguments.delta", ["delta": item["arguments"]!])
            add("response.function_call_arguments.done", ["arguments": item["arguments"]!])
        default:
            begun["content"] = [Any]()
            events.append(event("response.output_item.added", ["output_index": index, "item": begun]))
            let text = (item["content"] as? [[String: Any]])?.first?["text"] as? String ?? ""
            add("response.content_part.added", ["content_index": 0, "part": ["type": "output_text", "text": "", "annotations": [Any]()]])
            add("response.output_text.delta", ["content_index": 0, "delta": text])
            add("response.output_text.done", ["content_index": 0, "text": text])
        }
        events.append(event("response.output_item.done", ["output_index": index, "item": item]))
        return events
    }

    static func reply(_ items: [[String: Any]]) -> [String] {
        [event("response.created", ["response": ["id": "resp_1", "status": "in_progress", "output": [Any]()]])]
            + items.enumerated().flatMap { item($0.offset, $0.element) }
            + [event("response.completed", ["response": ["id": "resp_1", "status": "completed", "output": items, "usage": ["input_tokens": 1, "output_tokens": 1, "total_tokens": 2]]])]
    }

    static func text(_ text: String) -> [String] { reply([messageItem(0, text)]) }
    static func calls(_ calls: [KWWKToolBridgeTests.Call]) -> [String] { reply(calls.map(callItem)) }

    static func failed(code: String, message: String = "The provider's own words.", after text: String? = nil) -> [String] {
        let begun = text.map { Array(item(0, messageItem(0, $0)).dropLast()) } ?? []
        return begun + [event("response.failed", ["response": ["id": "resp_1", "status": "failed", "error": ["code": code, "message": message]]])]
    }

    static func errorBody(code: String, message: String = "The provider's own words.", param: String? = nil) -> String {
        let error: [String: Any] = ["code": code, "message": message, "type": "invalid_request_error", "param": param ?? NSNull()]
        return String(decoding: try! JSONSerialization.data(withJSONObject: ["error": error]), as: UTF8.self)
    }
}

enum SubscriptionTest {
    static let accountID = "0F6A1C52-4E0B-4C3B-9A39-5B2F5B8C1A11"
    static let chat = SubscriptionModelID(accountID: accountID, modelIdentifier: "gpt-6.1-sol").id
    static let off = SubscriptionModelID(accountID: accountID, modelIdentifier: "gpt-6.1-mini").id

    static func account(provider: String = "chatgpt", models: [ManagedModelFile.Model]? = nil) -> ManagedModelFile {
        ManagedModelFile(
            objectId: accountID, provider: provider, account: .init(subject: "user-1", email: "someone@example.com", clientID: "client-1"),
            models: models ?? [
                .init(identifier: "gpt-6.1-sol", name: "GPT-6.1 Sol", capabilities: [.visual, .tool, .developerRole, .auditory], contextLength: 400_000),
                .init(identifier: "gpt-6.1-mini", name: "GPT-6.1 mini", capabilities: [.tool], contextLength: nil, isEnabled: false),
            ],
            creation: Date(timeIntervalSince1970: 1_760_000_000),
        )
    }

    /// Runs `body` with the account signed in in the app's model manager, its requests answered by `server`.
    @MainActor
    static func with(
        accounts: [ManagedModelFile] = [account()], tokens: (any SubscriptionTokenProviding)? = FakeSubscriptionTokens(), server: SubscriptionServer = SubscriptionServer(),
        problem: SubscriptionError? = nil, _ body: @MainActor (ModelManager) async throws -> Void,
    ) async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        let manager = ModelManager.shared
        let before = (manager.subscriptionAccounts, manager.subscriptionTokens, manager.subscriptionStatus, SubscriptionRequestClient.httpClient)
        let chosen = ModelManager.ModelIdentifier.defaultModelForConversation
        manager.subscriptionAccounts = { accounts }
        manager.subscriptionTokens = tokens
        manager.subscriptionStatus = { $0 == accountID ? problem : nil }
        SubscriptionRequestClient.httpClient = server
        defer {
            ModelManager.ModelIdentifier.defaultModelForConversation = chosen
            (manager.subscriptionAccounts, manager.subscriptionTokens, manager.subscriptionStatus, SubscriptionRequestClient.httpClient) = before
        }
        try await body(manager)
    }

    /// What the provider asks of every request, and that nothing else is in it.
    static func expectAccepted(_ request: SubscriptionServer.Request, token: String, sourceLocation: SourceLocation = #_sourceLocation) {
        let body = request.body
        #expect(request.url.absoluteString == "https://api.openai.com/v1/responses" && request.method == "POST", sourceLocation: sourceLocation)
        #expect(request.authorization == ["Bearer \(token)"], sourceLocation: sourceLocation)
        #expect(request.headers.keys.allSatisfy { ["authorization", "content-type", "accept", "user-agent"].contains($0.lowercased()) }, "\(request.headers.keys)", sourceLocation: sourceLocation)
        #expect(Set(body.keys).isSubset(of: ["model", "input", "instructions", "tools", "store", "stream"]), "\(body.keys.sorted())", sourceLocation: sourceLocation)
        #expect(body["model"] as? String == "gpt-6.1-sol", sourceLocation: sourceLocation)
        #expect(body["store"] as? Bool == false && body["stream"] as? Bool == true, sourceLocation: sourceLocation)
        #expect(body["input"] is [[String: Any]] && !request.input.isEmpty, sourceLocation: sourceLocation)
        for item in request.input {
            #expect(item["role"] as? String != "system", sourceLocation: sourceLocation)
            let type = item["type"] as? String ?? ""
            #expect(["message", "function_call", "function_call_output", "reasoning"].contains(type), "\(item)", sourceLocation: sourceLocation)
            #expect(type == "reasoning" || item["id"] == nil, "\(item)", sourceLocation: sourceLocation)
            #expect(type != "function_call" || item["namespace"] as? String == "flowdown", "\(item)", sourceLocation: sourceLocation)
        }
        guard let tools = body["tools"] as? [[String: Any]] else { return }
        #expect(tools.count == 1 && tools.first?["type"] as? String == "namespace" && tools.first?["name"] as? String == "flowdown", sourceLocation: sourceLocation)
        #expect((tools.first?["description"] as? String)?.isEmpty == false && !functions(request).isEmpty, sourceLocation: sourceLocation)
    }

    /// The names of the functions a request offers inside its namespace.
    static func functions(_ request: SubscriptionServer.Request) -> [String] {
        let tools = (request.body["tools"] as? [[String: Any]])?.first?["tools"] as? [[String: Any]] ?? []
        return tools.filter { $0["type"] as? String == "function" }.compactMap { $0["name"] as? String }
    }

    static func texts(_ item: [String: Any]) -> [String] {
        (item["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }
    }
}
