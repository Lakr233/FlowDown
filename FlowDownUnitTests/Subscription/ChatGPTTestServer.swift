@testable import FlowDown
import Foundation
import KWWKAI
import os
@testable import Storage

/// OpenAI's part of the sign-in, in this process: of the one `kwwk` has (`login`, `kwwkClient`), and of the one before it,
/// which is only renewed and ended any more (`client`, `formerCredential`). Hosts are made up, so nothing can reach the
/// real one.
final class ChatGPTTestServer: @unchecked Sendable {
    enum Trouble {
        case network(URLError.Code)
        case refusal(status: Int, code: String)
        /// The code inside an object, as the rest of OpenAI's API has it.
        case nestedRefusal(status: Int, code: String)
        case body(status: Int, String)
        case hang
    }

    struct Issued { var challenge, redirectURI: String }

    struct State {
        var authorizeQueries: [[String: String]] = []
        /// To exchange a code or to renew, of either kind.
        var tokenRequests: [[String: String]] = []
        /// The headers of those `kwwk` sent.
        var tokenHeaders: [[String: String]] = []
        /// Of either kind, told apart by the client.
        var revocations: [[String: String]] = []
        var revocationHeaders: [[String: String]] = []
        var counter = 0
        var codes: [String: Issued] = [:]
        /// The one refresh token each client can use.
        var refreshTokens: [String: String] = [:]
        /// What the next requests meet instead of an answer.
        var tokenTrouble: [Trouble] = []
        var revokeTrouble: [Trouble] = []
        var tokenDelay: TimeInterval = 0
        var subject = "user-1"
        var email: String? = "a+b@example.com"
        var scope = "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct"
        var expiresIn = 3600
        var earliestRefreshAt: Any?
    }

    let host = "chatgpt-\(UUID().uuidString.prefix(8).lowercased()).example.com"
    let state = OSAllocatedUnfairLock(uncheckedState: State())

    init() { ChatGPTStubProtocol.setServer(self, host: host) }

    func update(_ change: (inout State) -> Void) { state.withLockUnchecked { change(&$0) } }
    func read<T>(_ value: (State) -> T) -> T { state.withLockUnchecked { value($0) } }

    var client: ChatGPTOAuthClient {
        var endpoints = ChatGPTOAuthClient.Endpoints()
        endpoints.token = url("token")
        endpoints.revoke = url("revoke")
        endpoints.revokeCodex = url("codex-revoke")
        return ChatGPTOAuthClient(endpoints: endpoints) { $0.protocolClasses = [ChatGPTStubProtocol.self] }
    }

    /// What `kwwk` and the keyboard ask through, whatever address they have.
    var kwwkClient: any HTTPClient { KWWKClient(server: self) }

    private struct KWWKClient: HTTPClient {
        let server: ChatGPTTestServer

