import Foundation
import KWWKAI
import Logger
import os
import Storage

/// Sends every request of a subscription's models, for both of FlowDown's clients: chats go through kwwk, which takes it as
/// its `HTTPClient`, the rest through ChatClientKit (`SubscriptionEventSourceFactory`). It writes the body as the provider
/// takes it, asks for a token right before the request goes out, and turns what goes wrong into the words of
/// `SubscriptionError`. A request goes out once, and once more only when its token was refused.
struct SubscriptionRequestClient: HTTPClient {
    private static let httpClientStorage = OSAllocatedUnfairLock<any HTTPClient>(initialState: SubscriptionHTTPDefaults.httpClient)

    /// Where the requests go that have no client of their own; tests replace it.
    static var httpClient: any HTTPClient {
        get { httpClientStorage.withLock { $0 } }
        set { httpClientStorage.withLock { $0 = newValue } }
    }

    let accountID: String
    let provider: SubscriptionProvider
    let responseFormat: CloudModel.ResponseFormat
    /// Conversation ID for main chat or fresh UUID for auxiliary inference (used for `x-opencode-session`).
    let sessionID: String?
    /// Nil sends nothing: there is nobody to sign in with.
    let tokens: (any SubscriptionTokenProviding)?
    let inner: any HTTPClient

    init(
        accountID: String,
        provider: SubscriptionProvider,
        responseFormat: CloudModel.ResponseFormat? = nil,
        sessionID: String? = nil,
        tokens: (any SubscriptionTokenProviding)?,
        inner: any HTTPClient,
    ) {
        self.accountID = accountID
        self.provider = provider
        self.responseFormat = responseFormat ?? provider.defaultResponseFormat
        self.sessionID = sessionID
        self.tokens = tokens
        self.inner = inner
    }

