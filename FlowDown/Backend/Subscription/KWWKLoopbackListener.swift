import CryptoKit
import Foundation
import KWWKAI
import Network
import os
import UIKit

/// Network.framework-backed `OAuthLoopbackListener` for `kwwk` browser OAuth flows on iOS and Mac Catalyst.
///
/// Mirrors `LoopbackCallbackListener` so FlowDown never starts swift-nio's `ServerBootstrap` (which aborts before iOS 18),
/// while supporting fixed or ephemeral ports, `OPTIONS` CORS preflight requests (used by Trae's sign-in callback page),
/// and redirecting browser navigations to `flowdown-sign-in://done` so `ASWebAuthenticationSession` closes cleanly.
final class KWWKLoopbackListener: OAuthLoopbackListener, @unchecked Sendable {
    private struct State {
        var listener: NWListener?
        var boundPort: UInt16?
        var connections: [ObjectIdentifier: NWConnection] = [:]
        var hasCallback = false
        var isMissingCodexEntitlement = false
        var isStopped = false
    }

    private static let largestRequest = 64 * 1024
    private static let redirectParameters: Set<String> = ["code", "authCodeInfo"]

    let host: String
    let requestedPort: UInt16
    let path: String
    let nextPage: URL

    private let queue = DispatchQueue(label: "wiki.qaq.flow.kwwk-loopback-callback")
    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    private let result = OneShotResult<[String: String]>()

    init(
        host: String,
        port: UInt16,
        path: String,
        nextPage: URL = URL(string: "\(SubscriptionSignIn.callbackScheme)://done")!,
    ) {
        self.host = host
        requestedPort = port
        self.path = path
        self.nextPage = nextPage
    }

    deinit { stop() }

    /// As the Codex command line tells it. `kwwk` takes every `access_denied` for a person who went back.
    var isMissingCodexEntitlement: Bool { state.withLockUnchecked { $0.isMissingCodexEntitlement } }

    var redirectURI: String {
        let port = state.withLockUnchecked { $0.boundPort } ?? requestedPort
        return "http://\(host):\(port)\(path)"
    }

