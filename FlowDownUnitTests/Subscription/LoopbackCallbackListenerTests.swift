@testable import FlowDown
import Foundation
import Testing

@Suite(.serialized)
struct LoopbackCallbackListenerTests {
    private static let nextPage = URL(string: "flowdown-sign-in://done")!

    private func makeListener() -> LoopbackCallbackListener {
        LoopbackCallbackListener(path: "/auth/callback", nextPage: Self.nextPage) { $0.query()?.contains("state=right") == true }
    }

    private func url(_ port: UInt16, _ rest: String, host: String = "127.0.0.1") -> URL { URL(string: "http://\(host):\(port)\(rest)")! }

    @Test(.timeLimit(.minutes(1)))
    func onlyTheFittingCallbackIsTaken_andTheBrowserLearnsNothing() async throws {
        let listener = makeListener()
        let port = try await listener.listen()
        #expect(port != 0)

        #expect(try await ChatGPTTestBrowser.visit(url(port, "/")).status == 404)
        #expect(try await ChatGPTTestBrowser.visit(url(port, "/callback?state=right")).status == 404)
        #expect(try await ChatGPTTestBrowser.visit(url(port, "/auth/callback?code=forged&state=wrong")).status == 400)
        #expect(try await ChatGPTTestBrowser.visit(url(port, "/auth/callback?code=forged")).status == 400)

        let answer = try await ChatGPTTestBrowser.visit(url(port, "/auth/callback?code=first&state=right"))
        #expect(answer.status == 302 && answer.location == "flowdown-sign-in://done")
        #expect(try await ChatGPTTestBrowser.visit(url(port, "/auth/callback?code=second&state=right")).status == 400)
        #expect(try await listener.callback().query() == "code=first&state=right")

        listener.stop()
        try await Task.sleep(for: .milliseconds(200))
        #expect(await !ChatGPTTestBrowser.isListening(Int(port)))
    }

    @Test(.timeLimit(.minutes(1)))
    func nothingButTheLoopbackAddressIsServed() async throws {
        let listener = makeListener()
        defer { listener.stop() }
        let port = try await listener.listen()
        #expect(await ChatGPTTestBrowser.isListening(Int(port)))
        for host in ["[::1]"] + Self.otherAddresses {
            await #expect(throws: (any Error).self, "\(host)") { try await ChatGPTTestBrowser.visit(url(port, "/", host: host)) }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func listeningAgainKeepsThePort() async throws {
        let listener = makeListener()
        defer { listener.stop() }
        let port = try await listener.listen()
        #expect(try await listener.listen() == port)

        await listener.loseSocket()
        #expect(await !ChatGPTTestBrowser.isListening(Int(port)))
        #expect(try await listener.listen() == port)
        #expect(try await ChatGPTTestBrowser.visit(url(port, "/auth/callback?state=right")).status == 302)
        #expect(try await listener.callback().port == Int(port))
    }

    @Test(.timeLimit(.minutes(1)))
    func aTakenPortIsAnError() async throws {
        let listener = makeListener()
        defer { listener.stop() }
        let port = try await listener.listen()
        await listener.loseSocket()
        let holder = try #require(Self.take(port))
        await #expect(throws: LoopbackCallbackListener.Failure.self) { try await listener.listen() }
        close(holder)
        #expect(try await listener.listen() == port)
    }

    @Test(.timeLimit(.minutes(1)))
    func everyEndIsReported() async throws {
        let stopped = makeListener()
        try await stopped.listen()
        stopped.stop()
        await #expect(throws: LoopbackCallbackListener.Failure.stopped) { try await stopped.callback() }
        await #expect(throws: LoopbackCallbackListener.Failure.stopped) { try await stopped.listen() }

        let abandoned = makeListener()
        defer { abandoned.stop() }
        try await abandoned.listen()
        abandoned.abandon(SubscriptionError.cancelled)
        await #expect(throws: SubscriptionError.cancelled) { try await abandoned.callback() }

        let late = makeListener()
        defer { late.stop() }
        let port = try await late.listen()
        try await ChatGPTTestBrowser.visit(url(port, "/auth/callback?state=right"))
        late.abandon(SubscriptionError.cancelled)
        #expect(try await late.callback().query() == "state=right")

        let waiting = makeListener()
        defer { waiting.stop() }
        try await waiting.listen()
        let task = Task { try await waiting.callback() }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    /// A socket of somebody else on this port.
    static func take(_ port: UInt16) -> Int32? {
        let socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
        var reuse: Int32 = 1
        setsockopt(socket, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(socket, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard result == 0, Darwin.listen(socket, 1) == 0 else {
            close(socket)
            return nil
        }
        return socket
    }

    /// This device's IPv4 addresses in its networks.
    private static var otherAddresses: [String] {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return [] }
        defer { freeifaddrs(first) }
        return sequence(first: first, next: { $0?.pointee.ifa_next }).compactMap { entry in
            guard let address = entry?.pointee.ifa_addr, address.pointee.sa_family == UInt8(AF_INET) else { return nil }
            var name = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &name, socklen_t(name.count), nil, 0, NI_NUMERICHOST) == 0 else { return nil }
            let text = String(cString: name)
            return text.hasPrefix("127.") ? nil : text
        }
    }
}
