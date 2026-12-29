@testable import FlowDown
import Foundation
import Storage

actor FlowDownTestContext {
    static let shared = FlowDownTestContext()

    private let fakeKeychain = FakeKeychainBackend()
    private var didInstallFakeKeychain = false

    func ensureBootstrappedEnvironment() async throws {
        // The test host's own sidebar makes a chat whenever its list is empty, so every test with a data area of its own
        // left one in the host's, and each later test waited until all of them were listed.
        await MainActor.run { ConversationSelectionView.autoCreatesInitialConversationWhenEmpty = false }
        if !AppEnvironment.isBootstrapped {
            AppEnvironment.bootstrap(try AppEnvironment.Container.live())
        }
        if !didInstallFakeKeychain {
            didInstallFakeKeychain = true
            let store = SecretStore(backend: fakeKeychain)
            ModelManager.shared.secretStore = store
            MCPService.shared.secretStore = store
            DataMaintenance.secretStore = store
        }
        if DataAreaMigrationCoordinator.shared.hasStarted {
            await DataAreaMigrationCoordinator.shared.waitForLaunchReady()
        }
        let needsAreaActivation = FDConvDataArea.activeArea == nil
            || SmallFilesCoordinator.shared.activeArea == nil
            || ConversationManager.shared.dataAreaConversationsRoot() == nil
        if needsAreaActivation {
            let result = try await DataAreaQueue.shared.perform {
                try FDConvDataArea.prepare()
            }
            await ConversationManager.switchDataArea(to: result.area)
            await SmallFilesCoordinator.shared.activate(area: result.area)
        }
        await ConversationManager.shared.conversationFilesListed()
    }

    /// Creates an empty 6.0 conversation in the active data area (no guide message, no auto system prompt).
    @MainActor
    static func makeConversation(
        title: String = "Test \(UUID().uuidString.prefix(8))",
        _ block: Storage.ConversationMakeInitDataBlock? = nil,
    ) -> Conversation {
        ConversationManager.shared.makeConversationInDataArea(
            root: ConversationManager.shared.dataAreaConversationsRoot(),
        ) { c in
            c.update(\.title, to: title)
            block?(c)
        }
    }

    /// Flushes queued file writes and drains the index reconciler for `conversationID` so reads and searches see them.
    static func flushConversation(_ conversationID: Conversation.ID) async {
        await InferenceIntentHandler.flushConversationFile(for: conversationID)
        if let reconciler = ConversationManager.shared.files.activeReconciler {
            await reconciler.drain()
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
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
