@testable import FlowDown
import Foundation
import os
import Security

/// OpenAI's part of the sign-in, in this process. Hosts are made up, so nothing can reach the real one.
final class ChatGPTTestServer: @unchecked Sendable {
    enum Trouble {
        case network(URLError.Code)
        case refusal(status: Int, code: String)
        /// The code inside an object, as the rest of OpenAI's API has it.
        case nestedRefusal(status: Int, code: String)
        case hang
    }

    struct Issued { var clientID, challenge, redirectURI, nonce: String }

    struct State {
        var authorizeQueries: [[String: String]] = []
        var tokenRequests: [[String: String]] = []
        var revocations: [[String: String]] = []
        var modelTokens: [String] = []
        var keyRequests = 0
        var counter = 0
        var codes: [String: Issued] = [:]
        /// The one refresh token each client can use.
        var refreshTokens: [String: String] = [:]
        var accessTokens: Set<String> = []
        /// What the next requests meet instead of an answer.
        var tokenTrouble: [Trouble] = []
        var revokeTrouble: [Trouble] = []
        var tokenDelay: TimeInterval = 0
        /// How far the server's clock is ahead of this device's, and whether it says what time it is.
        var clockOffset: TimeInterval = 0
        var saysTheTime = true
        var subject = "user-1"
        var email: String? = "a+b@example.com"
        var scope = "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct"
        var expiresIn = 3600
        var earliestRefreshAt: Any?
        var issuedClientID: String? = "oaiapp_1"
        var changeClaims: @Sendable (inout [String: Any]) -> Void = { _ in }
        var changeHeader: @Sendable (inout [String: Any]) -> Void = { _ in }
        var signer = TestSigningKey.first
        var publishedKeys: [[TestSigningKey]] = [[.first]]
        var models: [String: Any] = ["models": [
            ["slug": "gpt-6.2-sol", "display_name": "GPT-6.2 Sol", "visibility": "list"],
            ["slug": "hidden", "display_name": "Hidden", "visibility": "hide"],
        ]]
    }

    let host = "chatgpt-\(UUID().uuidString.prefix(8).lowercased()).example.com"
    let state = OSAllocatedUnfairLock(uncheckedState: State())

    init() { ChatGPTStubProtocol.setServer(self, host: host) }

    func update(_ change: (inout State) -> Void) { state.withLockUnchecked { change(&$0) } }
    func read<T>(_ value: (State) -> T) -> T { state.withLockUnchecked { value($0) } }

    var client: ChatGPTOAuthClient {
        var endpoints = ChatGPTOAuthClient.Endpoints()
        endpoints.authorize = url("authorize")
        endpoints.token = url("token")
        endpoints.revoke = url("revoke")
        endpoints.keys = url("keys")
        endpoints.models = url("models")
        return ChatGPTOAuthClient(endpoints: endpoints) { $0.protocolClasses = [ChatGPTStubProtocol.self] }
    }

    private func url(_ path: String) -> URL { URL(string: "https://\(host)/\(path)")! }

    // MARK: Sign-in page

    /// The person allowed it: where the page sends the browser.
    func allow(_ page: URL, changing change: (inout [String: String?]) -> Void = { _ in }) -> URL {
        let query = note(page)
        let (code, clientID): (String, String?) = state.withLockUnchecked {
            $0.counter += 1
            let code = "code-secret-\($0.counter)"
            let isNew = query["client_id"] == "dynamic_agent_client"
            let clientID = isNew ? $0.issuedClientID : query["client_id"]
            $0.codes[code] = Issued(clientID: clientID ?? "", challenge: query["code_challenge"] ?? "", redirectURI: query["redirect_uri"] ?? "", nonce: query["nonce"] ?? "")
            return (code, isNew ? clientID : nil)
        }
        var answer: [String: String?] = [
            "code": code, "state": query["state"], "client_id": clientID, "iss": "https://auth.openai.com",
            "scope": "chatgpt.tokens.use.direct+email+openid",
        ]
        change(&answer)
        return callback(query, answer)
    }

