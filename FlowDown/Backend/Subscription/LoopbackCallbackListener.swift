import Foundation
import Network
import os

/// Waits for the one browser redirect to `http://127.0.0.1:<port><path>` that ends a sign-in.
///
/// It listens on the loopback address only and takes the first request for its path that `accepts` agrees to. Anybody on
/// this device can send a request here, so one that does not fit is refused and changes nothing. Written on
/// Network.framework: the HTTP server of swift-nio 2.104 aborts before iOS 18.
final class LoopbackCallbackListener: @unchecked Sendable {
    enum Failure: Error, Equatable { case cannotListen(String), stopped }

    private struct State {
        var listener: NWListener?
        var port: UInt16?
        var connections: [ObjectIdentifier: NWConnection] = [:]
        var hasCallback = false
        var isStopped = false
    }

    private static let largestRequest = 32 * 1024
    private let path: String
    private let nextPage: URL
    private let accepts: @Sendable (URL) -> Bool
    private let queue = DispatchQueue(label: "wiki.qaq.flow.loopback-callback")
    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    private let result = OneShotResult<URL>()

    /// The browser goes on to `nextPage` once the callback is in. It learns nothing of the callback.
    init(path: String, nextPage: URL, accepts: @escaping @Sendable (URL) -> Bool) {
        self.path = path
        self.nextPage = nextPage
        self.accepts = accepts
    }

    deinit { stop() }

    /// The first call picks a free port. Later calls listen on that port again, for when iOS took the socket away in the
    /// background: the address is already with the browser.
    @discardableResult
    func listen() async throws -> UInt16 {
        let (wanted, previous) = try state.withLockUnchecked { state in
            if state.isStopped || state.hasCallback { throw Failure.stopped }
            defer { state.listener = nil }
            return (state.port, state.listener)
        }
        if let previous { await Self.close(previous, on: queue) }
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: wanted.flatMap(NWEndpoint.Port.init(rawValue:)) ?? .any)
        let listener: NWListener
        do { listener = try NWListener(using: parameters) } catch { throw Failure.cannotListen("\(error)") }
        let started = OneShotResult<UInt16>()
        listener.newConnectionHandler = { [weak self] in self?.accept($0) }
        listener.stateUpdateHandler = { [weak listener] state in
            switch state {
            case .ready:
                let port = listener?.port?.rawValue ?? 0
                started.finish(port == 0 ? .failure(Failure.cannotListen("no port")) : .success(port))
            case let .waiting(error), let .failed(error):
                started.finish(.failure(Failure.cannotListen("\(error)")))
                listener?.cancel()
            case .cancelled: started.finish(.failure(Failure.stopped))
            default: break
            }
        }
        // Started under the lock: `stop` never cancels one that has not started, which would never say that it ended.
        try state.withLockUnchecked {
            if $0.isStopped { throw Failure.stopped }
            $0.listener = listener
            listener.start(queue: queue)
        }
        let port = try await started.value()
        state.withLockUnchecked { $0.port = port }
        return port
    }

    /// The accepted request's address, or what `abandon` said.
    func callback() async throws -> URL { try await result.value() }

    /// No callback is coming. Changes nothing when it is already here.
    func abandon(_ error: any Error) {
        if state.withLockUnchecked({ $0.hasCallback }) { return }
        result.finish(.failure(error))
    }

    /// For tests: takes the socket away, as iOS does in the background.
    func loseSocket() async {
        if let listener = state.withLockUnchecked({ $0.listener }) { await Self.close(listener, on: queue) }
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
        result.finish(.failure(Failure.stopped))
    }

    /// The port is free only once the old socket is gone. States arrive on `queue`, so nothing changes in between.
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
        connection.stateUpdateHandler = { [weak self, weak connection] in
            guard let connection else { return }
            switch $0 {
            case .failed, .cancelled: self?.state.withLockUnchecked { _ = $0.connections.removeValue(forKey: ObjectIdentifier(connection)) }
            default: break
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
        let parts = (head.components(separatedBy: "\r\n").first ?? "").split(separator: " ", omittingEmptySubsequences: false)
        let port = state.withLockUnchecked { $0.port } ?? 0
        guard parts.count == 3, parts[0] == "GET", let url = URL(string: "http://127.0.0.1:\(port)\(parts[1])"), url.path == path else {
            return send(status: "404 Not Found", to: connection)
        }
        let isTaken = accepts(url) && state.withLockUnchecked {
            if $0.hasCallback || $0.isStopped { return false }
            $0.hasCallback = true
            return true
        }
        guard isTaken else { return send(status: "400 Bad Request", to: connection) }
        // The answer goes out before anybody hears of the callback: they may stop this listener at once.
        send(status: "302 Found", headers: ["Location: \(nextPage.absoluteString)"], to: connection) { [result] in result.finish(.success(url)) }
    }

    private func send(status: String, headers: [String] = [], to connection: NWConnection, then: @escaping @Sendable () -> Void = {}) {
        let lines = ["HTTP/1.1 \(status)"] + headers + ["Cache-Control: no-store", "Referrer-Policy: no-referrer", "Content-Length: 0", "Connection: close"]
        let head = Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        connection.send(content: head, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
            then()
            connection.cancel()
        })
    }
}
