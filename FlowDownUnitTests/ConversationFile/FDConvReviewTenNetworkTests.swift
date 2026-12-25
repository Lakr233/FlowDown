@testable import ChatClientKit
@preconcurrency @testable import FlowDown
import Foundation
import KWWKAI
@testable import Storage
import Testing

/// Commit 11's fix of the network issue found on the simulator on commit 10 (N-1): a send on the 6.0 path failed at
/// once with "The network connection was lost", sent on a connection left idle that the server had closed. A request
/// now goes out on a session of its own (`KWWKPerRequestHTTPClient`), as today's, against a server in the test process
/// that forgets a connection once it has answered on it, as one closed while idle whose close never reached the app.
@Suite(.serialized, .globalAppState)
struct FDConvReviewTenNetworkTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    typealias S = FDConvSessionTests

    enum Route: String, CaseIterable, Sendable, CustomTestStringConvertible {
        /// kwwk's chat completions provider sends through the client itself.
        case completions
        /// With body fields it sends through `KWWKRewritingHTTPClient`.
        case completionsWithBodyFields
        /// The Responses provider always sends through `KWWKRewritingHTTPClient`.
        case responses

        var testDescription: String { rawValue }
        var path: String { self == .responses ? "/v1/responses" : "/v1/chat/completions" }
        var format: CloudModel.ResponseFormat { self == .responses ? .responses : .chatCompletions }
        var bodyFields: String { self == .completionsWithBodyFields ? #"{"fd_body_field":"n1"}"# : "" }
    }

    /// Two messages a moment apart in a conversation on the 6.0 path, its cloud model on the server, nothing in the
    /// session replaced (the session's own `httpClient`, as the app sends): the connection the first reply came on is
    /// gone when the second goes out. The second reply arrives, as today's would; before, the second request went out on
    /// the first one's connection, was reset, and the turn ended with "The network connection was lost".
    @Test(arguments: Route.allCases) @MainActor
    func `a message sent after the server closed the last reply's connection gets its reply`(route: Route) async throws {
        let server = KWWKIdleClosingServer()
        try server.start()
        defer { server.stop() }
        try await Self.withConversation(endpoint: server.endpoint(route.path), route: route) { session, modelID in
            try await Self.send("One.", in: session, modelID: modelID)
            try await Task.sleep(for: .milliseconds(300))
            try await Self.send("Two.", in: session, modelID: modelID)

            let engine = try #require(session.engine)
            let replies = S.replies(engine.store.tree)
            let described = replies.map { "\($0.stopReason) \(FDConvDisplayRows.texts($0.content))" + ($0.errorMessage.map { " (\($0))" } ?? "") }
            #expect(described == ["stop Reply 1.", "stop Reply 2."], "\(described)")
            let requests = server.requests
            #expect(requests.map(\.reused) == [false, false], "each request on a connection of its own: \(requests.map(\.reused))")
            #expect(requests.allSatisfy { $0.path == route.path })
            if route == .completionsWithBodyFields {
                #expect(requests.allSatisfy { String(decoding: $0.body, as: UTF8.self).contains("fd_body_field") }, "sent through the rewriting client")
            }
        }
    }

    /// Every request gets a new session, and the session is invalidated once its request ends (read to the end, dropped
    /// unread as a stopped reply is, or sent with kwwk's timeout): it lets go of its delegate, which only a session not
    /// invalidated keeps (a session made beside them, used once and never invalidated, still has its delegate then), and
    /// the session itself goes. Seen here about 10 s after the last request ended, the three sessions at once.
    @Test @MainActor
    func `each request goes out on a session of its own, invalidated once the request ends`() async throws {
        let server = KWWKIdleClosingServer()
        try server.start()
        defer { server.stop() }
        let sessions = Sessions()
        let client = KWWKPerRequestHTTPClient(opened: { sessions.add($0) })
        let url = try #require(URL(string: server.endpoint("/v1/chat/completions")))
        let json = ["Content-Type": "application/json"]

        let (first, body) = try await client.stream(url: url, method: "POST", headers: json, body: Data("{}".utf8), cancellation: nil)
        var read = Data()
        for try await chunk in body {
            read.append(chunk)
        }
        #expect(first.statusCode == 200 && String(decoding: read, as: UTF8.self).contains("Reply 1."))

        let (second, _) = try await client.stream(url: url, method: "POST", headers: json, body: Data("{}".utf8), cancellation: nil)
        #expect(second.statusCode == 200)

        let (third, rest) = try await client.stream(url: url, method: "POST", headers: json, body: Data("{}".utf8), cancellation: nil, timeoutSeconds: 30)
        for try await _ in rest {}
        #expect(third.statusCode == 200)
        #expect(sessions.made == 3 && sessions.repeated == 0, "a session per request: \(sessions.made), \(sessions.repeated) used again")

        weak var bystander: Bystander?
        weak var bystanderSession: URLSession?
        do {
            let delegate = Bystander()
            let session = URLSession(configuration: KWWKPerRequestHTTPClient.configuration(), delegate: delegate, delegateQueue: nil)
            bystander = delegate
            bystanderSession = session
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.httpBody = Data("{}".utf8)
            _ = try await session.data(for: request)
        }
        defer { bystanderSession?.invalidateAndCancel() }

        let ended = ContinuousClock.now
        var gone: [Int: Duration] = [:]
        while gone.count < sessions.made, ContinuousClock.now - ended < .seconds(30) {
            for (index, state) in sessions.states.enumerated() where !state.session && !state.delegate && gone[index] == nil {
                gone[index] = ContinuousClock.now - ended
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        let times = gone.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }
        print("[N-1] sessions and their delegates gone after: \(times)")
        #expect(gone.count == 3, "sessions and delegates gone: \(times), still there: \(sessions.states)")
        #expect(bystander != nil, "a session not invalidated keeps its delegate (its session \(bystanderSession == nil ? "gone" : "there"))")
        #expect(server.requests.map(\.reused) == [false, false, false, false])
    }

    /// A long conversation goes out as it is, once, as today's: not every server reads a compressed request.
    @Test
    func `a long request goes out uncompressed`() async throws {
        let server = KWWKIdleClosingServer()
        try server.start()
        defer { server.stop() }
        let url = try #require(URL(string: server.endpoint("/v1/chat/completions")))
        let long = Data(#"{"messages":[{"role":"user","content":"\#(String(repeating: "A long question. ", count: 4096))"}]}"#.utf8)
        let (_, body) = try await KWWKPerRequestHTTPClient().stream(
            url: url, method: "POST", headers: ["Content-Type": "application/json"], body: long, cancellation: nil,
        )
        for try await _ in body {}

        let requests = server.requests
        #expect(requests.map { $0.headers["content-encoding"] } == [nil])
        #expect(requests.map(\.body) == [long])
    }

    /// The session is today's: the headers today's session adds reach the server the same (a request's own header wins),
    /// and both timeouts are the app's for a streaming request (`ModelManager.streamingTimeout`).
    @Test
    func `the session is configured as today's streaming session`() async throws {
        let server = KWWKIdleClosingServer()
        try server.start()
        defer { server.stop() }
        let url = try #require(URL(string: server.endpoint("/v1/chat/completions")))

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data("{}".utf8)
        for await event in EventSource().dataTask(for: request).events() {
            if case .closed = event { break }
        }
        let (_, body) = try await KWWKPerRequestHTTPClient().stream(
            url: url, method: "POST", headers: ["Content-Type": "application/json"], body: Data("{}".utf8), cancellation: nil,
        )
        for try await _ in body {}

        let requests = server.requests
        try #require(requests.count == 2)
        let today = requests[0].headers, kwwk = requests[1].headers
        #expect(today["accept"] == "text/event-stream" && today["cache-control"] == "no-store", "\(today)")
        for name in ["accept", "cache-control", "last-event-id", "content-type"] {
            #expect(kwwk[name] == today[name], "\(name): \(kwwk[name] ?? "none") against today's \(today[name] ?? "none")")
        }
        let configuration = KWWKPerRequestHTTPClient.configuration()
        #expect(ModelManager.streamingTimeout == 900)
        #expect(configuration.timeoutIntervalForRequest == ModelManager.streamingTimeout)
        #expect(configuration.timeoutIntervalForResource == ModelManager.streamingTimeout)
        #expect(configuration.requestCachePolicy == URLSessionConfiguration.default.requestCachePolicy)
        #expect(configuration.httpShouldSetCookies == URLSessionConfiguration.default.httpShouldSetCookies)
        #expect(configuration.allowsCellularAccess && configuration.connectionProxyDictionary == nil)
    }

    // MARK: Support

    /// The delegate of a session made beside the client's.
    final class Bystander: NSObject, URLSessionDataDelegate {}

    /// The sessions a client made, and their delegates, held weakly.
    final class Sessions: @unchecked Sendable {
        private struct Held {
            weak var session: URLSession?
            weak var delegate: AnyObject?
        }

        private let lock = NSLock()
        private var held: [Held] = []

        private var again = 0

        func add(_ session: URLSession) {
            lock.withLock {
                if held.contains(where: { $0.session === session }) { again += 1 }
                held.append(Held(session: session, delegate: session.delegate.map { $0 as AnyObject }))
            }
        }

        var made: Int { lock.withLock { held.count } }
        /// Requests that got a session an earlier one had.
        var repeated: Int { lock.withLock { again } }
        var states: [(session: Bool, delegate: Bool)] { lock.withLock { held.map { ($0.session != nil, $0.delegate != nil) } } }
    }

    @MainActor
    static func send(_ text: String, in session: ConversationSession, modelID: ModelManager.ModelIdentifier) async throws {
        let finished = ConvTest.Flag()
        session.doInfere(modelID: modelID, inputObject: .init(text: text, attachments: [], options: [.tools: .bool(false)])) { finished.value = true }
        try await ConvTest.waitUntil(timeout: .seconds(30)) { finished.value }
        try await DataAreaQueue.conversation(session.id).perform {}
    }

    @MainActor
    static func withConversation(
        endpoint: String, route: Route, _ body: @MainActor (ConversationSession, ModelManager.ModelIdentifier) async throws -> Void,
    ) async throws {
        let manager = ModelManager.shared
        let model = CloudModel(
            deviceId: Storage.deviceId, model_identifier: "gpt-4.1", endpoint: endpoint, token: KWWKParity.token, bodyFields: route.bodyFields,
            context: .medium_64k, capabilities: [], response_format: route.format,
        )
        manager.insertCloudModel(model)
        let areaRoot = FileManager.default.temporaryDirectory.appendingPathComponent("fdconv-network-\(UUID().uuidString)", isDirectory: true)
        let area = LocalDataArea(rootURL: areaRoot, versions: FakeVersionProvider())
        let root = area.conversationsURL
        let localDir = areaRoot.appendingPathComponent("Local", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: localDir, withIntermediateDirectories: true)
        DataAreaRegistry.register(area)
        DataAreaRegistry.registerLocalState(localDir, forConversationsRoot: root)
        let originalRoot = FDConvSession.packageRoot
        FDConvSession.packageRoot = { root }
        func cleanUp() async {
            await DataAreaQueue.drainAllQueues()
            FDConvSession.packageRoot = originalRoot
            DataAreaRegistry.unregisterLocalState(forConversationsRoot: root)
            DataAreaRegistry.unregister(area)
            manager.removeCloudModel(identifier: model.id)
            try? FileManager.default.removeItem(at: areaRoot)
        }
        do {
            try await ConvTest.withSession(modelID: model.id, shouldAutoRename: false, setChatModel: true) { _, session in
                _ = try #require(session.engine, "sessions run on the 6.0 path")
                try await body(session, model.id)
            }
            await cleanUp()
        } catch {
            await cleanUp()
            throw error
        }
    }
}

/// A model server in the test process, on 127.0.0.1: it answers a request with a reply (`Reply <n>.`, chat completions
/// or Responses by the path) and keeps the connection open, then forgets it: a request sent on it again is reset as soon
/// as it arrives, as a connection closed while idle (by the server, or something on the way, its close never seen by
/// the app) is when used again. Every request is logged with its headers and body, and whether it came on a connection
/// that had answered before.
final class KWWKIdleClosingServer: @unchecked Sendable {
    struct Failure: Error, CustomStringConvertible { let description: String }

    struct Request {
        let path: String
        /// Lowercased names.
        let headers: [String: String]
        let body: Data
        let reused: Bool
    }

    private let lock = NSLock()
    private var log: [Request] = []
    private var stopped = false
    private var answered = 0
    private(set) var port: UInt16 = 0

    var requests: [Request] { lock.withLock { log } }
    private var isStopped: Bool { lock.withLock { stopped } }

    func endpoint(_ path: String) -> String { "http://127.0.0.1:\(port)\(path)" }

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
        guard bound == 0, listen(fd, 16) == 0 else {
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
        thread.name = "kwwk-idle-closing-server"
        thread.start()
    }

    func stop() { lock.withLock { stopped = true } }

    private func acceptLoop(_ fd: Int32) {
        defer { close(fd) }
        while !isStopped {
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&descriptor, 1, 200) > 0 else { continue }
            let client = accept(fd, nil, nil)
            guard client >= 0 else { continue }
            _ = fcntl(client, F_SETFL, fcntl(client, F_GETFL) & ~O_NONBLOCK)
            var on: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            var timeout = timeval(tv_sec: 20, tv_usec: 0)
            setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            let worker = Thread { [self] in serve(client) }
            worker.start()
        }
    }

    /// The first request on a connection is answered and the connection kept; the next one is reset.
    private func serve(_ fd: Int32) {
        var answeredHere = false
        while let request = Self.readRequest(fd, reused: answeredHere) {
            let number: Int = lock.withLock {
                log.append(request)
                if !request.reused { answered += 1 }
                return answered
            }
            if request.reused {
                var reset = Darwin.linger(l_onoff: 1, l_linger: 0)
                setsockopt(fd, SOL_SOCKET, SO_LINGER, &reset, socklen_t(MemoryLayout<Darwin.linger>.size))
                close(fd)
                return
            }
            let body = request.path.hasSuffix("/responses") ? Self.responsesReply("Reply \(number).") : Self.completionsReply("Reply \(number).")
            let head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: \(body.count)\r\n\r\n"
            guard Self.write(fd, Data(head.utf8) + body) else { break }
            answeredHere = true
        }
        close(fd)
    }

    private static func readRequest(_ fd: Int32, reused: Bool) -> Request? {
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
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let length = headers["content-length"].flatMap { Int($0) } ?? 0
        var body = Data(buffer[headerEnd.upperBound...])
        while body.count < length {
            let count = read(fd, &chunk, chunk.count)
            guard count > 0 else { return nil }
            body.append(contentsOf: chunk[0 ..< count])
        }
        return Request(path: String(requestLine[1]), headers: headers, body: Data(body.prefix(length)), reused: reused)
    }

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

    static func completionsReply(_ text: String) -> Data {
        Data(FDConvSessionTests.Script.text(text).joined().utf8)
    }

    static func responsesReply(_ text: String) -> Data {
        let events: [[String: Any]] = [
            ["type": "response.created", "response": ["id": "resp_n1", "status": "in_progress"]],
            ["type": "response.output_item.added", "output_index": 0, "item": ["type": "message", "id": "msg_n1", "role": "assistant"]],
            ["type": "response.content_part.added", "output_index": 0, "content_index": 0, "part": ["type": "output_text", "text": ""]],
            ["type": "response.output_text.delta", "output_index": 0, "content_index": 0, "delta": text],
            ["type": "response.content_part.done", "output_index": 0, "content_index": 0],
            ["type": "response.output_item.done", "output_index": 0, "item": ["type": "message", "id": "msg_n1", "role": "assistant"]],
            ["type": "response.completed", "response": ["id": "resp_n1", "status": "completed"]],
        ]
        var data = Data()
        for event in events {
            let json = (try? JSONSerialization.data(withJSONObject: event, options: [.sortedKeys])) ?? Data()
            data.append(Data("event: \(event["type"] as? String ?? "")\ndata: ".utf8) + json + Data("\n\n".utf8))
        }
        return data
    }
}
