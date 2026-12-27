import Foundation
import UIKit

/// The scripted model server of the seed generator, inside the test process: a Swift copy of
/// `Resources/DevKit/scripts/fdconv_seed_server.py` (same scenarios, replies, chunking and DeepSeek wire format), so a
/// plain test run, CI included, can generate the seed database with nothing started beside it.
///
/// It listens on 127.0.0.1 only, on a free port, with POSIX sockets and one thread per connection, as the Python server
/// does; every response closes its connection. The app's streaming client builds its own `URLSession`, so a
/// `URLProtocol` stub could not answer it. Tool call ids, thought signatures and completion ids come from a generator
/// seeded per request (its label and how many times that label came before), so the replies are the same on every run
/// whatever order concurrent requests arrive in.
final class FDSeedScriptedServer: @unchecked Sendable {
    struct Failure: Error, CustomStringConvertible { let description: String }

    typealias Piece = (kind: String, text: String)

    private let templates: [String: [Piece]]
    private let seed: UInt64
    private let lock = NSLock()
    private var attempts: [String: Int] = [:]
    private var labelCounts: [String: Int] = [:]
    private var log: [String] = []
    private var captured: [Captured] = []
    private var stopped = false
    private(set) var port: UInt16 = 0

    var endpoint: String { "http://127.0.0.1:\(port)/v1/chat/completions" }
    /// One line per chat completions request: scenario, turn, round, attempt, model and message count.
    var requests: [String] { lock.withLock { log } }
    /// Every chat completions request as it arrived: its line in `requests` and its body, byte for byte, with the reply
    /// it got once that is sent.
    var bodies: [Captured] { lock.withLock { captured } }

    struct Captured {
        let label: String
        let body: Data
        /// What the reply streamed (its text and the ids of its calls); nil for an error, a stall or a reply not yet sent.
        var reply: Reply?

        struct Reply {
            let content: String
            let callIds: [String]
            /// The images it streamed (`delta.images`).
            var images = 0
        }

        /// The scenario its marker names (`scenario=<name>` in the label), nil for a request without one.
        var scenario: String? {
            label.split(separator: " ").first { $0.hasPrefix("scenario=") }.map { String($0.dropFirst("scenario=".count)) }
        }
    }
    private var isStopped: Bool { lock.withLock { stopped } }

