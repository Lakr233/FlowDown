@testable import ChatClientKit
@preconcurrency @testable import FlowDown
import Foundation
import KWWKAI
import Testing

/// Commit 12, item 6 of the review of commit 11: the idle timeout of a streaming request (no byte for that long), today
/// and on the 6.0 path. Today's request (`RemoteRequestBuilder.makeRequest`) is `URLRequest(url:)`, whose own
/// `timeoutInterval` is left at its default (60 s), on `EventSource`'s session, configured with 300 s for the request and
/// for the resource; kwwk sets the request's `timeoutInterval` to its session's `timeoutIntervalForRequest` (300 s, today's
/// configuration on `KWWKPerRequestHTTPClient`). A server in the test process answers and then sends nothing for longer
/// than 60 s.
@Suite(.serialized, .globalAppState)
struct FDConvReviewElevenNetworkTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    /// The switch for the 70 s test, off by default.
    static let slowTestsFlag = "FLOWDOWN_ENABLE_SLOW_NETWORK_TESTS"
    static var slowTestsEnabled: Bool { ProcessInfo.processInfo.environment[slowTestsFlag] == "1" }

    /// How a request ended: what arrived, the error it ended with, and when, from its start.
    struct Outcome: CustomStringConvertible {
        var text = ""
        var events = 0
        var error: (any Error)?
        var seconds: Double = 0

        var timedOut: Bool { (error as? URLError)?.code == .timedOut || (error as NSError?)?.code == NSURLErrorTimedOut }
        var description: String { "\(events) events, \(text.count) bytes, \(error.map { "\($0)" } ?? "no error"), after \(String(format: "%.1f", seconds)) s" }
    }

    /// Today's request, as `RemoteCompletionsChatClient` builds it.
    static func todaysRequest(_ server: KWWKPausingServer) throws -> URLRequest {
        try RemoteRequestBuilder<[String: String]>(baseURL: server.base, path: "/v1/chat/completions", apiKey: "key", additionalHeaders: [:])
            .makeRequest(body: ["model": "m"], additionalField: [:])
    }

    /// Today's streaming client (`EventSource`, its 300 s) with `request`, read to its end.
    static func today(_ request: URLRequest) async -> Outcome {
        let start = ContinuousClock.now
        var outcome = Outcome()
        for await event in EventSource().dataTask(for: request).events() {
            switch event {
            case let .event(event):
                outcome.events += 1
                outcome.text += event.data ?? ""
            case let .error(error):
                outcome.error = error
            case .open, .closed:
                continue
            }
        }
        outcome.seconds = Self.seconds(since: start)
        return outcome
    }

    /// A kwwk client's request (as its providers send: no timeout of their own), read to its end.
    static func kwwk(_ client: some HTTPClient, _ url: URL) async -> Outcome {
        let start = ContinuousClock.now
        var outcome = Outcome()
        do {
            let (_, body) = try await client.stream(url: url, method: "POST", headers: ["Content-Type": "application/json"], body: Data("{}".utf8), cancellation: nil)
            for try await chunk in body {
                outcome.text += String(decoding: chunk, as: UTF8.self)
            }
        } catch {
            outcome.error = error
        }
        outcome.seconds = Self.seconds(since: start)
        return outcome
    }

    /// `request` on a session of `configuration`, with `URLSession.data(for:)`.
    static func plain(_ request: URLRequest, _ configuration: URLSessionConfiguration) async -> Outcome {
        let start = ContinuousClock.now
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        var outcome = Outcome()
        do {
            let (data, _) = try await session.data(for: request)
            outcome.text = String(decoding: data, as: UTF8.self)
        } catch {
            outcome.error = error
        }
        outcome.seconds = Self.seconds(since: start)
        return outcome
    }

    static func seconds(since start: ContinuousClock.Instant) -> Double {
        let elapsed = ContinuousClock.now - start
        return Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
    }

    /// Today's request and the 6.0 path's, each answered and then left 70 s without a byte, both get the rest: neither
    /// times out after 60 s. Today's request leaves its own `timeoutInterval` at the default 60 s, so it is the session's
    /// 300 s that applies to it; kwwk's request carries 300 s itself. The control, a request with 50 s set on it, on a
    /// session of the same configuration, times out after 50 s: the pause trips a timeout shorter than itself, and a value
    /// set on the request applies.
    ///
    /// It takes over 70 s, and the test plan runs one test at a time, so it runs only when asked for (review of commit 12):
    /// with `FLOWDOWN_ENABLE_SLOW_NETWORK_TESTS=1` in the test's environment (from `xcodebuild test`, set
    /// `TEST_RUNNER_FLOWDOWN_ENABLE_SLOW_NETWORK_TESTS=1` in xcodebuild's own). The test below, with a 2 s timeout, shows
    /// the same rule in every run.
    @Test(.enabled(if: Self.slowTestsEnabled, "takes over 70 s: set FLOWDOWN_ENABLE_SLOW_NETWORK_TESTS=1"), .timeLimit(.minutes(3)))
    func `a streaming request waits more than 60 s for the next byte today and on the 6.0 path`() async throws {
        let server = KWWKPausingServer(pause: 70)
        try server.start()
        defer { server.stop() }
        let request = try Self.todaysRequest(server)
        #expect(request.timeoutInterval == 60, "today's request keeps URLRequest's default")
        var control = request
        control.timeoutInterval = 50
        let url = try #require(request.url)

        async let today = Self.today(request)
        async let kwwk = Self.kwwk(KWWKPerRequestHTTPClient(), url)
        async let set = Self.plain(control, KWWKPerRequestHTTPClient.configuration())
        let (todays, kwwks, controls) = await (today, kwwk, set)

        #expect(todays.error == nil && todays.events == 2 && todays.text == "firstlast", "today's: \(todays)")
        #expect(todays.seconds >= 69, "today's: \(todays)")
        #expect(kwwks.error == nil && kwwks.text == KWWKPausingServer.first + KWWKPausingServer.last, "the 6.0 path's: \(kwwks)")
        #expect(kwwks.seconds >= 69, "the 6.0 path's: \(kwwks)")
        #expect(controls.timedOut && controls.seconds >= 45 && controls.seconds < 69, "a request with its own 50 s: \(controls)")
        print("[timeout] today's: \(todays); the 6.0 path's: \(kwwks); 50 s set on the request: \(controls)")
    }

    /// How each one gets its idle timeout, shown with a session whose request timeout is 2 s (its resource timeout 60 s):
    /// today's request, its own value left at the default 60 s, times out after 2 s (the session's value applies to a
    /// request that leaves its own unset); kwwk's client, on a session of that configuration, sets the session's 2 s on
    /// its request and times out after 2 s too.
    @Test(.timeLimit(.minutes(1)))
    func `a request that leaves its own timeout unset takes the session's, and kwwk sets the session's on its request`() async throws {
        let server = KWWKPausingServer(pause: 8)
        try server.start()
        defer { server.stop() }
        let configuration = KWWKPerRequestHTTPClient.configuration()
        configuration.timeoutIntervalForRequest = 2
        configuration.timeoutIntervalForResource = 60
        let request = try Self.todaysRequest(server)
        let url = try #require(request.url)
        let donor = URLSession(configuration: configuration)
        donor.invalidateAndCancel()

        async let today = Self.plain(request, configuration)
        async let kwwk = Self.kwwk(URLSessionHTTPClient(session: donor), url)
        let (todays, kwwks) = await (today, kwwk)

        #expect(todays.timedOut && todays.seconds >= 1.5 && todays.seconds < 7, "today's request: \(todays)")
        #expect(kwwks.timedOut && kwwks.seconds >= 1.5 && kwwks.seconds < 7, "kwwk's: \(kwwks)")
        print("[timeout] with 2 s on the session: today's request \(todays); kwwk's \(kwwks)")
    }
}