    func listen() async throws {
        let (wantedPort, previous) = try state.withLockUnchecked { state -> (UInt16, NWListener?) in
            if state.isStopped || state.hasCallback { throw LoopbackCallbackListener.Failure.stopped }
            defer { state.listener = nil }
            return (state.boundPort ?? requestedPort, state.listener)
        }
        if let previous { await Self.close(previous, on: queue) }
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        let endpointPort: NWEndpoint.Port = wantedPort == 0 ? .any : (NWEndpoint.Port(rawValue: wantedPort) ?? .any)
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: endpointPort)
        let listener: NWListener
        do {
            listener = try NWListener(using: parameters)
        } catch {
            throw LoopbackCallbackListener.Failure.cannotListen("\(error)")
        }
        let started = OneShotResult<UInt16>()
        listener.newConnectionHandler = { [weak self] in self?.accept($0) }
        listener.stateUpdateHandler = { [weak listener] newState in
            switch newState {
            case .ready:
                let port = listener?.port?.rawValue ?? 0
                started.finish(port == 0 ? .failure(LoopbackCallbackListener.Failure.cannotListen("no port")) : .success(port))
            case let .waiting(error), let .failed(error):
                started.finish(.failure(LoopbackCallbackListener.Failure.cannotListen("\(error)")))
                listener?.cancel()
            case .cancelled:
                started.finish(.failure(LoopbackCallbackListener.Failure.stopped))
            default:
                break
            }
        }
        try state.withLockUnchecked {
            if $0.isStopped { throw LoopbackCallbackListener.Failure.stopped }
            $0.listener = listener
            listener.start(queue: queue)
        }
        let port = try await started.value()
        state.withLockUnchecked { $0.boundPort = port }
    }

    func waitForCallback() async throws -> [String: String] {
        try await withTaskCancellationHandler {
            try await result.value()
        } onCancel: { [weak self] in
            self?.stop()
        }
    }

    func stop() {
        let (listener, connections) = state.withLockUnchecked { state in
            defer {
                state.listener = nil
                state.connections = [:]
                state.isStopped = true
            }
            return (state.listener, Array(state.connections.values))
        }
        listener?.cancel()
        connections.forEach { $0.cancel() }
        result.finish(.failure(CancellationError()))
    }

    /// Re-binds the same port after iOS reclaims backgrounded sockets while the browser sheet is open.
    func rebindAfterForeground() async {
        for pause in [Duration.milliseconds(300), .seconds(1), .seconds(3)] {
            do {
                try await listen()
                return
            } catch LoopbackCallbackListener.Failure.cannotListen {
                guard (try? await Task.sleep(for: pause)) != nil else { return }
            } catch {
                return
            }
        }
    }

    private static func close(_ listener: NWListener, on queue: DispatchQueue) async {
        await withCheckedContinuation { continuation in
            queue.async {
                if case .cancelled = listener.state { return continuation.resume() }
                listener.stateUpdateHandler = { if case .cancelled = $0 { continuation.resume() } }
                listener.cancel()
            }
        }
    }

    private func accept(_ connection: NWConnection) {
        let isStopped = state.withLockUnchecked { state in
            if !state.isStopped { state.connections[ObjectIdentifier(connection)] = connection }
            return state.isStopped
        }
        guard !isStopped else { return connection.cancel() }
        connection.stateUpdateHandler = { [weak self, weak connection] newState in
            guard let connection else { return }
            switch newState {
            case .failed, .cancelled:
                self?.state.withLockUnchecked { _ = $0.connections.removeValue(forKey: ObjectIdentifier(connection)) }
            default:
                break
            }
        }
        connection.start(queue: queue)
        read(from: connection, buffer: Data())
    }

    private func read(from connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return connection.cancel() }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                answer(connection, head: String(decoding: buffer[..<end.lowerBound], as: UTF8.self))
            } else if isComplete || error != nil || buffer.count > Self.largestRequest {
                connection.cancel()
            } else {
                read(from: connection, buffer: buffer)
            }
        }
    }

    private func answer(_ connection: NWConnection, head: String) {
        let lines = head.components(separatedBy: "\r\n")
        let parts = (lines.first ?? "").split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count >= 2 else { return send(status: "400 Bad Request", to: connection) }
        let method = String(parts[0]).uppercased()
        if method == "OPTIONS" {
            return send(status: "204 No Content", to: connection)
        }
        let port = state.withLockUnchecked { $0.boundPort } ?? requestedPort
        guard method == "GET" || method == "POST",
              let url = URL(string: "http://127.0.0.1:\(port)\(parts[1])"),
              url.path == path
        else {
            return send(status: "404 Not Found", to: connection)
        }
        let params = Self.query(of: url)
        let hasValidSignal = params["error"] != nil || Self.redirectParameters.contains(where: { params[$0] != nil })
        guard hasValidSignal else {
            return send(status: "404 Not Found", to: connection)
        }
        let taken = state.withLockUnchecked { state -> Bool in
            if state.hasCallback || state.isStopped { return false }
            state.hasCallback = true
            state.isMissingCodexEntitlement = params["error"] == "access_denied"
                && params["error_description"]?.lowercased().contains("missing_codex_entitlement") == true
            return true
        }
        guard taken else {
            return send(status: "400 Bad Request", to: connection)
        }

        let isCORSFetch = lines.dropFirst().contains { line in
            let lowered = line.lowercased()
            return lowered.hasPrefix("sec-fetch-mode: cors") || lowered.hasPrefix("origin:")
        }
        if isCORSFetch {
            let body = Data("<!doctype html><html><body><p>Sign-in complete.</p></body></html>".utf8)
            send(status: "200 OK", headers: ["Content-Type: text/html; charset=utf-8"], body: body, to: connection) { [result] in
                result.finish(.success(params))
            }
        } else {
            send(status: "302 Found", headers: ["Location: \(nextPage.absoluteString)"], to: connection) { [result] in
                result.finish(.success(params))
            }
        }
    }

    private func send(
        status: String,
        headers: [String] = [],
        body: Data = Data(),
        to connection: NWConnection,
        then: @escaping @Sendable () -> Void = {},
    ) {
        let baseHeaders = [
            "Cache-Control: no-store",
            "Referrer-Policy: no-referrer",
            "Access-Control-Allow-Origin: *",
            "Access-Control-Allow-Methods: GET,POST,OPTIONS",
            "Access-Control-Allow-Headers: content-type",
            "Content-Length: \(body.count)",
            "Connection: close",
        ]
        let head = Data((["HTTP/1.1 \(status)"] + headers + baseHeaders).joined(separator: "\r\n").appending("\r\n\r\n").utf8)
        var payload = head
        payload.append(body)
        connection.send(content: payload, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
            then()
            connection.cancel()
        })
    }

    static func query(of url: URL) -> [String: String] {
        var components = URLComponents()
        components.percentEncodedQuery = url.query(percentEncoded: true)?.replacingOccurrences(of: "+", with: "%20")
        return Dictionary(
            (components.queryItems ?? []).compactMap { item in item.value.map { (item.name, $0) } },
            uniquingKeysWith: { first, _ in first },
        )
    }
}