    init(fixtureDirectory: URL = FDSeedEnvironment.fixtureDirectory, seed: UInt64 = 0x5EED_5E2F_2026) throws {
        var templates: [String: [Piece]] = [:]
        let files = try FileManager.default.contentsOfDirectory(at: fixtureDirectory, includingPropertiesForKeys: nil)
        for file in files where file.pathExtension == "json" {
            guard let object = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any],
                  let deltas = object["deltas"] as? [[Any]]
            else { throw Failure(description: "\(file.lastPathComponent) is not a recording") }
            templates[file.deletingPathExtension().lastPathComponent] = deltas.compactMap { delta -> Piece? in
                guard let kind = delta.first as? String, kind == "r" || kind == "c", delta.count > 1, let text = delta[1] as? String else { return nil }
                return (kind: kind, text: text)
            }
        }
        for name in ["chat_en", "chat_zh_markdown", "reasoner_en", "reasoner_zh"] where templates[name] == nil {
            throw Failure(description: "recording \(name) is missing in \(fixtureDirectory.path)")
        }
        self.templates = templates
        self.seed = seed
    }

    // MARK: Listening

    func start() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure(description: "socket() failed: errno \(errno)") }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, listen(fd, 32) == 0 else {
            let code = errno
            close(fd)
            throw Failure(description: "cannot listen on 127.0.0.1: errno \(code)")
        }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        guard named == 0 else {
            close(fd)
            throw Failure(description: "getsockname() failed: errno \(errno)")
        }
        port = UInt16(bigEndian: address.sin_port)
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        let thread = Thread { [self] in acceptLoop(fd) }
        thread.name = "fdseed-scripted-server"
        thread.start()
    }

    /// Stops accepting; a stalled stream ends at its next keep-alive.
    func stop() { lock.withLock { stopped = true } }

    private func acceptLoop(_ fd: Int32) {
        defer { close(fd) }
        while !isStopped {
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&descriptor, 1, 200) > 0 else { continue }
            let client = accept(fd, nil, nil)
            guard client >= 0 else { continue }
            // Accepted sockets inherit O_NONBLOCK on Darwin: connections are served blocking, one thread each.
            _ = fcntl(client, F_SETFL, fcntl(client, F_GETFL) & ~O_NONBLOCK)
            var on: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            var timeout = timeval(tv_sec: 30, tv_usec: 0)
            setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            let worker = Thread { [self] in serve(client) }
            worker.start()
        }
    }

    private struct Request {
        let method: String
        let path: String
        let body: Data
    }

    private func serve(_ fd: Int32) {
        defer {
            shutdown(fd, SHUT_WR)
            close(fd)
        }
        guard let request = Self.readRequest(fd) else { return }
        respond(to: request, on: fd)
    }

    private static func readRequest(_ fd: Int32) -> Request? {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 65536)
        let separator = Data("\r\n\r\n".utf8)
        var headerEnd: Range<Data.Index>?
        while headerEnd == nil {
            let count = read(fd, &chunk, chunk.count)
            guard count > 0, buffer.count < 1 << 20 else { return nil }
            buffer.append(contentsOf: chunk[0 ..< count])
            headerEnd = buffer.range(of: separator)
        }
        guard let headerEnd else { return nil }
        var lines = String(decoding: buffer[buffer.startIndex ..< headerEnd.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ")
        guard requestLine.count >= 2 else { return nil }
        var length = 0
        for line in lines {
            guard let colon = line.firstIndex(of: ":"), line[..<colon].trimmingCharacters(in: .whitespaces).lowercased() == "content-length" else { continue }
            length = Int(line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)) ?? 0
        }
        var body = Data(buffer[headerEnd.upperBound...])
        while body.count < length {
            let count = read(fd, &chunk, chunk.count)
            guard count > 0 else { return nil }
            body.append(contentsOf: chunk[0 ..< count])
        }
        return Request(method: String(requestLine[0]), path: String(requestLine[1]), body: Data(body.prefix(length)))
    }

    @discardableResult
    private static func write(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            var offset = 0
            while offset < raw.count {
                let written = Darwin.write(fd, base + offset, raw.count - offset)
                if written < 0, errno == EINTR { continue }
                guard written > 0 else { return false }
                offset += written
            }
            return true
        }
    }

    private static func json(_ payload: Any) -> Data {
        (try? JSONSerialization.data(withJSONObject: payload, options: [.withoutEscapingSlashes, .fragmentsAllowed, .sortedKeys])) ?? Data("{}".utf8)
    }

    private func sendJSON(_ fd: Int32, _ status: Int, _ payload: Any) {
        let data = Self.json(payload)
        let reason = [200: "OK", 400: "Bad Request", 404: "Not Found", 500: "Internal Server Error"][status] ?? "Error"
        let head = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: application/json\r\nContent-Length: \(data.count)\r\nConnection: close\r\n\r\n"
        Self.write(fd, Data(head.utf8) + data)
    }

    // MARK: Requests

    private func respond(to request: Request, on fd: Int32) {
        var path = request.path
        while path.hasSuffix("/") { path.removeLast() }
        if request.method == "GET" {
            if path.hasSuffix("/models") {
                let models = ["deepseek-chat", "deepseek-reasoner"].map { ["id": $0, "object": "model", "owned_by": "deepseek"] }
                sendJSON(fd, 200, ["object": "list", "data": models])
            } else if request.path == "/healthz" {
                sendJSON(fd, 200, ["ok": true])
            } else {
                sendJSON(fd, 404, ["error": ["message": "not found"]])
            }
            return
        }
        let parsed = request.body.isEmpty ? [String: Any]() : (try? JSONSerialization.jsonObject(with: request.body)) as? [String: Any]
        guard request.method == "POST", let body = parsed else {
            sendJSON(fd, 400, ["error": ["message": "invalid JSON body", "type": "invalid_request_error"]])
            return
        }
        guard path.hasSuffix("chat/completions") else {
            sendJSON(fd, 404, ["error": ["message": "not found"]])
            return
        }
        let model = (body["model"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "deepseek-chat"
        let (scripted, label) = plan(for: body)
        let messageCount = (body["messages"] as? [Any])?.count ?? 0
        var random = requestRandom(label)
        let index = lock.withLock {
            log.append("\(label) model=\(model) messages=\(messageCount)")
            captured.append(Captured(label: label, body: request.body))
            return captured.count - 1
        }
        if let error = scripted.httpError {
            sendJSON(fd, error.0, error.1)
            return
        }
        let reply: Captured.Reply?
        if body["stream"] as? Bool == true {
            reply = stream(scripted, model: model, reasoner: model.contains("reasoner"), body: body, fd: fd, random: &random)
        } else {
            let response = nonStream(scripted, model: model, random: &random)
            let message = ((response["choices"] as? [[String: Any]])?.first?["message"] as? [String: Any]) ?? [:]
            let calls = (message["tool_calls"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
            reply = Captured.Reply(content: message["content"] as? String ?? "", callIds: calls)
            sendJSON(fd, 200, response)
        }
        lock.withLock { captured[index].reply = reply }
    }

    private func nextAttempt(_ key: String) -> Int {
        lock.withLock {
            attempts[key, default: 0] += 1
            return attempts[key]!
        }
    }

    /// A generator for one request: seeded with its label and how many requests had that label before.
    private func requestRandom(_ label: String) -> FDSeedRandom {
        let count = lock.withLock {
            labelCounts[label, default: 0] += 1
            return labelCounts[label]!
        }
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        for byte in "\(label)#\(count)".utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01B3
        }
        return FDSeedRandom(seed: hash ^ seed)
    }

    /// A lowercase version 4 UUID, as Python's `str(uuid.uuid4())`, from the request's generator.
    private static func uuid(_ random: inout FDSeedRandom) -> String {
        var bytes: [UInt8] = []
        for _ in 0 ..< 2 {
            let value = random.next()
            for shift in stride(from: 56, through: 0, by: -8) { bytes.append(UInt8(truncatingIfNeeded: value >> UInt64(shift))) }
        }
        bytes[6] = (bytes[6] & 0x0F) | 0x40
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        let parts = [0 ..< 8, 8 ..< 12, 12 ..< 16, 16 ..< 20, 20 ..< 32].map { range in
            String(hex[hex.index(hex.startIndex, offsetBy: range.lowerBound) ..< hex.index(hex.startIndex, offsetBy: range.upperBound)])
        }
        return parts.joined(separator: "-")
    }

    private static func toolCallID(_ index: Int, _ random: inout FDSeedRandom) -> String {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789")
        return String(format: "call_%02d_", index) + String((0 ..< 24).map { _ in random.pick(alphabet) })
    }

    // MARK: Streaming

    static let fingerprint = "73542ed2c8053d571c85d712aa4ac397"

    /// Streams the plan; returns what was sent when the reply ended normally.
    @discardableResult
    private func stream(_ plan: Plan, model: String, reasoner: Bool, body: [String: Any], fd: Int32, random: inout FDSeedRandom) -> Captured.Reply? {
        let head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream; charset=utf-8\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n"
        guard Self.write(fd, Data(head.utf8)) else { return nil }
        let completionId = Self.uuid(&random)
        let created = Int(FDSeedClock.now.timeIntervalSince1970)
        func envelope(_ delta: [String: Any], finish: String? = nil, usage: Any = NSNull()) -> [String: Any] {
            [
                "id": completionId, "object": "chat.completion.chunk", "created": created, "model": model,
                "system_fingerprint": Self.fingerprint,
                "choices": [["index": 0, "delta": delta, "logprobs": NSNull(), "finish_reason": finish.map { $0 as Any } ?? NSNull()]],
                "usage": usage,
            ]
        }
        func send(_ payload: Any) -> Bool {
            let data = (payload as? String).map { Data($0.utf8) } ?? Self.json(payload)
            return Self.write(fd, Data("data: ".utf8) + data + Data("\n\n".utf8))
        }

        let first: [String: Any] = reasoner ? ["role": "assistant", "content": NSNull(), "reasoning_content": ""] : ["role": "assistant", "content": ""]
        guard send(envelope(first)) else { return nil }
        let reasoningPieces = plan.pieces.filter { $0.kind == "r" }.count
        let pause = reasoningPieces > 0 ? plan.reasoningSeconds / Double(reasoningPieces) : 0
        var completionText = ""
        var content = ""
        var callIds: [String] = []
        for (index, piece) in plan.pieces.enumerated() {
            if let stall = plan.stallAfter, index >= stall { break }
            let delta: [String: Any]
            if piece.kind == "r" {
                delta = ["content": NSNull(), "reasoning_content": piece.text]
                if pause > 0 { Thread.sleep(forTimeInterval: pause) }
            } else {
                delta = reasoner ? ["content": piece.text, "reasoning_content": NSNull()] : ["content": piece.text]
            }
            completionText += piece.text
            if piece.kind == "c" { content += piece.text }
            guard send(envelope(delta)) else { return nil }
        }
        if plan.stallAfter != nil {
            // Keep the connection open, as a stalled upstream would, until the client cancels.
            let deadline = Date().addingTimeInterval(120)
            while Date() < deadline, !isStopped {
                Thread.sleep(forTimeInterval: 0.5)
                guard Self.write(fd, Data(": keep-alive\n\n".utf8)) else { return nil }
            }
            return nil
        }
        for image in plan.images {
            guard send(envelope(["content": "", "images": [["type": "image_url", "image_url": ["url": image]]]])) else { return nil }
        }
        for (index, call) in plan.toolCalls.enumerated() {
            let id = Self.toolCallID(index, &random)
            callIds.append(id)
            var head: [String: Any] = ["index": index, "id": id, "type": "function", "function": ["name": call.name, "arguments": ""]]
            if call.gemini {
                let signature = Data("seed-thought-signature-\(index)-\(Self.uuid(&random))".utf8).base64EncodedString()
                head["extra_content"] = ["google": ["thought_signature": signature]]
            }
            guard send(envelope(["tool_calls": [head]])) else { return nil }
            for piece in Self.splitArguments(call.arguments) {
                guard send(envelope(["tool_calls": [["index": index, "function": ["arguments": piece]]]])) else { return nil }
            }
            completionText += call.arguments
        }
        if let error = plan.streamError {
            _ = send(error)
            return nil
        }
        let promptTokens = max(1, Self.pythonJSONLength(Self.strippingBinaryPayloads(body["messages"] ?? [Any]())) / 4)
        let completionTokens = max(1, completionText.unicodeScalars.count / 3)
        var usage: [String: Any] = [
            "prompt_tokens": promptTokens, "completion_tokens": completionTokens, "total_tokens": promptTokens + completionTokens,
            "prompt_tokens_details": ["cached_tokens": 0], "prompt_cache_hit_tokens": 0, "prompt_cache_miss_tokens": promptTokens,
        ]
        if reasoner {
            let reasoning = plan.pieces.filter { $0.kind == "r" }.reduce(0) { $0 + $1.text.unicodeScalars.count }
            usage["completion_tokens_details"] = ["reasoning_tokens": max(0, reasoning / 3)]
        }
        let last: [String: Any] = reasoner ? ["content": "", "reasoning_content": NSNull()] : ["content": ""]
        guard send(envelope(last, finish: plan.finish, usage: usage)) else { return nil }
        _ = send("[DONE]")
        return Captured.Reply(content: content, callIds: callIds, images: plan.images.count)
    }

    private func nonStream(_ plan: Plan, model: String, random: inout FDSeedRandom) -> [String: Any] {
        let content = plan.pieces.filter { $0.kind == "c" }.map(\.text).joined()
        let reasoning = plan.pieces.filter { $0.kind == "r" }.map(\.text).joined()
        var message: [String: Any] = ["role": "assistant", "content": content.isEmpty ? NSNull() as Any : content]
        if !reasoning.isEmpty { message["reasoning_content"] = reasoning }
        if !plan.toolCalls.isEmpty {
            var calls: [[String: Any]] = []
            for (index, call) in plan.toolCalls.enumerated() {
                calls.append(["index": index, "id": Self.toolCallID(index, &random), "type": "function", "function": ["name": call.name, "arguments": call.arguments]])
            }
            message["tool_calls"] = calls
        }
        return [
            "id": Self.uuid(&random), "object": "chat.completion", "created": Int(FDSeedClock.now.timeIntervalSince1970), "model": model,
            "system_fingerprint": Self.fingerprint,
            "choices": [["index": 0, "message": message, "logprobs": NSNull(), "finish_reason": plan.finish]],
            "usage": ["prompt_tokens": 1, "completion_tokens": 1, "total_tokens": 2],
        ]
    }

    /// Replaces base64 media payloads before estimating `prompt_tokens`, matching real providers that bill
    /// images/audio per visual/audio token rather than raw base64 byte length.
    private static func strippingBinaryPayloads(_ value: Any) -> Any {
        if let array = value as? [Any] {
            return array.map(strippingBinaryPayloads)
        }
        guard var dict = value as? [String: Any] else { return value }
        if dict["type"] as? String == "image_url",
           var imageURL = dict["image_url"] as? [String: Any],
           let url = imageURL["url"] as? String,
           url.hasPrefix("data:")
        {
            imageURL["url"] = "<image>"
            dict["image_url"] = imageURL
            return dict
        }
        if dict["type"] as? String == "input_audio",
           var audio = dict["input_audio"] as? [String: Any],
           audio["data"] is String
        {
            audio["data"] = "<audio>"
            dict["input_audio"] = audio
            return dict
        }
        for (key, item) in dict {
            dict[key] = strippingBinaryPayloads(item)
        }
        return dict
    }

    /// `len(json.dumps(value, ensure_ascii=False))` in Python: code points of the JSON text with `", "` and `": "`.
    private static func pythonJSONLength(_ value: Any) -> Int {
        let text = String(decoding: json(value), as: UTF8.self)
        var count = 0
        var inString = false
        var escaped = false
        for scalar in text.unicodeScalars {
            count += 1
            if inString {
                if escaped { escaped = false } else if scalar == "\\" { escaped = true } else if scalar == "\"" { inString = false }
            } else if scalar == "\"" {
                inString = true
            } else if scalar == "," || scalar == ":" {
                count += 1
            }
        }
        return count
    }

    // MARK: Plans

    /// What one response streams: pieces of reasoning ("r") and content ("c"), then images and tool calls.
    final class Plan {
        var pieces: [Piece] = []
        var toolCalls: [(name: String, arguments: String, gemini: Bool)] = []
        var images: [String] = []
        var finish = "stop"
        var httpError: (Int, [String: Any])?
        var streamError: [String: Any]?
        var stallAfter: Int?
        var reasoningSeconds = 0.0

        @discardableResult
        func reason(_ text: String) -> Plan {
            pieces += FDSeedScriptedServer.tokenize(text).map { (kind: "r", text: $0) }
            return self
        }

        @discardableResult
        func say(_ text: String, size: Int? = nil) -> Plan {
            let parts = size.map { FDSeedScriptedServer.slices(text, $0) } ?? FDSeedScriptedServer.tokenize(text)
            pieces += parts.map { (kind: "c", text: $0) }
            return self
        }

        @discardableResult
        func template(_ recorded: [Piece]) -> Plan {
            pieces += recorded
            return self
        }

        @discardableResult
        func call(_ name: String, _ arguments: String, gemini: Bool = false) -> Plan {
            toolCalls.append((name: name, arguments: arguments, gemini: gemini))
            finish = "tool_calls"
            return self
        }
    }

    struct Context {
        let scenario: String
        let turn: Int
        let round: Int
        let attempt: Int
        let body: [String: Any]

        var messages: [[String: Any]] { (body["messages"] as? [Any] ?? []).compactMap { $0 as? [String: Any] } }

        func countParts(_ type: String) -> Int {
            messages.reduce(0) { total, message in
                total + ((message["content"] as? [Any]) ?? []).count { ($0 as? [String: Any])?["type"] as? String == type }
            }
        }
    }

    private func recorded(_ name: String) -> [Piece] { templates[name] ?? [] }

    private func text(_ name: String) -> String { recorded(name).filter { $0.kind == "c" }.map(\.text).joined() }

    static func messageText(_ message: [String: Any]) -> String {
        if let text = message["content"] as? String { return text }
        if let parts = message["content"] as? [Any] {
            return parts.compactMap { $0 as? [String: Any] }.map { $0["text"] as? String ?? "" }.joined(separator: "\n")
        }
        return ""
    }

    /// Picks the plan: metadata and compression requests are recognised by their shape, everything else by marker.
    private func plan(for body: [String: Any]) -> (Plan, String) {
        let messages = (body["messages"] as? [Any] ?? []).compactMap { $0 as? [String: Any] }
        let tools = (body["tools"] as? [Any] ?? []).map { (($0 as? [String: Any])?["function"] as? [String: Any])?["name"] as? String ?? "" }
        let systemText = messages.filter { ["system", "developer"].contains($0["role"] as? String ?? "") }.map(Self.messageText).joined(separator: "\n")
        let allUser = messages.filter { $0["role"] as? String == "user" }.map(Self.messageText).joined(separator: "\n")

        if tools.contains("save_conversation_metadata") {
            let scenario = Self.captures(Self.markerPattern, in: allUser).last ?? "conversation"
            let icon = ["auto-rename": "\u{1F98A}", "template": "\u{1F310}"][scenario] ?? "\u{1F4AC}"
            let arguments = Self.pythonJSON([("title", "Seed \(scenario) renamed"), ("icon", icon)])
            return (Plan().call("save_conversation_metadata", arguments), "metadata scenario=\(scenario)")
        }
        if systemText.contains("summarization assistant") {
            let summary = "## Summary\n\n- The user asked for a word-count tutorial in Python \u{1F4CA}\n- The assistant explained `collections.Counter` with a code sample and a comparison table\n- Follow-up: a short English explanation of write-ahead logging\n\n**Open items:** none."
            return (Plan().say(summary), "compress")
        }
        if systemText.contains("durable working-state summary")
            || systemText.contains("evicted prefix")
            || allUser.contains("<conversation_records_jsonl>")
        {
            let attempt = nextAttempt("compact")
            let summary = "## Goal\nContinue the conversation (compaction \(attempt)).\n\n## Progress\n### Done\n- Earlier turns completed.\n\n## Next Steps\nAnswer the latest user turn."
            return (Plan().say(summary), "compact attempt=\(attempt)")
        }

        var markerIndex: Int?
        var scenario: String?
        var turn = 0
        for (index, message) in messages.enumerated() where message["role"] as? String == "user" {
            guard let found = Self.captures(Self.markerPattern, in: Self.messageText(message)).last else { continue }
            scenario = found
            markerIndex = index
            turn += 1
        }
        guard let scenario, let markerIndex else { return (Plan().template(recorded("chat_en")), "unmarked") }
        let round = messages[(markerIndex + 1)...].count { $0["role"] as? String == "assistant" }
        let attempt = nextAttempt("\(scenario) \(turn) \(round)")
        let context = Context(scenario: scenario, turn: turn, round: round, attempt: attempt, body: body)
        return (plan(context), "scenario=\(scenario) turn=\(turn) round=\(round) attempt=\(attempt)")
    }

    // MARK: Scenarios

    static let loremEN = "Durable storage needs a clear story for what happens when power fails halfway through a write. "
        + "A journal records intent first, then applies it, so recovery can always finish or undo the change. "

    static let edgeReplies = [
        // Right-to-left scripts mixed with emoji sequences.
        "\u{645}\u{631}\u{62D}\u{628}\u{64B}\u{627} \u{628}\u{627}\u{644}\u{639}\u{627}\u{644}\u{645}! \u{5E9}\u{5DC}\u{5D5}\u{5DD} \u{5E2}\u{5D5}\u{5DC}\u{5DD}! "
            + "Mixed \u{202B}RTL \u{5E2}\u{5D1}\u{5E8}\u{5D9}\u{5EA}\u{202C} text, family \u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}\u{200D}\u{1F466}, "
            + "flags \u{1F1EF}\u{1F1F5}\u{1F1EB}\u{1F1F7}, skin tones \u{1F44B}\u{1F3FD} and keycap 1\u{FE0F}\u{20E3}.",
        "\u{1F44D}",
        "Unclosed fence follows, with zero-width\u{200B}\u{200B}spaces and combining marks: e\u{301} a\u{308} \u{928}\u{93F}\n\n```swift\nlet x = 1\n// the fence never closes",
        "\n \n",
        "| \u{5217} A | Column B | \u{639}\u{645}\u{648}\u{62F} |\n|---|:---:|--:|\n| `code` | **bold** | $e^{i\\pi}+1=0$ |\n| \u{1F600} | \u{2014} | \\| pipe |\n\n> quote\n>> nested\n\n- [ ] todo\n- [x] done",
        "",
    ]

    private func plan(_ ctx: Context) -> Plan {
        switch ctx.scenario {
        case "chat-zh":
            if ctx.turn == 1 { return Plan().template(recorded("chat_zh_markdown")) }
            if ctx.turn == 2 { return Plan().template(recorded("chat_en")) }
            return Plan().say("\u{597D}\u{7684}\u{FF0C}\u{5DF2}\u{7ECF}\u{8BB0}\u{4E0B}\u{4E86} \u{1F44D} \u{2014} \u{4E0B}\u{6B21}\u{89C1}\u{FF01}")
        case "reasoning":
            let plan = Plan().template(recorded(ctx.turn % 2 == 1 ? "reasoner_zh" : "reasoner_en"))
            plan.reasoningSeconds = 2.3
            return plan
        case "edge-text":
            let text = Self.edgeReplies[(ctx.turn - 1) % Self.edgeReplies.count]
            return text.isEmpty ? Plan().reason("Only thinking, no visible answer this time.") : Plan().say(text)
        case "long-reply":
            let zh = text("chat_zh_markdown")
            let en = text("chat_en")
            var parts = ["# Long reply (seed)\n"]
            var index = 0
            while parts.reduce(0, { $0 + $1.utf8.count }) < 120 * 1024 {
                index += 1
                let body = index % 2 == 1 ? zh : en
                parts.append("\n\n## Part \(index)\n\n\(body)\n\n```text\nchecksum \(String(format: "%04d", index)) \(String(repeating: "#", count: index % 40))\n```\n")
            }
            return Plan().say(parts.joined(), size: 48)
        case "parallel-tools":
            guard ctx.round == 0 else { return Plan().say("**Summary after three parallel calls**\n\n" + text("chat_en")) }
            return Plan()
                .say("I'll look through your other conversations, open the two pictures in your shared folder and read the page at the same time.")
                .call("flowdown_script", Self.pythonJSON([
                    ("script", "var list = FlowDown.listConversations({limit: 3});\nreturn list.map(function (c) { return c.title; });"),
                    ("timeout", 10), ("reason", "List recent chats"),
                ]))
                .call("flowdown_script", Self.pythonJSON([
                    ("script", "var a = FlowDown.readImage(\"photo.jpg\");\nvar b = FlowDown.readImage(\"alpha.png\");\nreturn [a.width, b.width];"),
                    ("reason", "Open the pictures"),
                ]))
                .call("scrape_web_page", Self.pythonJSON([("url", "notaurl"), ("reason", "Read the page")]))
        case "tool-failures":
            guard ctx.round == 0 else {
                return Plan().say("None of the three calls worked: the calendar call was declined, there is no weather tool, and the script failed. \u{26A0}\u{FE0F}")
            }
            return Plan()
                .reason("The user wants the calendar, the weather and a script run. I will call all three tools; the weather tool may not exist.")
                .call("query_calendar_events", Self.pythonJSON([("start_date", "2026-12-15"), ("end_date", "2026-12-22"), ("reason", "Check next week")]), gemini: true)
                .call("get_weather", Self.pythonJSON([("city", "Tokyo")]), gemini: true)
                .call("flowdown_script", Self.pythonJSON([("script", "throw new Error(\"seed failure: the disk is full\")"), ("reason", "Run the cleanup")]), gemini: true)
        case "tool-cancel":
            guard ctx.round == 0 else { return Plan().say("Done.") }
            return Plan().say("Running the long job now.").call("flowdown_script", Self.pythonJSON([
                ("script", "var n = 0; for (var i = 0; i < 1000; i++) { n += i; } return n;"), ("reason", "Long job"),
            ]))
        case "tool-round-limit":
            let plan = Plan()
            if ctx.round % 16 == 0 { plan.say("Trying again (round \(ctx.round + 1)).") }
            return plan.call("scrape_web_page", Self.pythonJSON([("url", "bad-url-\(ctx.round + 1)")]))
        case "generated-image":
            let plan = Plan()
            if ctx.turn % 2 == 1 { plan.say("Here is the picture you asked for \u{1F3A8}") }
            plan.images.append("data:image/png;base64," + Self.makePNG(width: 96, height: 64, seed: ctx.turn).base64EncodedString())
            return plan
        case "errors":
            let plan = Plan()
            if ctx.turn == 1 {
                plan.httpError = (500, ["error": ["message": "Internal server error (seed scenario)", "type": "server_error", "param": NSNull(), "code": "internal_error"]])
                return plan
            }
            if ctx.turn == 2 {
                plan.reason("Let me think about this carefully before answering")
                plan.streamError = ["error": ["message": "Stream interrupted: upstream overloaded (seed scenario)", "type": "service_unavailable_error", "param": NSNull(), "code": "overloaded"]]
                return plan
            }
            return plan.say("Back to normal now. \u{2705}")
        case "cancel-stream":
            let plan = Plan().reason("Planning a long answer").say("This answer will be cut short because the user stops it")
            plan.stallAfter = plan.pieces.count
            return plan
        case "retry-restore":
            if ctx.turn >= 2 { return Plan().say("Glad that version works for you. \u{1F44D}") }
            let styles = ["plain", "bulleted", "with an emoji", "in one sentence", "formal"]
            let style = styles[(ctx.attempt - 1) % styles.count]
            return Plan().reason("Attempt \(ctx.attempt): answer \(style).").say("Version \(ctx.attempt) (\(style)): " + Self.loremEN)
        case "edit-delete":
            return Plan().say("Reply to message \(ctx.turn) (attempt \(ctx.attempt)). " + Self.loremEN)
        case "attachments-vision", "attachments-text":
            let images = ctx.countParts("image_url")
            let audio = ctx.countParts("input_audio")
            let userText = ctx.messages.filter { $0["role"] as? String == "user" }.map(Self.messageText).joined(separator: "\n")
            let listed = Self.captures(Self.attachmentNamePattern, in: userText).filter { !$0.hasPrefix("seed:") }.joined(separator: ", ")
            return Plan().say("I received \(images) image(s) and \(audio) audio clip(s) in this request. Text attachments: \(listed.isEmpty ? "none" : listed).")
        case "prompt-cache-trim":
            // Trimmed requests no longer show every earlier turn, so the user text names the turn.
            let users = ctx.messages.filter { $0["role"] as? String == "user" }.map(Self.messageText)
            let turn = users.last.flatMap { Self.captures(Self.turnPattern, in: $0).first }.flatMap { Int($0) } ?? ctx.turn
            return Plan().say("Turn \(turn). " + String(repeating: Self.loremEN, count: 40), size: 32)
        case "prompt-cache-reset":
            return Plan().say("Turn \(ctx.turn): noted. The cache state is whatever the client decided.")
        case "template":
            return Plan().say("Bonjour ! \u{2192} Hello! (translated by the seed template)")
        // Commit 8's acceptance runs (FDConvAcceptanceTests): the same replies on today's path and the 6.0 path.
        case "accept-tools":
            if ctx.round > 0 {
                let summaries = ["Kyoto and Osaka are both sunny, and the ping came back.", "The notes stay private, as you declined.", "Neither call worked: one failed and the other tool does not exist."]
                return Plan().say(ctx.turn <= summaries.count ? summaries[ctx.turn - 1] : "Done.")
            }
            switch ctx.turn {
            case 1:
                return Plan().say("Looking up both cities and pinging.")
                    .call("lookup", Self.pythonJSON([("query", "Kyoto")])).call("lookup", Self.pythonJSON([("query", "Osaka")])).call("ping", "{}")
            case 2: return Plan().call("private_notes", "{}")
            case 3: return Plan().call("broken", "{}").call("missing_tool", Self.pythonJSON([("city", "Tokyo")]))
            default: return Plan().say("Turn \(ctx.turn): " + Self.loremEN)
            }
        case "accept-errors":
            switch ctx.turn {
            case 1:
                let plan = Plan()
                plan.httpError = (400, ["error": ["message": "Bad request (seed scenario)", "type": "invalid_request_error", "param": NSNull(), "code": "invalid_request"]])
                return plan
            case 2:
                // Part of a reply, then an error kwwk does not retry (`invalid_argument` is an invalid request), so both
                // paths send this request once.
                let plan = Plan().say("Here is the first half of the answer, and then")
                plan.streamError = ["error": ["message": "Stream interrupted (seed scenario)", "type": "invalid_request_error", "param": NSNull(), "code": "invalid_argument"]]
                return plan
            case 3:
                let plan = Plan().say("This answer stops halfway because the user stops it")
                plan.stallAfter = plan.pieces.count
                return plan
            default: return Plan().say("Turn \(ctx.turn) after an error and a stop. " + Self.loremEN)
            }
        case "accept-images":
            // Generated images (OpenRouter's `delta.images` data URLs): with text, without text (two), with a call.
            let image = { (seed: Int) in "data:image/png;base64," + Self.makePNG(width: 48, height: 32, seed: seed).base64EncodedString() }
            switch (ctx.turn, ctx.round) {
            case (1, _):
                let plan = Plan().say("Here is a soft gradient.")
                plan.images.append(image(1))
                return plan
            case (2, _):
                let plan = Plan()
                plan.images += [image(2), image(3)]
                return plan
            case (3, 0):
                let plan = Plan().say("Drawing it, then looking it up.").call("lookup", Self.pythonJSON([("query", "gradients")]))
                plan.images.append(image(4))
                return plan
            case (3, _): return Plan().say("The lookup says gradients are smooth.")
            default: return Plan().say("Turn \(ctx.turn): no picture this time. " + Self.loremEN)
            }
        case "accept-retry", "accept-edit", "accept-delete":
            return Plan().say("Reply \(ctx.turn), attempt \(ctx.attempt). " + Self.loremEN + Self.loremEN)
        default:
            return Plan().template(recorded(ctx.turn % 2 == 1 ? "chat_en" : "chat_zh_markdown"))
        }
    }

    // MARK: Text

    // The Python server's patterns, in ICU syntax.
    static let markerPattern = try! NSRegularExpression(pattern: #"\[seed:([a-z0-9][a-z0-9-]*)\]"#)
    static let attachmentNamePattern = try! NSRegularExpression(pattern: #"^\[([^\]\n]+)\]"#, options: [.anchorsMatchLines])
    static let turnPattern = try! NSRegularExpression(pattern: #"Turn (\d+):"#)
    static let tokenPattern = try! NSRegularExpression(
        pattern: #"[\x{3400}-\x{9fff}\x{f900}-\x{faff}]{1,2}|[\x{3000}-\x{303f}\x{ff00}-\x{ffef}]|\s*[A-Za-z]+|\s*[0-9]{1,3}|\s+|[\x{1F000}-\x{1FAFF}]\x{FE0F}?|."#,
    )
    static let argumentPattern = try! NSRegularExpression(pattern: #"\{"|": "|", "|":|"\}|\s*[A-Za-z]+|\s*[0-9]+|[^A-Za-z0-9]"#)

    /// Every match (group 0), cut on UTF-16 offsets, so a combining mark is a piece of its own as in Python.
    static func matches(_ regex: NSRegularExpression, in text: String) -> [String] {
        let string = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: string.length)).map { string.substring(with: $0.range) }
    }

    /// Group 1 of every match.
    static func captures(_ regex: NSRegularExpression, in text: String) -> [String] {
        let string = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: string.length)).compactMap { match in
            match.range(at: 1).location == NSNotFound ? nil : string.substring(with: match.range(at: 1))
        }
    }

    static func tokenize(_ text: String) -> [String] { matches(tokenPattern, in: text) }

    /// Python's `text[i:i + size]` slices: by code points.
    static func slices(_ text: String, _ size: Int) -> [String] {
        let scalars = Array(text.unicodeScalars)
        return stride(from: 0, to: scalars.count, by: size).map { start in
            var view = String.UnicodeScalarView()
            view.append(contentsOf: scalars[start ..< min(start + size, scalars.count)])
            return String(view)
        }
    }

    /// Splits tool arguments the way DeepSeek streams them: `{"`, `city`, `"`, `: "`, `Tokyo`, `"`, `}`.
    static func splitArguments(_ arguments: String) -> [String] {
        let pieces = matches(argumentPattern, in: arguments)
        return pieces.joined() == arguments ? pieces : slices(arguments, 4)
    }

    /// `json.dumps(arguments, ensure_ascii=False)` for an ordered dict of strings and integers.
    static func pythonJSON(_ pairs: [(String, Any)]) -> String {
        "{" + pairs.map { key, value in
            let encoded = (value as? Int).map { String($0) } ?? pythonString(value as? String ?? "")
            return pythonString(key) + ": " + encoded
        }.joined(separator: ", ") + "}"
    }

    static func pythonString(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            default:
                if scalar.value < 0x20 { out += String(format: "\\u%04x", scalar.value) } else { out.unicodeScalars.append(scalar) }
            }
        }
        return out + "\""
    }

    /// A small RGBA gradient PNG (the Python server's pixels).
    static func makePNG(width: Int, height: Int, seed: Int) -> Data {
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0 ..< height {
            for x in 0 ..< width {
                let offset = (y * width + x) * 4
                pixels[offset] = UInt8((x * 255 / width + seed * 40) % 256)
                pixels[offset + 1] = UInt8((y * 255 / height) % 256)
                pixels[offset + 2] = UInt8((seed * 77) % 256)
                pixels[offset + 3] = 255
            }
        }
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let image = CGImage(
                  width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent,
              )
        else { return Data() }
        return UIImage(cgImage: image).pngData() ?? Data()
    }
}
