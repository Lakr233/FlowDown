import Foundation
import KWWKAI

/// kwwk's `HTTPClient` on the 6.0 path: every request on a `URLSession` of its own, as today's client sends every
/// streaming request (`EventSource.DataTask.events()` makes a session per request and invalidates it when the request
/// ends), so a request never goes out on a connection an earlier one left open.
///
/// kwwk's `URLSessionHTTPClient.shared` keeps one session for every request, and its pool reuses a connection left idle:
/// one the server (or something on the way) has closed meanwhile is reset as soon as the request goes out ("The network
/// connection was lost"), and with one attempt per request (`KWWKModelFactory.providerAttempts`) the turn ends with
/// that error. Today's client cannot hit it (review of commit 10, N-1). Nothing is asked again here either.
///
/// The session is configured as today's (`configuration`). The request itself is still kwwk's `URLSessionHTTPClient`
/// (its header and body streams, cancellation, redirects followed as today), one made for each request on the session:
/// dropped once the response arrives, it lets the request run to its end and then invalidates the session
/// (`finishTasksAndInvalidate`, in its `deinit`), so no session outlives its request.
///
/// The body goes out as it is, as today. kwwk would compress one of 4 KB or more with gzip and, on an error a server that
/// cannot read it may give, send the request again; what it learns about a server ends with the client, here with the
/// request, so such a server would be asked twice every time.
struct KWWKPerRequestHTTPClient: HTTPClient {
    let requestTimeout: TimeInterval
    let resourceTimeout: TimeInterval
    /// Tests watch each request's session.
    let opened: (@Sendable (URLSession) -> Void)?

    init(
        requestTimeout: TimeInterval = SubscriptionHTTPDefaults.streamingTimeout,
        resourceTimeout: TimeInterval = SubscriptionHTTPDefaults.streamingTimeout,
        opened: (@Sendable (URLSession) -> Void)? = nil,
    ) {
        self.requestTimeout = requestTimeout
        self.resourceTimeout = resourceTimeout
        self.opened = opened
    }

    /// Today's streaming session (`EventSource.DataTask.events()`): the default configuration (system proxy, cellular
    /// allowed, the shared cookie storage, credential storage and cache, as today), the same three headers (a request's
    /// own header wins over them, as today), and configurable request/resource timeouts (defaulting to
    /// `SubscriptionHTTPDefaults.streamingTimeout`).
    static func configuration(
        requestTimeout: TimeInterval = SubscriptionHTTPDefaults.streamingTimeout,
        resourceTimeout: TimeInterval = SubscriptionHTTPDefaults.streamingTimeout,
    ) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.default
        configuration.httpAdditionalHeaders = ["Accept": "text/event-stream", "Cache-Control": "no-store", "Last-Event-ID": ""]
        configuration.timeoutIntervalForRequest = requestTimeout
        configuration.timeoutIntervalForResource = resourceTimeout
        return configuration
    }

    func stream(
        url: URL, method: String, headers: [String: String], body: Data?, cancellation: CancellationHandle?,
    ) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>) {
        try await client().stream(url: url, method: method, headers: headers, body: body, cancellation: cancellation)
    }

    func stream(
        url: URL, method: String, headers: [String: String], body: Data?, cancellation: CancellationHandle?, timeoutSeconds: TimeInterval,
    ) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>) {
        try await client().stream(url: url, method: method, headers: headers, body: body, cancellation: cancellation, timeoutSeconds: timeoutSeconds)
    }

    /// A client on a new session. `URLSessionHTTPClient` takes only a session's configuration (it makes its own session,
    /// with its delegate): the session handed to it is invalidated at once, unused.
    private func client() -> URLSessionHTTPClient {
        let donor = URLSession(configuration: Self.configuration(requestTimeout: requestTimeout, resourceTimeout: resourceTimeout))
        defer { donor.invalidateAndCancel() }
        let client = URLSessionHTTPClient(session: donor, compressRequestBodies: false)
        opened?(client.session)
        return client
    }
}