/// Network.framework-backed `KiroLoopbackListener` for `OAuthLogin.loginKiro`.
/// Keeps listening across multiple callbacks (Kiro portal redirect → AWS callback) without using swift-nio.
final class KWWKKiroLoopbackListener: KiroLoopbackListener, @unchecked Sendable {
    private struct State {
        var listener: NWListener?
        var port: UInt16?
        var connections: [ObjectIdentifier: NWConnection] = [:]
        var pending: [KiroCallback] = []
        var waiter: CheckedContinuation<KiroCallback, Error>?
        var isStopped = false
    }

    private static let largestRequest = 64 * 1024
    private let nextPage: URL
    private let queue = DispatchQueue(label: "wiki.qaq.flow.kwwk-kiro-callback")
    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    init(nextPage: URL = URL(string: "\(SubscriptionSignIn.callbackScheme)://done")!) {
        self.nextPage = nextPage
    }

    deinit { stop() }

    func listen(ports: [UInt16]) async throws -> UInt16 {
        for candidate in ports {
            do {
                return try await bind(port: candidate)
            } catch {
                continue
            }
        }
        throw OAuthError.transport("All Kiro sign-in callback ports are busy. Try again.")
    }

    func nextCallback() async throws -> KiroCallback {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let immediate: Result<KiroCallback, Error>? = state.withLockUnchecked { state in
                    if !state.pending.isEmpty {
                        return .success(state.pending.removeFirst())
                    }
                    if state.isStopped || Task.isCancelled {
                        return .failure(CancellationError())
                    }
                    state.waiter = continuation
                    return nil
                }
                if let immediate {
                    continuation.resume(with: immediate)
                }
            }
        } onCancel: { [weak self] in
            self?.cancelWaiter()
        }
    }

    func stop() {
        let (listener, connections, waiter) = state.withLockUnchecked { state in
            defer {
                state.listener = nil
                state.connections = [:]
                state.waiter = nil
                state.isStopped = true
            }
            return (state.listener, Array(state.connections.values), state.waiter)
        }
        listener?.cancel()
        connections.forEach { $0.cancel() }
        waiter?.resume(throwing: CancellationError())
    }

    func rebindAfterForeground() async {
        let boundPort = state.withLockUnchecked { $0.port }
        guard let boundPort else { return }
        for pause in [Duration.milliseconds(300), .seconds(1), .seconds(3)] {
            do {
                _ = try await bind(port: boundPort)
                return
            } catch {
                guard (try? await Task.sleep(for: pause)) != nil else { return }
            }
        }
    }

    private func cancelWaiter() {
        let waiter = state.withLockUnchecked { state -> CheckedContinuation<KiroCallback, Error>? in
            defer { state.waiter = nil }
            return state.waiter
        }
        waiter?.resume(throwing: CancellationError())
    }

    private func bind(port: UInt16) async throws -> UInt16 {
        let previous = try state.withLockUnchecked { state -> NWListener? in
            if state.isStopped { throw CancellationError() }
            defer { state.listener = nil }
            return state.listener
        }
        if let previous {
            await withCheckedContinuation { continuation in
                queue.async {
                    if case .cancelled = previous.state { return continuation.resume() }
                    previous.stateUpdateHandler = { if case .cancelled = $0 { continuation.resume() } }
                    previous.cancel()
                }
            }
        }
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        guard let endpointPort = NWEndpoint.Port(rawValue: port) else {
            throw LoopbackCallbackListener.Failure.cannotListen("invalid port")
        }
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: endpointPort)
        let listener = try NWListener(using: parameters)
        let started = OneShotResult<UInt16>()
        listener.newConnectionHandler = { [weak self] in self?.accept($0) }
        listener.stateUpdateHandler = { [weak listener] newState in
            switch newState {
            case .ready:
                let bound = listener?.port?.rawValue ?? 0
                started.finish(bound == 0 ? .failure(LoopbackCallbackListener.Failure.cannotListen("no port")) : .success(bound))
            case let .waiting(error), let .failed(error):
                started.finish(.failure(LoopbackCallbackListener.Failure.cannotListen("\(error)")))
                listener?.cancel()
            case .cancelled:
                started.finish(.failure(LoopbackCallbackListener.Failure.stopped))
            default:
                break
            }
        }
        try state.withLockUnchecked {
            if $0.isStopped { throw CancellationError() }
            $0.listener = listener
            listener.start(queue: queue)
        }
        let bound = try await started.value()
        state.withLockUnchecked { $0.port = bound }
        return bound
    }

    private func accept(_ connection: NWConnection) {
        let isStopped = state.withLockUnchecked { state in
            if !state.isStopped { state.connections[ObjectIdentifier(connection)] = connection }
            return state.isStopped
        }
        guard !isStopped else { return connection.cancel() }
        connection.stateUpdateHandler = { [weak self, weak connection] newState in
            guard let connection else { return }
            switch newState {
            case .failed, .cancelled:
                self?.state.withLockUnchecked { _ = $0.connections.removeValue(forKey: ObjectIdentifier(connection)) }
            default:
                break
            }
        }
        connection.start(queue: queue)
        read(from: connection, buffer: Data())
    }

    private func read(from connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return connection.cancel() }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                handle(connection, head: String(decoding: buffer[..<end.lowerBound], as: UTF8.self))
            } else if isComplete || error != nil || buffer.count > Self.largestRequest {
                connection.cancel()
            } else {
                read(from: connection, buffer: buffer)
            }
        }
    }

    private func handle(_ connection: NWConnection, head: String) {
        let parts = (head.components(separatedBy: "\r\n").first ?? "").split(separator: " ", omittingEmptySubsequences: false)
        let port = state.withLockUnchecked { $0.port } ?? 0
        guard parts.count >= 2,
              String(parts[0]).uppercased() == "GET",
              let url = URL(string: "http://127.0.0.1:\(port)\(parts[1])"),
              KiroOAuth.callbackPaths.contains(url.path)
        else {
            return send(status: "404 Not Found", to: connection)
        }
        let params = KWWKLoopbackListener.query(of: url)
        let nextPage = nextPage
        let callback = KiroCallback(path: url.path, params: params) { [weak self] reply in
            guard let self else { return connection.cancel() }
            switch reply {
            case let .redirect(target):
                send(status: "302 Found", headers: ["Location: \(target.absoluteString)"], to: connection)
            case let .page(succeeded, title, message):
                if succeeded {
                    send(status: "302 Found", headers: ["Location: \(nextPage.absoluteString)"], to: connection)
                } else {
                    let html = "<!doctype html><html><body><h1>\(title)</h1><p>\(message)</p></body></html>"
                    send(status: "400 Bad Request", headers: ["Content-Type: text/html; charset=utf-8"], body: Data(html.utf8), to: connection)
                }
            }
        }
        deliver(callback)
    }

    private func deliver(_ callback: KiroCallback) {
        let waiter = state.withLockUnchecked { state -> CheckedContinuation<KiroCallback, Error>? in
            if let waiter = state.waiter {
                state.waiter = nil
                return waiter
            }
            state.pending.append(callback)
            return nil
        }
        waiter?.resume(returning: callback)
    }

    private func send(status: String, headers: [String] = [], body: Data = Data(), to connection: NWConnection) {
        let baseHeaders = [
            "Cache-Control: no-store",
            "Referrer-Policy: no-referrer",
            "Content-Length: \(body.count)",
            "Connection: close",
        ]
        var payload = Data((["HTTP/1.1 \(status)"] + headers + baseHeaders).joined(separator: "\r\n").appending("\r\n\r\n").utf8)
        payload.append(body)
        connection.send(content: payload, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}

/// Bridges FlowDown's `SubscriptionSignInPresenting` (`ASWebAuthenticationSession`) to `kwwk`'s `OAuthBrowserPresenter`.
///
/// Races the sign-in `work` against user sheet dismissal:
/// - If the user cancels or closes the sheet before `work` finishes, `work` is cancelled and `OAuthLoginError.cancelled` is thrown.
/// - If the sheet closes cleanly via `flowdown-sign-in://done`, `work` continues until it returns the received callback/credentials.
/// - Once `work` finishes (for polling or device-code flows), the sheet is cancelled so it dismisses automatically.
final class KWWKBrowserPresenter: OAuthBrowserPresenter, @unchecked Sendable {
    private let presenter: any SubscriptionSignInPresenting
    private let callbackScheme: String
    private let notifications: NotificationCenter
    private let onForeground: @Sendable () async -> Void

    init(
        presenter: any SubscriptionSignInPresenting,
        callbackScheme: String = SubscriptionSignIn.callbackScheme,
        notifications: NotificationCenter = .default,
        onForeground: @escaping @Sendable () async -> Void = {},
    ) {
        self.presenter = presenter
        self.callbackScheme = callbackScheme
        self.notifications = notifications
        self.onForeground = onForeground
    }

    func run<Outcome: Sendable>(
        _ url: URL,
        while work: @escaping @Sendable () async throws -> Outcome,
    ) async throws -> Outcome {
        let (returns, returned) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let observer = notifications.addObserver(forName: UIScene.willEnterForegroundNotification, object: nil, queue: nil) { _ in
            returned.yield()
        }
        let foregroundTask = Task { [onForeground] in
            for await _ in returns {
                await onForeground()
            }
        }
        let workTask = Task { try await work() }
        let sheetTask = Task { [presenter, callbackScheme] in
            try await presenter.present(ChatGPTHTTPClient.address(for: url), callbackScheme: callbackScheme)
        }
        let watcher = Task {
            switch await sheetTask.result {
            case .success:
                // Clean redirect to `callbackScheme://done`: wait for `workTask` to return the parsed callback.
                break
            case let .failure(error):
                // User cancelled or sheet failed before `workTask` completed.
                workTask.cancel()
                throw error
            }
        }
        defer {
            notifications.removeObserver(observer)
            returned.finish()
            foregroundTask.cancel()
            sheetTask.cancel()
            watcher.cancel()
        }

        do {
            let outcome = try await withTaskCancellationHandler {
                try await workTask.value
            } onCancel: {
                workTask.cancel()
                sheetTask.cancel()
            }
            // Give the sheet a moment to dismiss via its redirect, otherwise close it directly.
            let closing = Task {
                try await Task.sleep(for: .milliseconds(400))
                sheetTask.cancel()
            }
            _ = try? await sheetTask.value
            closing.cancel()
            return outcome
        } catch {
            sheetTask.cancel()
            if case let .failure(sheetError) = await sheetTask.result {
                if case SubscriptionError.cancelled = sheetError {
                    throw OAuthLoginError.cancelled
                }
                if error is CancellationError {
                    throw sheetError
                }
            }
            if error is CancellationError {
                throw OAuthLoginError.cancelled
            }
            throw error
        }
    }
}
