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

    enum Before: CaseIterable, Sendable {
        case finished, begun, ofAnotherAccount
    }

    /// The rows about another data area of the table in `MigrationFlowTests`.
    @Test(arguments: Before.allCases) @MainActor
    func `an upgrade before into another data area is not asked about again`(before: Before) async throws {
        try await SyncedDevice.with("gate-before-\(before)", oldDatabase: OldAppData.seed) { device in
            // Into the data on this device, unless it is the iCloud of an account.
            if before != .ofAnotherAccount { device.account.withLock { $0 = .init() } }
            let there = try await device.launch()
            try #require((there.kind == .local) == (before != .ofAnotherAccount))
            try #require(device.conversationIds(in: there) == OldAppData.chatIds)
            if before == .begun {
                try MigrationStateStore.update(at: MigrationStateStore.fileURL(for: there)) {
                    $0.conversationsCompleted = false
                    $0.completedConversations[OldAppData.chatIds[1]] = nil
                }
            }

            // The person signs in while the app is closed.
            let isOther = before == .ofAnotherAccount
            device.account.withLock {
                $0 = isOther ? .init(container: device.containerB, token: DataAreaSandbox.tokenB) : .init(container: device.sandbox.container, token: DataAreaSandbox.tokenA)
            }
            var decisions: [MigrationLaunchDecision] = []
            let watch = Self.coordinator.launchDecision.dropFirst().sink { decisions.append($0) }
            defer { watch.cancel() }
            await device.startAgain(waitsForContinue: true)
            #expect(!Self.coordinator.isAwaitingFirstUpgradeConfirmation && !Self.coordinator.holdsOldData)
            #expect(!decisions.contains(.intro))
            #expect(decisions.last == (before == .begun ? .resumeProgress : .notNeeded))
            let here = try #require(FDConvDataArea.activeArea)
            #expect(here.kind == .iCloud && here.identity != there.identity)
            // The app may have made an empty chat there.
            #expect(device.conversationIds(in: here).filter(OldAppData.chatIds.contains) == (isOther ? [] : OldAppData.chatIds))
            #expect(device.titlesInApp.filter(OldAppData.chatTitles.contains) == (isOther ? [] : OldAppData.chatTitles))
        }
    }

    /// A newer version of the app wrote the iCloud data of the other account.
    @Test @MainActor
    func `a data area that cannot be written keeps the first page, and the second one can be left`() async throws {
        try await SyncedDevice.with("gate-read-only", oldDatabase: OldAppData.seed) { device in
            await device.startAgain(waitsForContinue: true)
            let areaB = try await device.changeAccount(container: device.containerB, token: DataAreaSandbox.tokenB)
            try Data(#"{"version":99}"#.utf8).write(to: areaB.formatURL, options: .atomic)
            let areaA = try await device.changeAccount(container: device.sandbox.container, token: DataAreaSandbox.tokenA)
            try Self.expectNothingMoved(device)

            // There and back: that is no "Continue".
            let readOnly = try await device.changeAccount(container: device.containerB, token: DataAreaSandbox.tokenB)
            try #require(readOnly.access.isReadOnly)
            #expect(Self.coordinator.isAwaitingFirstUpgradeConfirmation && Self.coordinator.launchDecision.value == .intro)
            _ = try await device.changeAccount(container: device.sandbox.container, token: DataAreaSandbox.tokenA)
            await DataAreaQueue.drainAllQueues()
            try Self.expectNothingMoved(device)

            _ = try await device.changeAccount(container: device.containerB, token: DataAreaSandbox.tokenB)
            Self.coordinator.confirmFirstUpgradeMigration()
            await device.settle()
            try Self.expectPausedWithLater()
            Self.coordinator.prepareForRetry(isReimport: false)
            await Self.coordinator.retryFromFlow(isReimport: false)
            await device.settle()
            try Self.expectPausedWithLater()
            #expect(device.conversationIds(in: readOnly).isEmpty)

            // The next launch there says nothing about it.
            await device.startAgain(waitsForContinue: true)
            #expect(!Self.coordinator.holdsOldData && Self.coordinator.launchDecision.value == .notNeeded)
            #expect(Self.coordinator.progress.value == MigrationProgress())

            _ = try await device.changeAccount(container: device.sandbox.container, token: DataAreaSandbox.tokenA)
            #expect(Self.coordinator.progress.value.phase == .completed)
            #expect(device.conversationIds(in: areaA) == OldAppData.chatIds)
        }
    }

    @MainActor
    private static func expectPausedWithLater(sourceLocation: SourceLocation = #_sourceLocation) throws {
        #expect(!coordinator.progress.value.isMigrating, sourceLocation: sourceLocation)
        let page = MigrationProgressViewState.make(from: coordinator.uiSnapshot.value)
        #expect(page.title == String(localized: "Update Paused"), sourceLocation: sourceLocation)
        #expect(page.actionBar.primaryAction == .tryAgain && page.actionBar.isPrimaryEnabled, sourceLocation: sourceLocation)
        #expect(page.actionBar.secondaryAction == .dismissLater, sourceLocation: sourceLocation)
    }

    /// Its answer could not be saved before "Continue", and it would wait until the system ends it.
    @Test @MainActor
    func `a shortcut that saves its answer and came before the first page asks nobody anything`() async throws {
        try await SyncedDevice.with("gate-shortcut", oldDatabase: OldAppData.seed) { device in
            let mayOpen = DispatchSemaphore(value: 0)
            let recorder = STTest.Recorder()
            var shortcut: Task<String, Error>?
            await device.startAgain(waitsForContinue: true) {
                let prepare = ConversationManager.prepareDataAreaAtLaunch
                ConversationManager.prepareDataAreaAtLaunch = {
                    mayOpen.wait()
                    try prepare()
                }
                shortcut = Task { @MainActor in
                    // As every shortcut begins: nobody knows yet that this is a first upgrade.
                    defer { mayOpen.signal() }
                    try ShortcutEnvironmentGuard.ensureBootstrapped()
                    mayOpen.signal()
                    return try await STTest.execute(
                        options: .init(allowsImages: false, saveToConversation: true),
                        deps: STTest.dependencies(responseText: "An answer", recorder: recorder),
                    )
                }
            }
            try #require(Self.coordinator.isAwaitingFirstUpgradeConfirmation)
            do {
                let answer = try await shortcut?.value
                Issue.record("answered: \(answer ?? "")")
            } catch ShortcutError.appNotReady {}
            #expect(recorder.streamedMessages.isEmpty && recorder.persisted.isEmpty)

            Self.coordinator.confirmFirstUpgradeMigration()
            await device.settle()
            let answer = try await STTest.execute(
                options: .init(allowsImages: false, saveToConversation: true),
                deps: STTest.dependencies(responseText: "An answer", recorder: recorder),
            )
            #expect(answer == "An answer" && recorder.persisted.count == 1)
        }
    }

    /// The first screen takes "no page" for good, and may ask before the main thread gets to what was sent to it.
    @Test @MainActor
    func `nobody finds an earlier answer once the launch has begun`() async throws {
        try await SyncedDevice.with("gate-pending", oldDatabase: OldAppData.seed) { device in
            await device.startAgain(waitsForContinue: true)
            try #require(Self.coordinator.launchDecision.value == .intro)
            Self.coordinator.startAtLaunch(awaitUserConfirmationOnFirstUpgrade: true)
            #expect(Self.coordinator.launchDecision.value == .pending)
            Self.coordinator.confirmFirstUpgradeMigration()
            await device.settle()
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