    func deny(_ page: URL) -> URL {
        let query = note(page)
        return callback(query, ["error": "access_denied", "error_description": "no", "state": query["state"]])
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

    /// A pair this client can renew with, as if somebody had signed in before.
    func issue(to clientID: String) -> (access: String, refresh: String) {
        state.withLockUnchecked { Self.issue(to: clientID, &$0) }
    }

    private static func issue(to clientID: String, _ state: inout State) -> (access: String, refresh: String) {
        state.counter += 1
        let pair = ("access-secret-\(state.counter)", "refresh-secret-\(state.counter)")
        state.accessTokens.insert(pair.0)
        state.refreshTokens[clientID] = pair.1
        return pair
    }

    fileprivate enum Reply {
        case answer(status: Int, body: Data, delay: TimeInterval)
        case failure(URLError)
        case hang
    }

    fileprivate func reply(to request: URLRequest, body: Data) -> Reply {
        state.withLockUnchecked { state in
            switch request.url!.lastPathComponent {
            case "token":
                let form = Self.form(body)
                state.tokenRequests.append(form)
                if !state.tokenTrouble.isEmpty { return Self.reply(state.tokenTrouble.removeFirst()) }
                return token(form, &state)
            case "revoke":
                state.revocations.append(Self.form(body))
                if !state.revokeTrouble.isEmpty { return Self.reply(state.revokeTrouble.removeFirst()) }
                return .answer(status: 200, body: Data(), delay: 0)
            case "keys":
                let keys = state.publishedKeys[min(state.keyRequests, state.publishedKeys.count - 1)]
                state.keyRequests += 1
                return Self.json(["keys": keys.map(\.jwk)])
            case "models":
                let token = (request.value(forHTTPHeaderField: "Authorization") ?? "").replacingOccurrences(of: "Bearer ", with: "")
                state.modelTokens.append(token)
                guard state.accessTokens.contains(token) else { return Self.json(["detail": "no"], status: 401) }
                return Self.json(state.models)
            default: return Self.json([:], status: 404)
            }
        }
    }

    fileprivate var headers: [String: String] {
        var headers = ["Content-Type": "application/json"]
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .gmt
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        let time: Date? = read { $0.saysTheTime ? Date.now.addingTimeInterval($0.clockOffset) : nil }
        headers["Date"] = time.map(formatter.string(from:))
        return headers
    }

    private func token(_ form: [String: String], _ state: inout State) -> Reply {
        let clientID = form["client_id"] ?? ""
        guard form["resource"] == "https://api.openai.com/v1" else { return Self.json(["error": "invalid_target"], status: 400) }
        var answer: [String: Any] = ["token_type": "Bearer", "expires_in": state.expiresIn, "scope": state.scope]
        if let earliest = state.earliestRefreshAt { answer["earliest_refresh_at"] = earliest }
        switch form["grant_type"] {
        case "authorization_code":
            guard let issued = state.codes.removeValue(forKey: form["code"] ?? ""), issued.clientID == clientID, issued.redirectURI == form["redirect_uri"],
                  MCPOAuthTestServer.s256(form["code_verifier"] ?? "") == issued.challenge
            else { return Self.json(["error": "invalid_grant"], status: 400) }
            answer["id_token"] = idToken(clientID: clientID, nonce: issued.nonce, state)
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

    private func idToken(clientID: String, nonce: String, _ state: State) -> String {
        var claims: [String: Any] = [
            "iss": "https://auth.openai.com", "aud": clientID, "sub": state.subject, "nonce": nonce,
            "iat": Int(Date.now.timeIntervalSince1970 + state.clockOffset), "exp": Int(Date.now.timeIntervalSince1970 + state.clockOffset) + 3600,
        ]
        claims["email"] = state.email
        state.changeClaims(&claims)
        var header: [String: Any] = ["alg": "RS256", "kid": state.signer.id, "typ": "JWT"]
        state.changeHeader(&header)
        return state.signer.token(header: header, claims: claims)
    }

    private static func reply(_ trouble: Trouble) -> Reply {
        switch trouble {
        case let .network(code): .failure(URLError(code))
        case let .refusal(status, code): json(["error": code], status: status)
        case let .nestedRefusal(status, code): json(["error": ["code": code, "message": "no"]], status: status)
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

/// An RSA key pair that signs ID tokens.
final class TestSigningKey: @unchecked Sendable {
    static let first = TestSigningKey(id: "key-1")
    static let second = TestSigningKey(id: "key-2")

    let id: String
    let jwk: [String: Any]
    private let privateKey: SecKey

    init(id: String) {
        self.id = id
        privateKey = SecKeyCreateRandomKey([kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048] as CFDictionary, nil)!
        var der = [UInt8](SecKeyCopyExternalRepresentation(SecKeyCopyPublicKey(privateKey)!, nil)! as Data)[...]
        // SEQUENCE { INTEGER n, INTEGER e }
        func content() -> ArraySlice<UInt8> {
            der = der.dropFirst()
            var length = Int(der.removeFirst())
            if length > 0x80 {
                let digits = der.prefix(length - 0x80)
                der = der.dropFirst(length - 0x80)
                length = digits.reduce(0) { $0 << 8 | Int($1) }
            }
            defer { der = der.dropFirst(length) }
            return der.prefix(length)
        }
        der = content()
        let modulus = Data(content().drop { $0 == 0 }), exponent = Data(content())
        jwk = ["kty": "RSA", "use": "sig", "alg": "RS256", "kid": id, "n": Self.base64url(modulus), "e": Self.base64url(exponent)]
    }

    func token(header: [String: Any], claims: [String: Any]) -> String {
        let parts = [header, claims].map { Self.base64url(try! JSONSerialization.data(withJSONObject: $0)) }.joined(separator: ".")
        let signature = SecKeyCreateSignature(privateKey, .rsaSignatureMessagePKCS1v15SHA256, Data(parts.utf8) as CFData, nil)! as Data
        return "\(parts).\(Self.base64url(signature))"
    }

    static func base64url(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    static func decoded(_ text: String) -> Data {
        let base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        return Data(base64Encoded: base64 + String(repeating: "=", count: (4 - base64.count % 4) % 4))!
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
