import Foundation
import KWWKAI
import Storage

/// Sends every request of a subscription's models, for both of FlowDown's clients: chats go through kwwk, which takes it as
/// its `HTTPClient`, the rest through ChatClientKit (`SubscriptionEventSourceFactory`). It writes the body as the provider
/// takes it, asks for a token right before the request goes out, and turns what goes wrong into the words of
/// `SubscriptionError`. A request goes out once, and once more only when its token was refused.
struct SubscriptionRequestClient: HTTPClient {
    /// Where the requests go that have no client of their own; tests replace it.
    static var httpClient: any HTTPClient = KWWKModelFactory.httpClient

    let accountID: String
    let provider: SubscriptionProvider
    /// Nil sends nothing: there is nobody to sign in with.
    let tokens: (any SubscriptionTokenProviding)?
    let inner: any HTTPClient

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
        guard let body = body.flatMap(SubscriptionRequestRewrite.body(from:)) else { throw CocoaError(.coderInvalidValue) }
        func send(_ token: String) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>) {
            var headers = headers.filter { $0.key.caseInsensitiveCompare("Authorization") != .orderedSame }
            headers["Authorization"] = "Bearer \(token)"
            if let timeout {
                return try await inner.stream(url: url, method: method, headers: headers, body: body, cancellation: cancellation, timeoutSeconds: timeout)
            }
            return try await inner.stream(url: url, method: method, headers: headers, body: body, cancellation: cancellation)
        }

        let token = try await accessToken(cancellation) { try await $0.accessToken(for: accountID) }
        var (response, bytes) = try await send(token)
        if response.statusCode == 401 {
            Logger.network.infoFile("[Subscription] the token was refused, asking for another one")
            let other = try await accessToken(cancellation) { try await $0.accessToken(for: accountID, replacing: token) }
            (response, bytes) = try await send(other)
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

    // MARK: Token

    /// Stopping the reply ends the wait at once. The token itself is still fetched: other requests may wait for the same one,
    /// and a renewal that breaks off halfway could cost the sign-in.
    private func accessToken(
        _ cancellation: CancellationHandle?, _ get: @escaping @Sendable (any SubscriptionTokenProviding) async throws -> String,
    ) async throws -> String {
        try cancellation?.throwIfCancelled()
        guard let tokens else { throw SubscriptionRequestFailure.failure(.signInRequired(provider)) }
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
            Logger.network.errorFile("[Subscription] no token for the request: \(error.logCode)")
            throw SubscriptionRequestFailure.failure(error)
        }
    }

    // MARK: Reply

    /// The events until the one that ends the reply. An error among them, and a reply that breaks off before its end, fail
    /// the stream: both clients would otherwise take what arrived for the whole answer or show the provider's raw words.
    private func watched<Element>(
        _ bytes: AsyncThrowingStream<Data, Error>, element: @escaping @Sendable (SSEMessage) -> Element,
    ) -> AsyncThrowingStream<Element, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await message in parseSSE(bytes: bytes) {
                        switch SubscriptionRequestFailure.outcome(of: message, provider: provider) {
                        case .goesOn:
                            continuation.yield(element(message))
                        case .finished:
                            continuation.yield(element(message))
                            continuation.finish()
                            return
                        case let .failed(failure):
                            throw failure
                        }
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