    func stream(
        url: URL, method: String, headers: [String: String], body: Data?, cancellation: CancellationHandle?,
    ) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>) {
        try await open(url: url, method: method, headers: headers, body: body, cancellation: cancellation, element: Self.bytes)
    }

    func stream(
        url: URL, method: String, headers: [String: String], body: Data?, cancellation: CancellationHandle?, timeoutSeconds: TimeInterval,
    ) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>) {
        try await open(url: url, method: method, headers: headers, body: body, cancellation: cancellation, timeout: timeoutSeconds, element: Self.bytes)
    }

    /// The events of the reply, `element` of each. Throws, here or in the stream, what the person should read.
    func open<Element>(
        url: URL, method: String, headers: [String: String], body: Data?, cancellation: CancellationHandle? = nil,
        timeout: TimeInterval? = nil, element: @escaping @Sendable (SSEMessage) -> Element,
    ) async throws -> (HTTPURLResponse, AsyncThrowingStream<Element, Error>) {
        let outgoingBody: Data?
        if provider == .chatGPT {
            guard let rewritten = body.flatMap(SubscriptionRequestRewrite.body(from:)) else { throw CocoaError(.coderInvalidValue) }
            outgoingBody = rewritten
        } else if provider == .kimiCode {
            do {
                outgoingBody = try KimiCodePayloadGuard.prepare(body)
            } catch let error as SubscriptionError {
                let failure = SubscriptionRequestFailure.failure(error)
                log(failure)
                throw failure
            }
        } else {
            outgoingBody = body
        }

        func send(_ token: String) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>) {
            let outgoingHeaders = requestHeaders(from: headers, token: token)
            if let timeout {
                return try await inner.stream(url: url, method: method, headers: outgoingHeaders, body: outgoingBody, cancellation: cancellation, timeoutSeconds: timeout)
            }
            return try await inner.stream(url: url, method: method, headers: outgoingHeaders, body: outgoingBody, cancellation: cancellation)
        }

        let token = try await accessToken(cancellation) { try await $0.accessToken(for: accountID, provider: provider) }
        var (response, bytes) = try await send(token)
        if response.statusCode == 401 {
            let requestID = response.value(forHTTPHeaderField: "x-request-id")
            if provider.isRefreshingOAuth {
                Logger.network.infoFile("[Subscription] the token was refused, asking for another one")
                let other = try await accessToken(cancellation) { try await $0.accessToken(for: accountID, replacing: token, provider: provider) }
                (response, bytes) = try await send(other)
            } else {
                Logger.network.infoFile("[Subscription] the permanent token was refused, ending the sign-in")
                _ = try await accessToken(cancellation, status: 401, requestID: requestID) { try await $0.accessToken(for: accountID, replacing: token, provider: provider) }
                let failure = SubscriptionRequestFailure.failure(.signInExpired(provider), status: 401, requestID: requestID)
                log(failure)
                throw failure
            }
        }
        guard response.statusCode < 400 else {
            let failure = SubscriptionRequestFailure.failure(
                status: response.statusCode, body: await Self.errorBody(bytes), requestID: response.value(forHTTPHeaderField: "x-request-id"), provider: provider,
            )
            log(failure)
            throw failure
        }
        return (response, watched(bytes, element: element))
    }

    // MARK: Headers

    private func requestHeaders(from incoming: [String: String], token: String) -> [String: String] {
        var headers = incoming
        Self.setHeader("Authorization", value: "Bearer \(token)", in: &headers)
        for (name, value) in provider.defaultRequestHeaders {
            Self.setHeader(name, value: value, in: &headers)
        }
        if provider == .kimiCode {
            Self.removeHeader("X-Msh-Platform", in: &headers)
        }
        if provider == .openCodeGo {
            let resolvedSession = sessionID?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                ?? UUID().uuidString.lowercased()
            Self.setHeader(SubscriptionIdentity.openCodeSessionHeader, value: resolvedSession, in: &headers)
        }
        return headers
    }

    private static func setHeader(_ name: String, value: String, in headers: inout [String: String]) {
        removeHeader(name, in: &headers)
        headers[name] = value
    }

    private static func removeHeader(_ name: String, in headers: inout [String: String]) {
        for key in Array(headers.keys) where key.caseInsensitiveCompare(name) == .orderedSame {
            headers.removeValue(forKey: key)
        }
    }

    // MARK: Token

    /// Stopping the reply ends the wait at once. The token itself is still fetched: other requests may wait for the same one,
    /// and a renewal that breaks off halfway could cost the sign-in.
    private func accessToken(
        _ cancellation: CancellationHandle?,
        status: Int? = nil,
        requestID: String? = nil,
        _ get: @escaping @Sendable (any SubscriptionTokenProviding) async throws -> String,
    ) async throws -> String {
        try cancellation?.throwIfCancelled()
        guard let tokens else { throw SubscriptionRequestFailure.failure(.signInRequired(provider), status: status, requestID: requestID) }
        let (stream, continuation) = AsyncThrowingStream<String, Error>.makeStream()
        let registration = cancellation?.onCancel { _ in continuation.finish(throwing: CancellationError()) }
        defer { registration?.cancel() }
        Task {
            do {
                continuation.yield(try await get(tokens))
                continuation.finish()
            } catch { continuation.finish(throwing: error) }
        }
        do {
            for try await token in stream { return token }
            throw CancellationError()
        } catch let error as SubscriptionError {
            let attributed: SubscriptionError = if case .signInRequired = error { .signInRequired(provider) } else { error }
            Logger.network.errorFile("[Subscription] no token for the request: \(attributed.logCode)")
            throw SubscriptionRequestFailure.failure(attributed, status: status, requestID: requestID)
        }
    }

    // MARK: Reply

    /// The events until the one that ends the reply. An error among them, and a reply that breaks off before its end, fail
    /// the stream: both clients would otherwise take what arrived for the whole answer or show the provider's raw words.
    private func watched<Element>(
        _ bytes: AsyncThrowingStream<Data, Error>, element: @escaping @Sendable (SSEMessage) -> Element,
    ) -> AsyncThrowingStream<Element, Error> {
        let provider = provider
        let responseFormat = responseFormat
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var sawFinishReason = false
                    for try await message in parseSSE(bytes: bytes) {
                        switch SubscriptionRequestFailure.outcome(of: message, provider: provider, responseFormat: responseFormat) {
                        case .goesOn:
                            continuation.yield(element(message))
                        case .finishedChunk:
                            sawFinishReason = true
                            continuation.yield(element(message))
                        case .finished:
                            continuation.yield(element(message))
                            continuation.finish()
                            return
                        case let .failed(failure):
                            throw failure
                        }
                    }
                    if responseFormat == .chatCompletions, sawFinishReason {
                        continuation.finish()
                        return
                    }
                    throw SubscriptionRequestFailure.failure(.temporarilyUnavailable(provider))
                } catch {
                    if !Task.isCancelled { log(error) }
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    @Sendable private static func bytes(_ message: SSEMessage) -> Data {
        let data = message.data.split(separator: "\n", omittingEmptySubsequences: false).map { "data: \($0)\n" }.joined()
        return Data("event: \(message.event)\n\(data)\n".utf8)
    }

    private static func errorBody(_ bytes: AsyncThrowingStream<Data, Error>) async -> Data {
        var body = Data()
        // What arrived before the connection broke may still say what is wrong.
        do {
            for try await chunk in bytes {
                body.append(chunk)
                if body.count >= 64 * 1024 { break }
            }
        } catch { Logger.network.errorFile("[Subscription] the error could not be read to its end: \(error.logCode)") }
        return body
    }

    /// Codes only: the provider's words may quote the request.
    private func log(_ error: any Error) {
        guard let failure = error as? ProviderFailure else {
            return Logger.network.errorFile("[Subscription] request failed: \(error.logCode)")
        }
        Logger.network.errorFile(
            "[Subscription] request failed: status \(failure.httpStatus.map(String.init) ?? "-"), code \(failure.providerCode ?? "-"), request \(failure.requestId ?? "-")",
        )
    }
}
