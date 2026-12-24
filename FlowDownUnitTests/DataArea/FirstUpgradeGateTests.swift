import Combine
@preconcurrency @testable import FlowDown
import Foundation
@testable import Storage
import Testing
import UIKit

/// Nothing of 5.x is moved before "Continue", however the app was started, and nothing waits for ever.
@Suite(.serialized, .globalAppState)
struct FirstUpgradeGateTests {
    private static var coordinator: DataAreaMigrationCoordinator { .shared }

    @Test @MainActor
    func `a first upgrade moves nothing before Continue, also after the app was closed on that page`() async throws {
        try await SyncedDevice.with("gate", oldDatabase: OldAppData.seed) { device in
            var selected: Conversation.ID?
            for _ in 1 ... 2 {
                // The chat of the first screen is opened before the launch knows anything.
                selected = await device.startAgain(waitsForContinue: true)
                #expect(OldAppData.chatIds.contains(try #require(selected)))
                #expect(Self.coordinator.launchDecision.value == .intro)
                // The system wakes the app.
                var configuration = BackgroundSyncCoordinator.Configuration()
                configuration.processingTimeout = 2
                let pass = await LiveBackgroundSyncPerformer { _ in }.performProcessingPass(configuration: configuration) { false }
                #expect(!pass.cancelled && pass.legacyPullOutcome == .skippedBusy)
                // A shortcut says that the app has to be opened.
                await #expect(throws: ShortcutError.self) { try await ShortcutEnvironmentGuard.conversationsListed() }
                Self.coordinator.appDidEnterBackground()
                Self.coordinator.appWillEnterForeground()
                await DataAreaQueue.drainAllQueues()
                try Self.expectNothingMoved(device)
            }

            Self.coordinator.confirmFirstUpgradeMigration()
            await device.settle()
            let area = try #require(FDConvDataArea.activeArea)
            #expect(device.conversationIds(in: area) == OldAppData.chatIds)
            #expect(device.modelFiles(in: area).count == 1)
            let session = ConversationSessionManager.shared.session(for: try #require(selected))
            await session.waitUntilOpen()
            #expect(session.engine?.openError == nil && session.messages.contains { $0.document.hasPrefix("Private message") })

            // From then on a launch waits for nobody.
            let again = try #require(await device.startAgain(waitsForContinue: true))
            #expect(!Self.coordinator.holdsOldData && Self.coordinator.launchDecision.value == .notNeeded)
            #expect(ConversationSessionManager.shared.session(for: again).engine?.isOpening == false)
        }
    }

    @Test(arguments: [true, false]) @MainActor
    func `another account while the first page is open changes nothing of that`(isSignedOut: Bool) async throws {
        try await SyncedDevice.with("gate-account-\(isSignedOut)", oldDatabase: OldAppData.seed) { device in
            let selected = try #require(await device.startAgain(waitsForContinue: true))
            let area = try await device.changeAccount(
                container: isSignedOut ? nil : device.containerB, token: isSignedOut ? nil : DataAreaSandbox.tokenB,
            )
            #expect((area.kind == .local) == isSignedOut)
            #expect(Self.coordinator.isAwaitingFirstUpgradeConfirmation && Self.coordinator.launchDecision.value == .intro)
            // The app behind the page is whole.
            #expect(device.titlesInApp == OldAppData.chatTitles)
            await DataAreaQueue.drainAllQueues()
            try Self.expectNothingMoved(device)

            Self.coordinator.confirmFirstUpgradeMigration()
            await device.settle()
            #expect(device.conversationIds(in: area) == OldAppData.chatIds)
            let session = ConversationSessionManager.shared.session(for: selected)
            await session.waitUntilOpen()
            #expect(session.engine?.openError == nil)
        }
    }

    @Test @MainActor
    func `a link that opened the app gets its chat after Continue, and leaves the button of the page free`() async throws {
        try await SyncedDevice.with("gate-link", oldDatabase: OldAppData.seed) { device in
            await device.startAgain(waitsForContinue: true)
            let main = MainController()
            main.hasScheduledWelcome = true
            main.launchMigrationPresentationDelay = 0.02
            defer { main.chatView.cancellables.removeAll() }
            try await withAsyncWindow(root: main) { _, _ in
                defer { main.presentedViewController?.dismiss(animated: false) }
                try await ConvTest.waitUntil(timeout: .seconds(10)) { MigrationFlow.presentedEntry == .intro && main.presentedViewController != nil }
                let text = main.chatView.editor.inputEditor.textView
                main.queueNewConversation(text: "")
                try await Task.sleep(for: .milliseconds(300))
                #expect(device.titlesInApp == OldAppData.chatTitles)
                try Self.expectNothingMoved(device)

                Self.coordinator.confirmFirstUpgradeMigration()
                try await ConvTest.waitUntil(timeout: .seconds(20)) {
                    main.chatView.conversationIdentifier.map { !OldAppData.chatIds.contains($0) } ?? false
                }
                try await Task.sleep(for: .milliseconds(300))
                #expect(!text.isFirstResponder)
                await device.settle()

                main.presentedViewController?.dismiss(animated: false)
                try await ConvTest.waitUntil(timeout: .seconds(10)) { MigrationFlow.presentedEntry == nil }
                main.chatView.focusEditor()
                #expect(text.isFirstResponder)
            }
        }
    }

    @MainActor
    private static func expectNothingMoved(_ device: SyncedDevice, sourceLocation: SourceLocation = #_sourceLocation) throws {
        #expect(coordinator.isAwaitingFirstUpgradeConfirmation, sourceLocation: sourceLocation)
        let area = try #require(FDConvDataArea.activeArea, sourceLocation: sourceLocation)
        #expect(device.conversationIds(in: area).isEmpty && device.modelFiles(in: area).isEmpty, sourceLocation: sourceLocation)
        #expect(device.idsInKeychain.isEmpty, sourceLocation: sourceLocation)
        let state = MigrationStateStore.fileURL(for: area), session = MigrationSessionStore.fileURL(for: area)
        #expect(!FileManager.default.fileExists(atPath: state.path) && !FileManager.default.fileExists(atPath: session.path), sourceLocation: sourceLocation)
    }
}