/// A server in the test process, on 127.0.0.1: it answers every request with a server-sent event (`first`), then sends
/// nothing for `pause` seconds, then a last event (`last`), and closes the connection.
final class KWWKPausingServer: @unchecked Sendable {
    struct Failure: Error, CustomStringConvertible { let description: String }

    static let first = "data: first\n\n"
    static let last = "data: last\n\n"

    let pause: TimeInterval
    private let lock = NSLock()
    private var stopped = false
    private(set) var port: UInt16 = 0

    init(pause: TimeInterval) { self.pause = pause }

    var base: String { "http://127.0.0.1:\(port)" }
    private var isStopped: Bool { lock.withLock { stopped } }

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
        thread.name = "kwwk-pausing-server"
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

    private func serve(_ fd: Int32) {
        defer { close(fd) }
        guard Self.readRequest(fd) else { return }
        let head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n"
        guard Self.write(fd, Data((head + Self.first).utf8)) else { return }
        Thread.sleep(forTimeInterval: pause)
        _ = Self.write(fd, Data(Self.last.utf8))
    }

    /// Reads a request's head and its body (by `Content-Length`); false when the connection ends first.
    private static func readRequest(_ fd: Int32) -> Bool {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 65536)
        let separator = Data("\r\n\r\n".utf8)
        while buffer.range(of: separator) == nil {
            let count = read(fd, &chunk, chunk.count)
            guard count > 0, buffer.count < 1 << 20 else { return false }
            buffer.append(contentsOf: chunk[0 ..< count])
        }
        guard let end = buffer.range(of: separator) else { return false }
        let head = String(decoding: buffer[buffer.startIndex ..< end.lowerBound], as: UTF8.self).lowercased()
        let length = head.components(separatedBy: "\r\n").first { $0.hasPrefix("content-length:") }
            .flatMap { Int($0.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) } ?? 0
        var body = buffer.count - end.upperBound
        while body < length {
            let count = read(fd, &chunk, chunk.count)
            guard count > 0 else { return false }
            body += count
        }
        return true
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
}