        func stream(
            url: URL, method _: String, headers: [String: String], body: Data?, cancellation _: CancellationHandle?,
        ) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, any Error>) {
            let form = ChatGPTTestServer.form(body ?? Data())
            let reply = switch url.absoluteString {
            case "https://auth.openai.com/oauth/token": server.codexToken(form, headers: headers)
            case "https://auth.openai.com/api/accounts/oauth/token": server.state.withLockUnchecked { server.formerToken(form, &$0) }
            default: throw URLError(.cannotFindHost)
            }
            switch reply {
            case .hang:
                try await Task.sleep(for: .seconds(600))
                throw URLError(.timedOut)
            case let .failure(error): throw error
            case let .answer(status, body, delay):
                try await Task.sleep(for: .seconds(delay))
                let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: server.headers)!
                return (response, AsyncThrowingStream { continuation in
                    continuation.yield(body)
                    continuation.finish()
                })
            }
        }
    }

    private func url(_ path: String) -> URL { URL(string: "https://\(host)/\(path)")! }

    // MARK: Sign-in page

    /// The sign-in the app has, on any port that is free instead of the one OpenAI has for it.
    var login: SubscriptionSignIn.KWWKLoginHandler {
        { storeID, callbacks, _, client in
            guard storeID == "openai-codex" else { throw URLError(.unsupportedURL) }
            var callbacks = callbacks
            callbacks.loopback = { [loopback = callbacks.loopback] host, _, path in try loopback(host, 0, path) }
            return try await OAuthLogin.loginOpenAICodex(callbacks: callbacks, client: client)
        }
    }

    /// The person allowed it: where the page sends the browser.
    func allow(_ page: URL, changing change: (inout [String: String?]) -> Void = { _ in }) -> URL {
        let query = note(page)
        let code: String = state.withLockUnchecked {
            $0.counter += 1
            let code = "code-secret-\($0.counter)"
            $0.codes[code] = Issued(challenge: query["code_challenge"] ?? "", redirectURI: query["redirect_uri"] ?? "")
            return code
        }
        var answer: [String: String?] = ["code": code, "state": query["state"]]
        change(&answer)
        return callback(query, answer)
    }

    func deny(_ page: URL, because reason: String? = nil) -> URL {
        let query = note(page)
        return callback(query, ["error": "access_denied", "error_description": reason, "state": query["state"]])
    }

    private func note(_ page: URL) -> [String: String] {
        let query = Self.query(page)
        update { $0.authorizeQueries.append(query) }
        return query
    }

    private func callback(_ query: [String: String], _ answer: [String: String?]) -> URL {
        URL(string: query["redirect_uri"]! + "?" + answer.compactMap { name, value in value.map { "\(name)=\($0)" } }.joined(separator: "&"))!
    }

    static func query(_ url: URL) -> [String: String] {
        Dictionary((URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { _, latest in latest })
    }

    // MARK: Requests

    /// What somebody has who signed in before `kwwk` did it.
    func formerCredential(clientID: String = "oaiapp_1", expiresIn: TimeInterval = 3600) -> SubscriptionCredential {
        let pair = issue(to: clientID)
        return SubscriptionCredential(
            .init(access: pair.access, refresh: pair.refresh, id: nil, expiresAt: .now.addingTimeInterval(expiresIn), earliestRefreshAt: nil, scopes: read { $0.scope }.split(separator: " ").map(String.init)),
            clientID: clientID, subject: "user-1",
        )
    }

    /// What somebody has whom `kwwk` signed in.
    func codexCredential(expiresIn: TimeInterval = 3600) -> SubscriptionCredential {
        let pair = state.withLockUnchecked { Self.issueCodex(&$0) }
        let credentials = OAuthCredentials(
            access: pair.access, refresh: pair.refresh, expires: Int64((Date.now.timeIntervalSince1970 + expiresIn) * 1000),
            extras: ["accountId": .string("workspace-1")],
        )
        return SubscriptionCredential(kwwk: credentials, provider: .chatGPT, storeID: "openai-codex", subject: "workspace-1:user-1")
    }

    /// A pair this client can renew with, as if somebody had signed in before.
    func issue(to clientID: String) -> (access: String, refresh: String) {
        state.withLockUnchecked { Self.issue(to: clientID, &$0) }
    }

    private static func issue(to clientID: String, _ state: inout State) -> (access: String, refresh: String) {
        state.counter += 1
        let pair = ("access-secret-\(state.counter)", "refresh-secret-\(state.counter)")
        state.refreshTokens[clientID] = pair.1
        return pair
    }

    private static func issueCodex(_ state: inout State) -> (access: String, refresh: String) {
        let pair = issue(to: ChatGPTOAuthClient.codexClientID, &state)
        var claims: [String: Any] = ["jti": pair.access, "https://api.openai.com/auth": ["chatgpt_account_id": "workspace-1", "chatgpt_user_id": state.subject]]
        claims["https://api.openai.com/profile"] = state.email.map { ["email": $0] }
        return (jwt(claims), pair.refresh)
    }

    /// Nobody checks the signature of an access token.
    static func jwt(_ claims: [String: Any]) -> String {
        let parts = [["alg": "none"], claims].map { (part: [String: Any]) in
            try! JSONSerialization.data(withJSONObject: part, options: .sortedKeys).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        }
        return parts.joined(separator: ".") + ".c2ln"
    }

    fileprivate enum Reply {
        case answer(status: Int, body: Data, delay: TimeInterval)
        case failure(URLError)
        case hang
    }

    fileprivate func reply(to request: URLRequest, body: Data) -> Reply {
        state.withLockUnchecked { state in
            switch request.url!.lastPathComponent {
            case "token": return formerToken(Self.form(body), &state)
            case "revoke", "codex-revoke":
                let isCodex = request.url!.lastPathComponent == "codex-revoke"
                state.revocations.append(isCodex ? (try? JSONDecoder().decode([String: String].self, from: body)) ?? [:] : Self.form(body))
                state.revocationHeaders.append(request.allHTTPHeaderFields ?? [:])
                if !state.revokeTrouble.isEmpty { return Self.reply(state.revokeTrouble.removeFirst()) }
                return .answer(status: 200, body: Data(), delay: 0)
            default: return Self.json([:], status: 404)
            }
        }
    }

    fileprivate var headers: [String: String] {
        ["Content-Type": "application/json"]
    }

    private func formerToken(_ form: [String: String], _ state: inout State) -> Reply {
        state.tokenRequests.append(form)
        if !state.tokenTrouble.isEmpty { return Self.reply(state.tokenTrouble.removeFirst()) }
        let clientID = form["client_id"] ?? ""
        guard form["resource"] == "https://api.openai.com/v1" else { return Self.json(["error": "invalid_target"], status: 400) }
        var answer: [String: Any] = ["token_type": "Bearer", "expires_in": state.expiresIn, "scope": state.scope]
        if let earliest = state.earliestRefreshAt { answer["earliest_refresh_at"] = earliest }
        switch form["grant_type"] {
        case "refresh_token":
            // Each one is good once.
            guard state.refreshTokens[clientID] == form["refresh_token"] else { return Self.json(["error": ["code": "refresh_token_reused", "message": "used"]], status: 401) }
        default: return Self.json(["error": "unsupported_grant_type"], status: 400)
        }
        let pair = Self.issue(to: clientID, &state)
        answer["access_token"] = pair.access
        answer["refresh_token"] = pair.refresh
        return Self.json(answer, delay: state.tokenDelay)
    }

    private func codexToken(_ form: [String: String], headers: [String: String]) -> Reply {
        state.withLockUnchecked { state in
            state.tokenRequests.append(form)
            state.tokenHeaders.append(headers)
            if !state.tokenTrouble.isEmpty { return Self.reply(state.tokenTrouble.removeFirst()) }
            guard form["client_id"] == ChatGPTOAuthClient.codexClientID else { return Self.json(["error": "invalid_client"], status: 401) }
            switch form["grant_type"] {
            case "authorization_code":
                guard let issued = state.codes.removeValue(forKey: form["code"] ?? ""), issued.redirectURI == form["redirect_uri"],
                      MCPOAuthTestServer.s256(form["code_verifier"] ?? "") == issued.challenge
                else { return Self.json(["error": "invalid_grant"], status: 400) }
            case "refresh_token":
                guard state.refreshTokens[ChatGPTOAuthClient.codexClientID] == form["refresh_token"] else {
                    return Self.json(["error": ["code": "refresh_token_reused", "message": "used"]], status: 401)
                }
            default: return Self.json(["error": "unsupported_grant_type"], status: 400)
            }
            let pair = Self.issueCodex(&state)
            return Self.json(["access_token": pair.access, "refresh_token": pair.refresh, "expires_in": state.expiresIn], delay: state.tokenDelay)
        }
    }

    private static func reply(_ trouble: Trouble) -> Reply {
        switch trouble {
        case let .network(code): .failure(URLError(code))
        case let .refusal(status, code): json(["error": code], status: status)
        case let .nestedRefusal(status, code): json(["error": ["code": code, "message": "no"]], status: status)
        case let .body(status, text): .answer(status: status, body: Data(text.utf8), delay: 0)
        case .hang: .hang
        }
    }

    private static func json(_ object: [String: Any], status: Int = 200, delay: TimeInterval = 0) -> Reply {
        .answer(status: status, body: try! JSONSerialization.data(withJSONObject: object), delay: delay)
    }

    private static func form(_ body: Data) -> [String: String] {
        query(URL(string: "https://form.example.com/?" + String(decoding: body, as: UTF8.self))!)
    }
}

