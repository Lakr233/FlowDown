@testable import FlowDown
import Foundation
import Storage

actor FlowDownTestContext {
    static let shared = FlowDownTestContext()

    func ensureBootstrappedEnvironment() throws {
        guard !AppEnvironment.isBootstrapped else { return }
        let storage = try Storage.db()
        let syncEngine = SyncEngine(storage: storage, containerIdentifier: CloudKitConfig.containerIdentifier, mode: .mock, automaticallySync: false)
        AppEnvironment.bootstrap(.init(storage: storage, syncEngine: syncEngine))
    }

    nonisolated static func waitUntil(
        timeout: Duration = .seconds(10),
        pollInterval: Duration = .milliseconds(10),
        _ condition: () -> Bool,
    ) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: pollInterval)
        }
        return true
    }
}
