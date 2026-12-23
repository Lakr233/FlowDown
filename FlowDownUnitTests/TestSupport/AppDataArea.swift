import Combine
@preconcurrency @testable import FlowDown
import Foundation
@testable import Storage
import Testing
import UIKit

/// The app on a data area of the test's own, and a launch made again there.
enum AppDataArea {
    @MainActor
    static func mainTurns(_ count: Int = 3) async {
        for _ in 0 ..< count {
            await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        }
    }

    /// A data area of its own as the app's, its list empty, and everything put back after.
    @MainActor
    static func withArea(_ label: String, _ body: @MainActor (any DataArea) async throws -> Void) async throws {
        let manager = ConversationManager.shared
        let sandbox = try DataAreaSandbox(label)
        defer { sandbox.finish() }
        let area = try ConvArea.area(sandbox)
        let root = area.conversationsURL
        let originalSource = FDConvSession.packageRootSource
        let originalPrepare = ConversationManager.prepareDataAreaAtLaunch
        let originalScanner = ConversationManager.makePackageScanner
        let originalAutoCreate = ConversationSelectionView.autoCreatesInitialConversationWhenEmpty
        let originalGuide = ConversationManager.shouldShowGuideMessage
        ConversationSelectionView.autoCreatesInitialConversationWhenEmpty = false
        ConversationManager.shouldShowGuideMessage = false
        FDConvSession.packageRootSource = .init(resolve: { root }, state: { .ready(root) })
        ConversationManager.prepareDataAreaAtLaunch = {}
        ConversationManager.makePackageScanner = nil
        await manager.files.resetAndStopReconciler()
        manager.scanAll()
        defer {
            ConversationManager.prepareDataAreaAtLaunch = originalPrepare
            ConversationManager.makePackageScanner = originalScanner
            FDConvSession.packageRootSource = originalSource
            manager.files.activeReconciler?.stopAndWait()
            manager.files.reset()
            ChatSelection.shared.select(.none)
            ConversationManager.shouldShowGuideMessage = originalGuide
            ConversationSelectionView.autoCreatesInitialConversationWhenEmpty = originalAutoCreate
            manager.scanAll()
        }
        try await body(area)
        await DataAreaQueue.drainAllQueues()
        await manager.files.resetAndStopReconciler()
    }

    /// The app quit and opened again: its list comes from the index.
    @MainActor
    static func relaunch(closing ids: [String]) async throws {
        let manager = ConversationManager.shared
        for id in ids {
            ConversationDataAreaSessionTests.close(id)
            try await DataAreaQueue.conversation(id).perform {}
        }
        await manager.files.activeReconciler?.waitUntilIdle()
        await manager.files.resetAndStopReconciler()
        manager.scanAll()
        ConversationManager.listConversationFilesAtLaunch()
        await manager.conversationFilesListed()
    }
}