final class ChatGPTStubProtocol: URLProtocol, @unchecked Sendable {
    private static let servers = OSAllocatedUnfairLock(uncheckedState: [String: ChatGPTTestServer]())
    private let isStopped = OSAllocatedUnfairLock(initialState: false)

    static func setServer(_ server: ChatGPTTestServer, host: String) { servers.withLockUnchecked { $0[host] = server } }
    // Every request: one for another host fails instead of leaving this device.
    override class func canInit(with _: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() { isStopped.withLock { $0 = true } }

    override func startLoading() {
        guard let url = request.url, let server = Self.servers.withLockUnchecked({ $0[url.host ?? ""] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        switch server.reply(to: request, body: body()) {
        case .hang: return
        case let .failure(error): client?.urlProtocol(self, didFailWithError: error)
        case let .answer(status, body, delay):
            let answer = { [self] in
                guard !isStopped.withLock({ $0 }) else { return }
                let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: server.headers)!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: body)
                client?.urlProtocolDidFinishLoading(self)
            }
            guard delay > 0, let loop = CFRunLoopGetCurrent() else { return answer() }
            CFRunLoopAddTimer(loop, CFRunLoopTimerCreateWithHandler(nil, CFAbsoluteTimeGetCurrent() + delay, 0, 0, 0) { _ in answer() }, .defaultMode)
        }
    }

    private func body() -> Data {
        guard let stream = request.httpBodyStream else { return request.httpBody ?? Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

/// The browser of the tests: really goes to the address the page sends it to.
final class ChatGPTTestBrowser: SubscriptionSignInPresenting, @unchecked Sendable {
    typealias Person = @Sendable (URL) async throws -> Void

    private struct State {
        var pages: [URL] = []
        var openPages = 0
        var person: Person
    }

    private let state: OSAllocatedUnfairLock<State>

    /// What happens on the page. Returns once the page has gone on to the callback scheme.
    init(_ person: @escaping Person) { state = OSAllocatedUnfairLock(uncheckedState: State(person: person)) }

    var pages: [URL] { state.withLockUnchecked { $0.pages } }
    var openPages: Int { state.withLockUnchecked { $0.openPages } }
    /// The port of the last page's callback address.
    var port: Int { pages.last.flatMap { URL(string: ChatGPTTestServer.query($0)["redirect_uri"] ?? "")?.port } ?? 0 }
    func use(_ person: @escaping Person) { state.withLockUnchecked { $0.person = person } }

    func present(_ page: URL, callbackScheme _: String) async throws {
        let person = state.withLockUnchecked {
            $0.pages.append(page)
            $0.openPages += 1
            return $0.person
        }
        defer { state.withLockUnchecked { $0.openPages -= 1 } }
        try await person(page)
    }

    /// Stays on the page until somebody closes it.
    static func wait() async throws { try await Task.sleep(for: .seconds(60)) }

    @discardableResult
    static func visit(_ url: URL) async throws -> (status: Int, location: String?) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 5
        let session = URLSession(configuration: configuration, delegate: StaysPut(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let response = try await session.data(from: url).1 as? HTTPURLResponse
        return (response?.statusCode ?? 0, response?.value(forHTTPHeaderField: "Location"))
    }

    /// Whether the port is open, also when nothing answers there.
    static func isListening(_ port: Int) async -> Bool {
        do {
            try await visit(URL(string: "http://127.0.0.1:\(port)/")!)
            return true
        } catch { return (error as? URLError)?.code != .cannotConnectToHost }
    }

    private final class StaysPut: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _: URLSession, task _: URLSessionTask, willPerformHTTPRedirection _: HTTPURLResponse, newRequest _: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void,
        ) { completionHandler(nil) }
    }
}
