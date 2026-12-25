@testable import ChatClientKit
import ConfigurableKit
@preconcurrency @testable import FlowDown
import Foundation
import Storage
import Testing

enum ModelTest {
    static let ping: [ChatRequestBody.Message] = [.user(content: .text("Ping"))]
    struct TimeoutError: Error {}

    final class Locked<State>: @unchecked Sendable {
        private let lock = NSLock()
        private var state: State
        init(_ initialState: State) { state = initialState }
        var value: State { lock.withLock { state } }
        @discardableResult
        func withLock<R>(_ body: (inout State) -> R) -> R { lock.withLock { body(&state) } }
    }

    actor AsyncGate {
        private var isOpen = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        func wait() async {
            guard !isOpen else { return }
            await withCheckedContinuation { waiters.append($0) }
        }
        func open() {
            isOpen = true
            let pending = waiters
            waiters.removeAll()
            pending.forEach { $0.resume() }
        }
    }

    static func streamSpy(_ build: @escaping @Sendable (AsyncThrowingStream<ChatResponseChunk, Error>.Continuation) -> Void) -> ChatServiceSpy {
        ChatServiceSpy(streamHandler: { _ in AnyAsyncSequence(AsyncThrowingStream<ChatResponseChunk, Error> { build($0) }) })
    }

    private static func tempRoot(_ name: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(name).appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    static func withTempDir<T>(_ name: String = "ModelTests", _ body: (URL) throws -> T) throws -> T {
        let root = tempRoot(name)
        defer { try? FileManager.default.removeItem(at: root) }
        return try body(root)
    }

    static func withIsolatedManager(
        _ name: String = "ModelTests",
        bootstrap: Bool = true,
        createDirs: Bool = false,
        gpu: Bool = false,
        isolatedQueue: Bool = false,
        onDevice: Bool = false,
        namesPackages: Bool = false,
        _ body: (ModelManager, URL) async throws -> Void
    ) async throws {
        if bootstrap { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }
        let root = tempRoot(name)
        defer { try? FileManager.default.removeItem(at: root) }
        let modelDir = root.appendingPathComponent("Models.Local", isDirectory: true)
        let tempDir = root.appendingPathComponent("Models.Local.Temp", isDirectory: true)
        if createDirs {
            try FileManager.default.createDirectory(at: modelDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        }
        let manager = ModelManager(localModelDir: modelDir, localModelDownloadTempDir: tempDir, namesPackages: namesPackages)
        if gpu { manager.gpuSupportProvider = { true } }
        if isolatedQueue { manager.localInferenceQueue = LocalInferenceQueue(offload: {}) }
        if onDevice { manager.onDeviceModelPredicate = { _ in true } }
        try await body(manager, root)
    }

    static func withTempDefaults<T>(_ prefix: String, _ body: (UserDefaultKeyValueStorage) throws -> T) throws -> T {
        let suiteName = "\(prefix).\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        return try body(UserDefaultKeyValueStorage(suite: defaults))
    }

    static func localModel(_ id: String, _ identifier: String, downloaded: Date = .now, size: UInt64 = 0, capabilities: Set<ModelCapabilities> = [], context: ModelContextLength = .short_8k) -> LocalModel {
        LocalModel(id: id, model_identifier: identifier, downloaded: downloaded, size: size, capabilities: capabilities, context: context)
    }

    static func writeLocalModel(_ model: LocalModel, into modelsDir: URL, dirName: String? = nil, files: [String: Data] = ["weights.bin": Data(repeating: 0x00, count: 4)]) throws -> URL {
        let modelDir = modelsDir.appendingPathComponent(dirName ?? model.id, isDirectory: true)
        let manifestDir = modelDir.appendingPathComponent("manifest", isDirectory: true)
        let contentDir = modelDir.appendingPathComponent("content", isDirectory: true)
        try FileManager.default.createDirectory(at: manifestDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: contentDir, withIntermediateDirectories: true)
        try PropertyListEncoder().encode(model).write(to: manifestDir.appendingPathComponent("info.plist"), options: .atomic)
        for (name, data) in files { try data.write(to: contentDir.appendingPathComponent(name), options: .atomic) }
        return modelDir
    }

    static func pack(model: LocalModel, with manager: ModelManager) async throws -> (url: URL, cleanUp: () -> Void) {
        try await withCheckedThrowingContinuation { cont in
            manager.pack(model: model) { url, cleanUp in
                guard let url else {
                    cleanUp()
                    cont.resume(throwing: NSError(domain: "ModelTest", code: 1))
                    return
                }
                cont.resume(returning: (url, cleanUp))
            }
        }
    }

    static func unpackAndImport(url: URL, with manager: ModelManager) async -> Result<LocalModel, Error> {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async { cont.resume(returning: manager.unpackAndImport(modelAt: url)) }
        }
    }

    static func eventually(deadline: Duration = .seconds(10), interval: Duration = .milliseconds(20), _ condition: @escaping () async -> Bool) async -> Bool {
        let start = ContinuousClock.now
        while ContinuousClock.now - start < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: interval)
        }
        return await condition()
    }

    static func withTimeout<T: Sendable>(_ duration: Duration, _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(for: duration)
                throw TimeoutError()
            }
            let value = try await group.next()!
            group.cancelAll()
            return value
        }
    }

    static func collectText(from stream: AsyncThrowingStream<ChatResponseChunk, Error>) async throws -> String {
        var text = ""
        for try await chunk in stream { if case let .text(value) = chunk { text += value } }
        return text
    }
}

extension ModelTest.Locked where State == [String] {
    func append(_ event: String) { withLock { $0.append(event) } }
}
