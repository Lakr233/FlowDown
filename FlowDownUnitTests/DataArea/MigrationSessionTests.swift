import Combine
import ConfigurableKit
@preconcurrency @testable import FlowDown
import Foundation
import os
@testable import Storage
import Testing
import UIKit

/// One migration is one session: whoever opens it sees the same one, it goes on after the app was in the background or closed,
/// and it ends by hand, with the account, with sync and with an erase.
@Suite(.serialized, .globalAppState)
struct MigrationSessionTests {
    typealias F = DataAreaFixtures

    private static var coordinator: DataAreaMigrationCoordinator { .shared }
    private static let chats = 3
    /// The requests of one whole read of `chats` chats.
    private static let wholeRead = ["nil", "t1", "t2"]

    // MARK: One Session

    @Test @MainActor
    func `opened three times while it runs there is one read, and the progress never goes back`() async throws {
        try await Self.with("open-thrice") { device, history in
            history.hold("t1")
            Self.coordinator.openSession()
            let seen = Self.progress()
            try await history.waitUntilHeld("t1")
            for _ in 1 ... 3 {
                Self.coordinator.openSession()
                #expect(Self.coordinator.currentSession == .init(phase: .running, isRequested: true))
            }
            history.answer("t1")
            try await Self.waitUntilOver(device)
            #expect(history.takeRequests() == Self.wholeRead)
            Self.expectNeverBack(seen.all)
            #expect(Self.coordinator.currentSession == .init(phase: .finished, isRequested: true))
        }
    }

    @Test @MainActor
    func `finished in the background it still shows what came out, and only the finishing button makes room for a new one`() async throws {
        try await Self.with("open-finished") { device, history in
            Self.coordinator.openSession()
            try await Self.waitUntilOver(device)
            #expect(history.takeRequests() == Self.wholeRead)
            let page = Self.coordinator.uiSnapshot.value

            Self.coordinator.openSession()
            await device.settle()
            #expect(history.takeRequests().isEmpty)
            #expect(Self.coordinator.uiSnapshot.value == page)
            #expect(page.progress.phase == .completed)

            Self.coordinator.endSession()
            #expect(Self.coordinator.currentSession == nil)
            Self.coordinator.openSession()
            try await Self.waitUntilOver(device)
            #expect(history.takeRequests() == Self.wholeRead)
        }
    }

    @Test @MainActor
    func `opening it while the launch migrates shows that migration`() async throws {
        try await SyncedDevice.with("open-launch", puller: History.first, oldDatabase: OldAppData.seed) { device in
            let history = try History.reset(chats: Self.chats)
            history.hold("t1")
            Self.coordinator.startAtLaunch()
            try await history.waitUntilHeld("t1")
            Self.coordinator.openSession()
            #expect(Self.coordinator.currentSession == .init(phase: .running, isRequested: false))
            history.answer("t1")
            try await Self.waitUntilOver(device)
            #expect(history.takeRequests() == Self.wholeRead)
            #expect(Self.coordinator.currentSession == .init(phase: .finished, isRequested: false))
            #expect(Self.coordinator.uiSnapshot.value.updatedConversationCount == Self.chats + OldAppData.chatIds.count)
        }
    }

    @Test @MainActor
    func `opened during a launch that has nothing to do it starts right after`() async throws {
        try await Self.with("open-quiet-launch") { device, history in
            Self.coordinator.startAtLaunch()
            Self.coordinator.openSession()
            try await ConvTest.waitUntil(timeout: .seconds(20)) { Self.coordinator.currentSession?.phase == .finished }
            await device.settle()
            #expect(history.takeRequests() == Self.wholeRead)
            #expect(Self.coordinator.currentSession == .init(phase: .finished, isRequested: true))
        }
    }

    @Test @MainActor
    func `closed in the middle of a read it goes on from there at the next launch`() async throws {
        try await Self.with("killed-reading") { device, history in
            history.hold("t1")
            Self.coordinator.openSession()
            try await history.waitUntilHeld("t1")
            _ = history.takeRequests()

            let seen = Self.progress()
            await device.startAgain()
            try await Self.waitUntilOver(device)
            #expect(history.takeRequests() == ["t1", "t2"])
            #expect(Self.coordinator.currentSession == .init(phase: .finished, isRequested: true))
            let counts = seen.all.filter { $0.phase == .pullingLegacyCloud }.map(\.completed)
            #expect(!counts.isEmpty && counts.allSatisfy { $0 >= 1 }, "read so far: \(counts)")
        }
    }

    @Test @MainActor
    func `closed after it finished it shows the same page, and reads nothing`() async throws {
        try await Self.with("killed-finished") { device, history in
            Self.coordinator.openSession()
            try await Self.waitUntilOver(device)
            _ = history.takeRequests()
            let page = Self.coordinator.uiSnapshot.value

            await device.startAgain()
            #expect(Self.coordinator.currentSession == .init(phase: .finished, isRequested: true))
            Self.coordinator.openSession()
            await device.settle()
            #expect(history.takeRequests().isEmpty)
            #expect(Self.coordinator.uiSnapshot.value == page)

            Self.coordinator.endSession()
            await device.startAgain()
            #expect(Self.coordinator.currentSession == nil)
        }
    }

    @Test @MainActor
    func `Try Again and Retry while it runs start nothing`() async throws {
        try await Self.with("retry-running") { device, history in
            history.hold("t1")
            Self.coordinator.openSession()
            try await history.waitUntilHeld("t1")
            let again = Task { @MainActor in
                Self.coordinator.prepareForRetry(isReimport: true)
                await Self.coordinator.retryFromFlow(isReimport: true)
            }
            let retry = Task { @MainActor in
                Self.coordinator.prepareForRetry(isReimport: false)
                _ = try? await Self.coordinator.retryFailedItems()
            }
            history.answer("t1")
            await again.value
            await retry.value
            try await Self.waitUntilOver(device)
            #expect(history.takeRequests() == Self.wholeRead)
            #expect(Self.coordinator.uiSnapshot.value.isReimportMode)
        }
    }

    @Test @MainActor
    func `Try Again after it stopped goes on in the same session`() async throws {
        try await Self.with("retry-stopped") { device, history in
            history.hold("t1")
            Self.coordinator.openSession()
            try await history.waitUntilHeld("t1")
            history.answer("t1", fails: true)
            try await Self.waitUntilOver(device)
            #expect(Self.coordinator.currentSession == .init(phase: .stopped, isRequested: true))
            #expect(MigrationProgressViewState.make(from: Self.coordinator.uiSnapshot.value).actionBar.primaryAction == .tryAgain)
            _ = history.takeRequests()

            // Opening it does not start it.
            Self.coordinator.openSession()
            await device.settle()
            #expect(history.takeRequests().isEmpty)

            await Self.coordinator.retryFromFlow(isReimport: true)
            try await Self.waitUntilOver(device)
            #expect(history.takeRequests() == ["t1", "t2"])
            #expect(Self.coordinator.currentSession == .init(phase: .finished, isRequested: true))
        }
    }

    @Test @MainActor
    func `Retry Unupdated Items stays in the session`() async throws {
        struct Broken: Error {}
        try await Self.with("retry-failed") { device, history in
            Self.coordinator.itemFailureHook = { if $0.id == History.ids(1)[0] { throw Broken() } }
            Self.coordinator.openSession()
            try await Self.waitUntilOver(device)
            #expect(Self.coordinator.currentSession == .init(phase: .finished, isRequested: true))
            #expect(Self.coordinator.failedItems.value.count == 1)
            _ = history.takeRequests()

            Self.coordinator.itemFailureHook = nil
            _ = try await Self.coordinator.retryFailedItems()
            await device.settle()
            #expect(Self.coordinator.failedItems.value.isEmpty)
            #expect(!history.takeRequests().contains("nil"))
            #expect(Self.coordinator.currentSession == .init(phase: .finished, isRequested: true))
        }
    }

    @Test @MainActor
    func `the migration before Delete Old Data leaves the page where it is`() async throws {
        try await Self.with("before-deletion") { device, history in
            Self.coordinator.openSession()
            try await Self.waitUntilOver(device)
            _ = history.takeRequests()
            let page = Self.coordinator.uiSnapshot.value

            let seen = Self.progress()
            try await DataAreaSwitchCoordinator.shared.runSerializedOperation {
                try await Self.coordinator.moveOldDataBeforeDeletion()
            }
            await device.settle()
            #expect(history.takeRequests() == Self.wholeRead)
            #expect(seen.all.allSatisfy { $0.phase == .completed }, "shown: \(seen.all.map(\.phase))")
            #expect(Self.coordinator.uiSnapshot.value == page)
            #expect(Self.coordinator.currentSession == .init(phase: .finished, isRequested: true))
        }
    }

    @Test @MainActor
    func `opened after the old data was deleted the page only says so, and nothing starts`() async throws {
        try await Self.with("open-deleted") { device, history in
            let deletion = OldDataDeletionRun.shared
            defer { deletion.phase.send(.none) }
            await deletion.start({})?.value
            try await withAsyncWindow { _, settings in
                let flow = try #require(MigrationFlow.present(from: settings, entry: .reimport))
                let page = try #require((settings.presentedViewController as? UINavigationController)?.topViewController as? MigrationProgressPage)
                // Presenting it only loads it a moment later, and it says nothing of the deletion before.
                page.loadViewIfNeeded()
                #expect(page.currentViewState.deletion == .done)
                await device.settle()
                #expect(Self.coordinator.currentSession == nil)
                #expect(history.takeRequests().isEmpty)
                #expect(page.currentViewState.deletion == .done)
                flow.finish()
            }
            #expect({ if case .none = deletion.phase.value { true } else { false } }())
        }
    }

    @Test @MainActor
    func `Delete Old Data is not there before Migrate Data is over, and deletes nothing`() async throws {
        try await Self.with("deletion-too-early") { device, history in
            _ = try Evicted(OldAppData.chatIds[0], device)
            try history.add(title: "From the other device", id: OldAppData.chatIds[0])
            Self.coordinator.openSession()
            try await Self.waitUntilOver(device)
            try #require(Self.coordinator.currentSession == .init(phase: .stopped, isRequested: true))

            try await Self.expectNoDeletion(device)
        }
    }

    /// FlowDown 5.x is used again on this device, for a chat that is not downloaded here.
    @Test @MainActor
    func `what 5.x wrote later for a chat that is not downloaded keeps the old data, also when everything was moved before`() async throws {
        try await Self.with("later-not-here") { device, _ in
            #expect(try Self.canDelete(device))
            let id = OldAppData.chatIds[0]
            let chat = try Evicted(id, device)
            let text = "Added in 5.x later"
            AppEnvironment.current.legacyDatabase.close()
            let database = try SQLiteTestSeeder(databaseDir: AppEnvironment.current.legacyDatabase.databaseLocation.deletingLastPathComponent())
            _ = try database.makeMessage(with: id) {
                $0.update(\.role, to: .user)
                $0.update(\.document, to: text)
            }
            try database.checkpointAndClose()

            await device.startAgain()
            try #require(Self.coordinator.currentSession?.phase != .stopped)
            try await Self.expectNoDeletion(device)

            try chat.arrive()
            await device.startAgain()
            #expect(try String(contentsOf: ConversationPackage.jsonlURL(package: chat.package), encoding: .utf8).contains(text))
            #expect(try Self.canDelete(device))
        }
    }

    /// Where the next launch, or the next run, comes in while one still ends.
    enum Overtaken: CaseIterable, Sendable {
        case atItsEnd
        case byAnError
        case whileItReadsTheHistory
    }

    @Test(arguments: Overtaken.allCases) @MainActor
    func `what an earlier launch still has to say never reaches the page of the next one`(overtaken: Overtaken) async throws {
        let readsHistory = overtaken == .whileItReadsTheHistory
        try await SyncedDevice.with("overtaken-\(overtaken)", puller: readsHistory ? History.first : nil, oldDatabase: OldAppData.seed) { device in
            let history = try History.reset(chats: Self.chats)
            let opensNext = DispatchSemaphore(value: 0)
            var pages: [MigrationFlowSnapshot] = [], steps: [MigrationProgress] = [], hasNext = false
            /// The next launch waits before it says anything itself. Its page is open.
            let startNext: @MainActor () -> Void = {
                guard !hasNext else { return }
                hasNext = true
                ConversationManager.prepareDataAreaAtLaunch = {
                    opensNext.wait()
                    _ = try FDConvDataArea.prepare()
                }
                Self.coordinator.startAtLaunch()
                Self.coordinator.prepareForReimport()
            }
            var watching = Set<AnyCancellable>()
            Self.coordinator.uiSnapshot.dropFirst().sink { if hasNext { pages.append($0) } }.store(in: &watching)
            Self.coordinator.progress.dropFirst().sink { if hasNext { steps.append($0) } }.store(in: &watching)

            Self.coordinator.pausesBeforePhase2ForTesting = true
            Self.coordinator.startAtLaunch()
            await Self.coordinator.waitForLaunchReady()
            let first = Task { await Self.coordinator.waitForBackgroundMigration() }
            try await Task.sleep(for: .milliseconds(100))
            switch overtaken {
            case .atItsEnd:
                // Everything is moved, and the list looks once more before the launch says so.
                ConversationManager.shared.conversations.dropFirst().sink { _ in
                    if Self.coordinator.uiSnapshot.value.conversationsCompleted { startNext() }
                }.store(in: &watching)
            case .byAnError:
                Self.coordinator.beforeItemHook = { _, _ in
                    DispatchQueue.main.sync { MainActor.assumeIsolated { startNext() } }
                    throw CocoaError(.fileWriteOutOfSpace)
                }
            case .whileItReadsTheHistory:
                history.hold("t1")
            }
            Self.coordinator.resumePausedPhase2ForTesting()
            if readsHistory {
                try await history.waitUntilHeld("t1")
                startNext()
                history.answer("t1")
            }
            await first.value
            await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }

            #expect(hasNext)
            let page = try #require(pages.firstIndex { $0.isReimportMode })
            #expect(pages[page].progress == .init(phase: .smallFiles))
            #expect(pages[page...].allSatisfy { $0 == pages[page] }, "\(pages[page...].map(\.progress))")
            #expect(steps.isEmpty, "\(steps)")

            watching = []
            Self.coordinator.beforeItemHook = nil
            opensNext.signal()
            await device.settle()
            #expect(Self.old(in: try #require(FDConvDataArea.activeArea), device).count == OldAppData.chatIds.count + (readsHistory ? Self.chats : 0))
        }
    }

    // MARK: Its End

    enum Ending: CaseIterable, Sendable {
        case account, syncOff, erase
    }

    @Test(arguments: Ending.allCases, [false, true]) @MainActor
    func `it ends with the account, with sync and with an erase`(ending: Ending, isFinished: Bool) async throws {
        try await Self.with("ends-\(ending)-\(isFinished)") { device, history in
            if !isFinished { history.hold("t1") }
            Self.coordinator.openSession()
            if isFinished { try await Self.waitUntilOver(device) } else { try await history.waitUntilHeld("t1") }
            try #require(Self.coordinator.currentSession?.isRequested == true)
            _ = history.takeRequests()

            switch ending {
            case .account:
                history.setAccount("user-b")
                _ = try await device.changeAccount(container: device.containerB, token: DataAreaSandbox.tokenB)
                #expect(Self.coordinator.currentSession?.isRequested != true)
                #expect(history.takeRequests() == Self.wholeRead, "what the other account has, from its beginning")
                history.setAccount("user-a")
                _ = try await device.changeAccount(container: device.sandbox.container, token: DataAreaSandbox.tokenA)
            case .syncOff:
                let local = try await device.setSync(false)
                try #require(local.kind == .local)
                #expect(history.takeRequests().isEmpty)
            case .erase:
                try await DataMaintenance.eraseAllData()
                await device.settle()
            }
            #expect(Self.coordinator.currentSession?.isRequested != true)
            await device.startAgain()
            #expect(Self.coordinator.currentSession?.isRequested != true)
            #expect(history.takeRequests().isEmpty)
            let area = try #require(FDConvDataArea.activeArea)
            if ending == .erase { #expect(Self.old(in: area, device).isEmpty) }
        }
    }

    @Test @MainActor
    func `with sync off it ends with the account, too, and the other one's history is not read`() async throws {
        try await Self.with("ends-local") { device, history in
            _ = try await device.setSync(false)
            // The app moved what is old into the data on this device.
            Self.coordinator.endSession()
            _ = history.takeRequests()
            history.hold("t1")
            Self.coordinator.openSession()
            try await history.waitUntilHeld("t1")
            #expect(history.takeRequests() == ["nil", "t1"])

            history.setAccount("user-b")
            _ = try await device.changeAccount(container: device.containerB, token: DataAreaSandbox.tokenB)
            try #require(FDConvDataArea.activeArea?.kind == .local)
            #expect(Self.coordinator.currentSession == nil)
            await device.startAgain()
            #expect(Self.coordinator.currentSession?.isRequested != true)
            #expect(history.takeRequests().isEmpty)
        }
    }

    /// The tap says at once that it runs.
    @Test @MainActor
    func `"Try Again" before the app hears of another account does not run for ever`() async throws {
        try await Self.with("ends-try-again") { device, history in
            _ = try await device.setSync(false)
            Self.coordinator.endSession()
            history.setOffline(true)
            Self.coordinator.openSession()
            try await Self.waitUntilOver(device)
            try #require(Self.coordinator.currentSession == .init(phase: .stopped, isRequested: true))
            _ = history.takeRequests()

            history.setOffline(false)
            history.setAccount("user-b")
            device.account.withLock { $0 = .init(container: device.containerB, token: DataAreaSandbox.tokenB) }
            Self.coordinator.prepareForRetry(isReimport: true)
            await Self.coordinator.retryFromFlow(isReimport: true)
            await device.settle()
            #expect(Self.coordinator.currentSession == nil)
            #expect(history.takeRequests().isEmpty)
            #expect(Self.coordinator.progress.value.phase == .stopped)
            #expect(Self.coordinator.uiSnapshot.value.progress.phase == .stopped)
        }
    }

    @Test @MainActor
    func `the page can be left when a newer version wrote the iCloud data of the account that came in between`() async throws {
        try await Self.with("ends-read-only") { device, history in
            let areaB = try await device.changeAccount(container: device.containerB, token: DataAreaSandbox.tokenB)
            try Data(#"{"version":99}"#.utf8).write(to: areaB.formatURL, options: .atomic)
            _ = try await device.changeAccount(container: device.sandbox.container, token: DataAreaSandbox.tokenA)
            Self.coordinator.endSession()
            history.hold("t1")
            Self.coordinator.openSession()
            try await history.waitUntilHeld("t1")

            let readOnly = try await device.changeAccount(container: device.containerB, token: DataAreaSandbox.tokenB)
            try #require(readOnly.access.isReadOnly)
            let page = MigrationProgressViewState.make(from: Self.coordinator.uiSnapshot.value)
            #expect(page.title == String(localized: "Update Paused"))
            #expect(page.actionBar.primaryAction == .tryAgain && page.actionBar.secondaryAction == .dismissLater)
            #expect(!Self.coordinator.progress.value.isMigrating)
        }
    }

    @Test @MainActor
    func `Reset and Delete iCloud Data ends it, and nothing makes the deleted folder again`() async throws {
        try await Self.with("ends-deleted") { device, history in
            let area = try #require(FDConvDataArea.activeArea)
            history.hold("t1")
            Self.coordinator.openSession()
            try await history.waitUntilHeld("t1")
            // The app came to the front in between: what stops now would go on at once.
            Self.coordinator.resumeSession()
            try await DataMaintenance.deleteICloudData(willReset: true)
            #expect(Self.coordinator.currentSession == nil)
            await device.settle()
            #expect(!F.exists(area.rootURL))
            #expect(history.takeRequests() == ["nil", "t1"])
        }
    }

    // MARK: What Is Still To Come

    @Test(arguments: [false, true]) @MainActor
    func `a first upgrade that could not read the old history is paused, and goes on after its page was closed`(fails: Bool) async throws {
        struct Broken: Error {}
        try await SyncedDevice.with("session-first-\(fails)", puller: History.first, oldDatabase: OldAppData.seed) { device in
            let history = try History.reset(chats: Self.chats)
            history.setOffline(true)
            if fails { Self.coordinator.itemFailureHook = { if $0.id == OldAppData.chatIds[0] { throw Broken() } } }
            _ = try await device.launch()
            try await Self.waitUntilOver(device)
            let paused = MigrationProgressViewState.make(from: Self.coordinator.uiSnapshot.value)
            #expect(paused.title == String(localized: "Update Paused"))
            #expect(paused.actionBar.primaryAction == .tryAgain && paused.actionBar.secondaryAction == .dismissLater)

            MigrationFlow(entry: .progress).finish()
            #expect(Self.coordinator.currentSession == .init(phase: .stopped, isRequested: false))
            Self.coordinator.itemFailureHook = nil
            history.setOffline(false)
            Self.coordinator.resumeSession()
            try await Self.waitUntilOver(device)
            #expect(history.takeRequests() == Self.wholeRead)
            let finished = MigrationProgressViewState.make(from: Self.coordinator.uiSnapshot.value)
            #expect(finished.title == String(localized: "All Moved") && finished.actionBar.primaryAction == .getStarted)

            MigrationFlow(entry: .progress).finish()
            #expect(Self.coordinator.currentSession == nil)
        }
    }

    enum NotMoved: CaseIterable, Sendable {
        case hereAndInICloud, onlyInICloud
    }

    /// The history was read to its end: that single chats could not be moved is no reason to say that it was skipped.
    @Test(arguments: NotMoved.allCases) @MainActor
    func `with a chat that cannot be moved the previous iCloud still says what it added, and the old data stays`(notMoved: NotMoved) async throws {
        struct Broken: Error {}
        try await SyncedDevice.with("session-not-moved-\(notMoved)", puller: History.first, oldDatabase: OldAppData.seed) { device in
            let history = try History.reset(chats: Self.chats)
            let id = notMoved == .onlyInICloud ? History.ids(1)[0] : OldAppData.chatIds[0]
            if notMoved == .hereAndInICloud { try history.add(title: "From the other device", id: id) }
            Self.coordinator.itemFailureHook = { if $0.id == id { throw Broken() } }
            _ = try await device.launch()
            try await Self.waitUntilOver(device)
            let rows: [MigrationStepItem] = switch notMoved {
            case .hereAndInICloud: [
                    MigrationStepItem(kind: .conversations, status: .warning(count: 1), result: "1 / 2"),
                    MigrationStepItem(kind: .legacyCloud, status: .completed, result: String(localized: "3 conversations added")),
                ]
            case .onlyInICloud: [
                    MigrationStepItem(kind: .conversations, status: .completed, result: "2"),
                    MigrationStepItem(kind: .legacyCloud, status: .warning(count: 1), result: "2 / 3"),
                ]
            }

            // From the fourth launch on it is not tried again by itself.
            for launch in 1 ... 5 {
                if launch > 1 {
                    let seen = Self.pages()
                    await device.startAgain { Self.coordinator.itemFailureHook = { if $0.id == id { throw Broken() } } }
                    try await Self.waitUntilOver(device)
                    #expect(!seen.all.contains { $0.historyStatus == .skippedOffline }, "launch \(launch)")
                }
                let page = MigrationProgressViewState.make(from: Self.coordinator.uiSnapshot.value)
                #expect(page.title == String(localized: "All Set"), "launch \(launch)")
                #expect(page.steps == [MigrationStepItem(kind: .smallFiles, status: .completed)] + rows, "launch \(launch)")
                #expect(page.actionBar.primaryAction == .retryFailedItems, "launch \(launch)")
                try await Self.expectNoDeletion(device)
            }
            try #require(Self.coordinator.failedItems.value.map(\.attempts) == [3])

            Self.coordinator.itemFailureHook = nil
            let seen = Self.pages()
            Self.coordinator.prepareForRetry(isReimport: false)
            _ = try await Self.coordinator.retryFailedItems()
            await device.settle()
            #expect(!seen.all.contains { $0.historyStatus == .skippedOffline })
            let page = MigrationProgressViewState.make(from: Self.coordinator.uiSnapshot.value)
            #expect(page.title == String(localized: "All Moved"))
            #expect(page.steps.map(\.status) == [.completed, .completed, .completed])
            #expect(page.steps.last?.result == String(localized: "3 conversations added"))
            #expect(try Self.canDelete(device))
        }
    }

    @Test @MainActor
    func `one that is still there as it was before counts as not moved, and a deleted one not at all`() async throws {
        struct Broken: Error {}
        try await Self.with("not-moved-again") { device, history in
            let id = OldAppData.chatIds[0]
            ConversationManager.shared.deleteConversation(identifier: OldAppData.chatIds[1])
            await DataAreaQueue.drainAllQueues()
            try history.add(title: "From the other device", id: id)
            Self.coordinator.itemFailureHook = { if $0.id == id { throw Broken() } }
            Self.coordinator.openSession()
            try await Self.waitUntilOver(device)
            try #require(Self.coordinator.failedItems.value.map(\.id) == [id])
            try #require(Self.coordinator.currentState?.deviceConversationCount == 1, "its file is there")
            let page = MigrationProgressViewState.make(from: Self.coordinator.uiSnapshot.value)
            #expect(page.steps[1] == MigrationStepItem(kind: .conversations, status: .warning(count: 1), result: "0 / 1"))
            #expect(page.steps[2] == MigrationStepItem(kind: .legacyCloud, status: .completed, result: String(localized: "3 conversations added")))
        }
    }

    /// `migration.json` as an earlier build left it: nothing says how many there are, and where the failed one is from.
    @Test @MainActor
    func `of what failed in an earlier build only the number is said`() async throws {
        struct Broken: Error {}
        try await SyncedDevice.with("session-failed-earlier", puller: History.first, oldDatabase: OldAppData.seed) { device in
            _ = try History.reset(chats: Self.chats)
            let id = OldAppData.chatIds[0]
            Self.coordinator.itemFailureHook = { if $0.id == id { throw Broken() } }
            let url = try await MigrationStateStore.fileURL(for: device.launch())
            try await Self.waitUntilOver(device)
            let key = MigrationState.failureKey(kind: .conversation, id: id)
            await device.startAgain {
                do {
                    var state = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
                    var failed = try #require(state["failedItems"] as? [String: [String: Any]])
                    failed[key] = failed[key]?.filter { ["kind", "id", "title", "attempts", "lastError", "lastAttemptMs"].contains($0.key) }
                    failed[key]?["attempts"] = 3
                    state["failedItems"] = failed
                    state = state.filter { !$0.key.hasSuffix("ConversationTotal") }
                    try JSONSerialization.data(withJSONObject: state).write(to: url)
                } catch { Issue.record(error) }
            }
            try await Self.waitUntilOver(device)
            try #require(Self.coordinator.failedItems.value.map(\.attempts) == [3])
            let page = MigrationProgressViewState.make(from: Self.coordinator.uiSnapshot.value)
            #expect(page.steps[1] == MigrationStepItem(kind: .conversations, status: .warning(count: 1)))
            #expect(page.steps[2].status == .completed)
        }
    }

    /// Closed right after that, nobody goes through this device before the page is shown again.
    @Test @MainActor
    func `a chat that fails when it is opened is one of this device`() async throws {
        struct Broken: Error {}
        let id = OldAppData.chatIds[0]
        try await SyncedDevice.with("session-opened", puller: History.first, oldDatabase: OldAppData.seed) { device in
            _ = try History.reset(chats: Self.chats)
            Self.coordinator.itemFailureHook = { if $0.id == id { throw Broken() } }
            Self.coordinator.pausesBeforePhase2ForTesting = true
            Self.coordinator.startAtLaunch()
            await Self.coordinator.waitForLaunchReady()
            await #expect(throws: Broken.self) { try await Self.coordinator.ensureConversationMigrated(id: id) }
            let area = try #require(FDConvDataArea.activeArea)
            let failed = MigrationStateStore.read(from: MigrationStateStore.fileURL(for: area)).failedItems
            #expect(failed.count == 1 && failed[MigrationState.failureKey(kind: .conversation, id: id)]?.isOnlyInLegacyHistory == false)
            Self.coordinator.resumePausedPhase2ForTesting()
            try await Self.waitUntilOver(device)
        }
    }

    enum Again: CaseIterable, Sendable {
        case tryAgain, migrateData, nextLaunch, networkIsBack
    }

    /// This device is gone through before iCloud is asked.
    @Test(arguments: Again.allCases) @MainActor
    func `after it was offline the previous iCloud is waiting, not skipped, until it is asked again`(again: Again) async throws {
        struct Broken: Error {}
        try await SyncedDevice.with("session-again-\(again)", puller: History.first, oldDatabase: OldAppData.seed) { device in
            let history = try History.reset(chats: Self.chats)
            history.setOffline(true)
            Self.coordinator.itemFailureHook = { if $0.id == OldAppData.chatIds[0] { throw Broken() } }
            _ = try await device.launch()
            try await Self.waitUntilOver(device)
            if again == .migrateData { Self.coordinator.openSession() }
            await device.settle()
            let paused = MigrationProgressViewState.make(from: Self.coordinator.uiSnapshot.value)
            try #require(paused.title == String(localized: "Update Paused") && paused.historyStatus == .skippedOffline)

            history.setOffline(false)
            Self.coordinator.itemFailureHook = nil
            let seen = Self.pages()
            switch again {
            case .tryAgain, .migrateData:
                Self.coordinator.prepareForRetry(isReimport: again == .migrateData)
                await Self.coordinator.retryFromFlow(isReimport: again == .migrateData)
            case .nextLaunch: await device.startAgain()
            case .networkIsBack: await Self.coordinator.resumeSession().value
            }
            try await Self.waitUntilOver(device)

            let moving = seen.all.filter { $0.title == String(localized: "Moving Your Data") }
            let asked = try #require(moving.firstIndex { if case .running = $0.historyStatus { true } else { false } })
            #expect(moving[..<asked].contains { if case .running = $0.steps[1].status { true } else { false } }, "this device was not gone through")
            #expect(moving[..<asked].allSatisfy { [.pending, nil].contains($0.historyStatus) })
            #expect(!moving.contains { $0.historyStatus == .skippedOffline })
            #expect(MigrationProgressViewState.make(from: Self.coordinator.uiSnapshot.value).title == String(localized: "All Moved"))
        }
    }

    /// Settings > Data. The status is given: there is no real iCloud here.
    @MainActor
    private struct DataPage {
        static let unread = String(localized: "Previous iCloud history has not been fully read. To continue, choose Migrate Data in Maintenance.")
        static let synced = String(localized: "Up to date with iCloud.")
        private let monitor = DataAreaSyncStatusMonitor.shared
        private let page = SettingController.SettingContent.DataControlController()

        init() async {
            // Its own count, a moment after the last change of the lists, would replace the status that is given.
            monitor.downloadingCountProvider = { 0 }
            monitor.downloadingConversationCountProvider = { 0 }
            page.loadViewIfNeeded()
            _ = await monitor.refreshNow()
        }

        var text: String { page.syncFooterView?.titleLabel.text ?? "" }

        func text(with status: DataAreaSyncStatus, _ transfer: DataAreaSyncTransfer = .idle) async -> String {
            monitor.status.send(status)
            monitor.transfer.send(transfer)
            await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
            return text
        }
    }

    @Test @MainActor
    func `the data page says that the old history was not read to its end, until it was`() async throws {
        try await SyncedDevice.with("session-data-page", puller: History.first, oldDatabase: OldAppData.seed) { device in
            let history = try History.reset(chats: Self.chats)
            history.setOffline(true)
            _ = try await device.launch()
            try await Self.waitUntilOver(device)
            let page = await DataPage()
            #expect(await page.text(with: .synced).hasPrefix(DataPage.unread))

            // Everything else is more important.
            let uploading = DataAreaSyncTransfer(uploadingConversations: 3, downloadingConversations: 0)
            let others: [(DataAreaSyncStatus, DataAreaSyncTransfer)] = [
                (.syncOff, .idle), (.notSignedIn, .idle), (.iCloudDriveDisabled, .idle), (.storageFull, .idle), (.downloading(count: 2), .idle),
                (.uploading(count: 2), .idle), (.synced, uploading),
            ]
            for (status, transfer) in others {
                let text = DataSyncFooterModel.footerText(migration: Self.coordinator.progress.value, status: status, transfer: transfer)
                #expect(await page.text(with: status, transfer) == text)
                #expect(!text.contains(DataPage.unread))
            }
            #expect(await page.text(with: .synced).hasPrefix(DataPage.unread))

            history.setOffline(false)
            history.hold("nil")
            Self.coordinator.resumeSession()
            try await history.waitUntilHeld("nil")
            #expect(await !page.text(with: .synced).contains(DataPage.unread), "it is being read")
            history.answer("nil")
            try await Self.waitUntilOver(device)
            #expect(page.text.hasPrefix(DataPage.synced))
        }
    }

    @Test @MainActor
    func `without old data the data page says nothing of the old history`() async throws {
        try await SyncedDevice.with("session-new-install", puller: History.first) { device in
            let history = try History.reset(chats: 0)
            history.setOffline(true)
            _ = try await device.launch()
            await device.settle()
            try #require(Self.coordinator.uiSnapshot.value.legacyCloudPullDeferred)
            #expect(await DataPage().text(with: .synced).hasPrefix(DataPage.synced))
        }
    }

    @Test @MainActor
    func `after everything was erased the data page says nothing of the old history, also at the next launch`() async throws {
        try await SyncedDevice.with("session-erased-offline", puller: History.first, oldDatabase: OldAppData.seed) { device in
            let history = try History.reset(chats: Self.chats)
            history.setOffline(true)
            _ = try await device.launch()
            try await Self.waitUntilOver(device)
            let page = await DataPage()
            try #require(await page.text(with: .synced).hasPrefix(DataPage.unread))

            // Of an earlier version: there is still an old database.
            try await device.eraseKeepingOldDatabase()
            try #require(AppEnvironment.current.legacyDatabase.hasLegacyDatabase)
            #expect(await page.text(with: .synced).hasPrefix(DataPage.synced))
            history.setOffline(false)
            await Self.coordinator.resumeSession().value
            #expect(await page.text(with: .synced).hasPrefix(DataPage.synced))
            for isOffline in [true, false] {
                history.setOffline(isOffline)
                await device.startAgain()
                #expect(await DataPage().text(with: .synced).hasPrefix(DataPage.synced))
            }
            #expect(history.takeRequests().isEmpty)
            let area = try #require(FDConvDataArea.activeArea)
            #expect(Self.old(in: area, device).isEmpty)
        }
    }

    @Test
    func `what the data page says of the old history names the rows it means, in every language`() throws {
        let expected: [(language: String, text: String)] = [
            ("en", "Previous iCloud history has not been fully read. To continue, choose Migrate Data in Maintenance."),
            ("zh-Hans", "旧版 iCloud 历史记录尚未读取完毕。如需继续，请在“维护选项”中选择“迁移数据”。"),
            ("zh-Hant", "舊版 iCloud 歷史記錄尚未讀取完畢。如需繼續，請在「維護選項」中選擇「遷移資料」。"),
            ("ja", "以前の iCloud 履歴の読み込みが完了していません。続けるには、「メンテナンス」で「データを移行」を選択してください。"),
            ("ko", "이전 iCloud 기록을 아직 모두 읽지 못했습니다. 계속하려면 ‘유지 관리’에서 ‘데이터 이전’을 선택하세요."),
            ("de", "Der frühere iCloud-Verlauf wurde noch nicht vollständig gelesen. Wähle unter „Wartung“ die Option „Daten migrieren“, um fortzufahren."),
            ("fr", "L’historique iCloud précédent n’a pas encore été entièrement lu. Pour continuer, choisissez « Migrer les données » dans Maintenance."),
            ("es", "El historial anterior de iCloud aún no se ha leído por completo. Para continuar, elige “Migrar datos” en Mantenimiento."),
        ]
        for (language, text) in expected {
            let path = try #require(Bundle(for: MainController.self).path(forResource: language, ofType: "lproj"))
            let bundle = try #require(Bundle(path: path))
            let key = "Previous iCloud history has not been fully read. To continue, choose Migrate Data in Maintenance."
            #expect(bundle.localizedString(forKey: key, value: nil, table: nil) == text)
            for row in ["Maintenance", "Migrate Data"] {
                #expect(text.contains(bundle.localizedString(forKey: row, value: nil, table: nil)), "\(language): \(row)")
            }
        }
    }

    @Test @MainActor
    func `Migrate Data takes over what the app could not finish, and Try Again brings back what is gone`() async throws {
        try await SyncedDevice.with("session-taken-over", puller: History.first, oldDatabase: OldAppData.seed) { device in
            let history = try History.reset(chats: Self.chats)
            history.setOffline(true)
            let area = try await device.launch()
            try await Self.waitUntilOver(device)
            let id = OldAppData.chatIds[0]
            try FileManager.default.removeItem(at: #require(FDConvStore.existingPackage(conversationId: id, root: area.conversationsURL)))

            Self.coordinator.openSession()
            await device.settle()
            #expect(Self.coordinator.currentSession == .init(phase: .stopped, isRequested: true))
            #expect(!Self.old(in: area, device).contains(id), "opening it starts nothing")

            await Self.coordinator.retryFromFlow(isReimport: true)
            try await Self.waitUntilOver(device)
            #expect(Self.old(in: area, device).contains(id))
            #expect(Self.coordinator.currentSession == .init(phase: .stopped, isRequested: true))
        }
    }

    @Test @MainActor
    func `tapped in a first upgrade before Continue was shown, it is the Continue`() async throws {
        try await SyncedDevice.with("session-before-continue", puller: History.first, oldDatabase: OldAppData.seed) { device in
            let history = try History.reset(chats: Self.chats)
            Self.coordinator.startAtLaunch(awaitUserConfirmationOnFirstUpgrade: true)
            try await ConvTest.waitUntil(timeout: .seconds(20)) { Self.coordinator.isAwaitingFirstUpgradeConfirmation }

            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
            let controller = MainController()
            controller.hasScheduledLaunchExperience = true
            controller.hasScheduledWelcome = true
            controller.launchMigrationPresentationDelay = 0.02
            controller.launchMigrationRetryInterval = 0.03
            window.rootViewController = controller
            window.makeKeyAndVisible()
            controller.view.layoutIfNeeded()
            let settings = UIViewController()
            controller.present(settings, animated: false)
            try await ConvTest.waitUntil(timeout: .seconds(20)) { settings.viewIfLoaded?.window != nil }
            let flow = try #require(MigrationFlow.present(from: settings, entry: .reimport))
            defer {
                flow.dismiss()
                controller.chatView.cancellables.removeAll()
                window.isHidden = true
                window.rootViewController = nil
            }

            controller.handleLaunchMigrationDecision(.intro)
            try await ConvTest.waitUntil(timeout: .seconds(20)) { !Self.coordinator.isAwaitingFirstUpgradeConfirmation }
            try await Self.waitUntilOver(device)
            #expect(history.takeRequests() == Self.wholeRead)
            #expect(Self.coordinator.currentSession?.phase == .finished)
        }
    }

    @Test @MainActor
    func `a record iCloud cannot deliver is left out after launches and taps, never because the app was opened again`() async throws {
        try await Self.with("undelivered") { device, history in
            history.failToDeliver(after: "t1")
            Self.coordinator.openSession()
            try await Self.waitUntilOver(device)
            let area = try #require(FDConvDataArea.activeArea)
            for _ in 1 ... 2 {
                Self.coordinator.appDidEnterBackground()
                _ = await Self.coordinator.advanceLegacyHistoryPullInBackground(for: area, timeout: 60)
                Self.coordinator.appWillEnterForeground()
                try await Self.waitUntilOver(device)
                Self.coordinator.resumeSession()
                try await Self.waitUntilOver(device)
            }
            #expect(history.takeRequests() == ["nil", "t1"] + Array(repeating: "t1", count: 6))
            #expect(Self.coordinator.currentSession?.phase == .stopped)

            await Self.coordinator.retryFromFlow(isReimport: true)
            try await Self.waitUntilOver(device)
            #expect(Self.coordinator.currentSession?.phase == .stopped)
            #expect(Self.coordinator.currentState?.legacyPullSkippedRecords == nil)

            // The tap, "Try Again" and this launch.
            await device.startAgain()
            try await Self.waitUntilOver(device)
            #expect(history.takeRequests() == ["t1", "t1", "t2"])
            #expect(Self.coordinator.currentSession?.phase == .finished)
            #expect(Self.coordinator.currentState?.legacyPullSkippedRecords == 1)
        }
    }

    enum Closed: CaseIterable, Sendable {
        case beforeTheLastConversation, beforeTheBatchesAreGone, beforeTheSessionIsFinished
        /// Merged by a run that did not look for what is gone.
        case beforeAnyoneLooked
    }

    @Test(arguments: Closed.allCases) @MainActor
    func `closed at the very end it reads nothing again, and what was deleted since stays deleted`(closed: Closed) async throws {
        try await Self.with("end-\(closed)") { device, history in
            let area = try #require(FDConvDataArea.activeArea)
            let stateURL = MigrationStateStore.fileURL(for: area)
            let sessionURL = MigrationSessionStore.fileURL(for: area)
            let batches = LegacyPullStage.folder(besideStateFile: stateURL)
            let files = [stateURL, sessionURL, batches]
            let kept = device.sandbox.folder.appendingPathComponent("BeforeTheLast", isDirectory: true)
            Self.coordinator.beforeItemHook = { _, _ in
                try? FileManager.default.removeItem(at: kept)
                try FileManager.default.createDirectory(at: kept, withIntermediateDirectories: true)
                // There are no batches yet while this device is moved.
                for file in files where F.exists(file) {
                    try FileManager.default.copyItem(at: file, to: kept.appendingPathComponent(file.lastPathComponent))
                }
            }
            Self.coordinator.openSession()
            try await Self.waitUntilOver(device)
            try #require(Self.coordinator.currentSession?.phase == .finished)
            try #require(history.takeRequests() == Self.wholeRead)
            try #require(!F.exists(batches))

            let deleted = [OldAppData.chatIds[0], History.ids(1)[0]]
            for file in files where closed == .beforeTheLastConversation || (closed == .beforeTheBatchesAreGone && file == batches) {
                try? FileManager.default.removeItem(at: file)
                try FileManager.default.copyItem(at: kept.appendingPathComponent(file.lastPathComponent), to: file)
            }
            if closed != .beforeTheLastConversation {
                var session = try #require(MigrationSessionStore.read(from: sessionURL))
                session.isFinished = false
                if closed == .beforeAnyoneLooked { session.lookedForLostConversations = nil }
                try MigrationSessionStore.save(session, to: sessionURL)
                for id in deleted {
                    try FileManager.default.removeItem(at: #require(FDConvStore.existingPackage(conversationId: id, root: area.conversationsURL)))
                }
            }

            await device.startAgain()
            try await Self.waitUntilOver(device)
            let reads: [Closed: [String]] = [.beforeTheLastConversation: ["t3"], .beforeAnyoneLooked: Self.wholeRead]
            #expect(history.takeRequests() == reads[closed] ?? [], "of a kept read only what is new since its last batch")
            #expect(Self.coordinator.currentSession == .init(phase: .finished, isRequested: true))
            #expect(!F.exists(batches))
            #expect(Self.old(in: area, device).filter(deleted.contains) == (reads[closed] == nil ? [] : deleted.sorted()))
        }
    }

    // MARK: In The Background

    @Test @MainActor
    func `the time in the background counts neither as idle nor for the whole read`() async throws {
        try await Self.with("suspended") { device, history in
            history.hold("t1")
            Self.coordinator.openSession()
            try await history.waitUntilHeld("t1")
            Self.coordinator.appDidEnterBackground()
            history.pass(40 * 60)
            Self.coordinator.appWillEnterForeground()
            history.answer("t1")
            try await Self.waitUntilOver(device)
            #expect(history.takeRequests() == Self.wholeRead)
            #expect(Self.coordinator.currentSession?.phase == .finished)
        }
    }

    @Test @MainActor
    func `control, a minute without an answer in the foreground still ends the read`() async throws {
        try await Self.with("idle") { device, history in
            history.hold("t1")
            Self.coordinator.openSession()
            try await history.waitUntilHeld("t1")
            history.pass(61)
            history.answer("t1")
            try await Self.waitUntilOver(device)
            #expect(history.takeRequests() == ["nil", "t1"])
            #expect(Self.coordinator.currentSession?.phase == .stopped)
        }
    }

    /// The connection is lost while the app is suspended. The read notices before or after the app is in the foreground again.
    @Test(arguments: [false, true]) @MainActor
    func `back in the foreground it goes on by itself, and reads only the batch again that was on its way`(noticedLate: Bool) async throws {
        try await Self.with("back-\(noticedLate)") { device, history in
            history.hold("t1")
            Self.coordinator.openSession()
            try await history.waitUntilHeld("t1")
            Self.coordinator.appDidEnterBackground()
            history.pass(5 * 60)
            if !noticedLate {
                history.answer("t1", fails: true)
                try await ConvTest.waitUntil(timeout: .seconds(20)) { Self.coordinator.currentSession?.phase == .stopped }
            }
            let seen = Self.progress()
            Self.coordinator.appWillEnterForeground()
            if noticedLate { history.answer("t1", fails: true) }
            try await Self.waitUntilOver(device)
            #expect(history.takeRequests() == ["nil", "t1", "t1", "t2"])
            #expect(Self.coordinator.currentSession?.phase == .finished)
            let area = try #require(FDConvDataArea.activeArea)
            #expect(Self.old(in: area, device).count == Self.chats + OldAppData.chatIds.count)
            let counts = seen.all.filter { $0.phase == .pullingLegacyCloud }.map(\.completed)
            #expect(counts.allSatisfy { $0 >= 1 }, "read so far: \(counts)")
        }
    }

    @Test @MainActor
    func `in and out of the background five times there is one read`() async throws {
        try await Self.with("in-and-out") { device, history in
            history.hold("t1")
            Self.coordinator.openSession()
            try await history.waitUntilHeld("t1")
            for _ in 1 ... 5 {
                Self.coordinator.appDidEnterBackground()
                history.pass(50)
                Self.coordinator.appWillEnterForeground()
            }
            history.answer("t1")
            try await Self.waitUntilOver(device)
            #expect(history.takeRequests() == Self.wholeRead)
            Self.coordinator.appDidEnterBackground()
            Self.coordinator.appWillEnterForeground()
            await device.settle()
            #expect(history.takeRequests().isEmpty)
        }
    }

    @Test @MainActor
    func `the launch, the foreground, the network and a background task at once make one read`() async throws {
        try await Self.with("all-at-once") { device, history in
            history.setOffline(true)
            Self.coordinator.openSession()
            try await Self.waitUntilOver(device)
            #expect(Self.coordinator.currentSession?.phase == .stopped)
            try #require(history.takeRequests().isEmpty)
            history.setOffline(false)

            let area = try #require(FDConvDataArea.activeArea)
            Self.coordinator.startAtLaunch()
            Self.coordinator.appWillEnterForeground()
            for _ in 1 ... 3 { Self.coordinator.resumeSession() }
            _ = await Self.coordinator.advanceLegacyHistoryPullInBackground(for: area, timeout: 60)
            Self.coordinator.appWillEnterForeground()
            try await Self.waitUntilOver(device)
            #expect(history.takeRequests() == Self.wholeRead)
            #expect(history.mostAtOnce == 1)
            #expect(Self.coordinator.currentSession == .init(phase: .finished, isRequested: true))
        }
    }

    @Test @MainActor
    func `a background task goes on with it, and still gives up when nothing comes`() async throws {
        try await Self.with("background-task") { device, history in
            history.setOffline(true)
            Self.coordinator.openSession()
            try await Self.waitUntilOver(device)
            Self.coordinator.appDidEnterBackground()
            history.setOffline(false)
            history.hold("t1")

            let area = try #require(FDConvDataArea.activeArea)
            let task = Task { await Self.coordinator.advanceLegacyHistoryPullInBackground(for: area, timeout: 60) }
            try await history.waitUntilHeld("t1")
            #expect(Self.coordinator.currentSession?.phase == .running)
            history.pass(61)
            history.answer("t1")
            #expect(await task.value == .deferred)
            #expect(history.takeRequests() == ["nil", "t1"])

            history.pass(3600)
            Self.coordinator.appWillEnterForeground()
            try await Self.waitUntilOver(device)
            #expect(history.takeRequests() == ["t1", "t2"])
            #expect(Self.coordinator.currentSession?.phase == .finished)
        }
    }

    @Test @MainActor
    func `closed while conversations are written it goes on with the next one`() async throws {
        struct Closed: Error {}
        let sandbox = try DataAreaSandbox("killed-writing")
        defer { sandbox.finish() }
        let area = try sandbox.setup(sandbox.environment(iCloud: true, syncEnabled: true)).area
        let history = try History.reset(chats: 4)
        let written = OSAllocatedUnfairLock(initialState: [String]())
        let shown = OSAllocatedUnfairLock(initialState: [MigrationProgress]())
        func migrate(closedAt index: Int?) async throws -> MigrationRunResult {
            try await DataAreaMigrationOrchestrator(
                legacyReader: LegacySQLiteReader(databaseDir: sandbox.folder.appendingPathComponent("None.db", isDirectory: true)),
                area: area, migrationStateURL: MigrationStateStore.fileURL(for: area), secretStore: SecretStore(backend: FakeKeychainBackend()),
                cloudPuller: history,
                onProgress: { update in shown.withLock { $0.append(update) } },
                onConversationMigrated: { id, _ in written.withLock { $0.append(id) } },
                beforeItem: { if $1 == index { throw Closed() } },
            ).run()
        }

        await #expect(throws: Closed.self) { _ = try await migrate(closedAt: 3) }
        #expect(written.withLock { $0.count } == 3)
        shown.withLock { $0 = [] }
        let result = try await migrate(closedAt: nil)
        #expect(history.takeRequests() == ["nil", "t1", "t2", "t3"])
        #expect(written.withLock { $0 }.sorted() == History.ids(4))
        #expect(result.conversationsMigrated == 1 && result.conversationsSkipped == 3)
        let counts = shown.withLock { $0 }.filter { $0.phase == .conversations }.map(\.completed)
        #expect(counts.first == 3 && counts.last == 4, "shown: \(counts)")
        #expect(FDConvStore.packages(root: area.conversationsURL).count == 4)
        #expect(result.state.legacyPullCompletedOnce)
    }

    @Test @MainActor
    func `what a new batch changes is written again, also when it was written before`() async throws {
        struct Closed: Error {}
        let sandbox = try DataAreaSandbox("written-changed")
        defer { sandbox.finish() }
        let area = try sandbox.setup(sandbox.environment(iCloud: true, syncEnabled: true)).area
        let history = try History.reset(chats: 2)
        let written = OSAllocatedUnfairLock(initialState: [String]())
        func migrate(closedAt index: Int?, force: Bool) async throws -> MigrationRunResult {
            try await DataAreaMigrationOrchestrator(
                legacyReader: LegacySQLiteReader(databaseDir: sandbox.folder.appendingPathComponent("None.db", isDirectory: true)),
                area: area, migrationStateURL: MigrationStateStore.fileURL(for: area), secretStore: SecretStore(backend: FakeKeychainBackend()),
                cloudPuller: history,
                onConversationMigrated: { id, _ in written.withLock { $0.append(id) } },
                beforeItem: { if $1 == index { throw Closed() } },
            ).run(configuration: .init(forceLegacyCloudPull: force))
        }

        await #expect(throws: Closed.self) { _ = try await migrate(closedAt: 1, force: false) }
        try #require(written.withLock { $0 }.count == 1)
        try history.add(title: "Another title", id: written.withLock { $0[0] })
        _ = try await migrate(closedAt: nil, force: true)
        #expect(written.withLock { $0 }.count == 3)
        let contents = try FDConvStore.packages(root: area.conversationsURL).map { try String(contentsOf: ConversationPackage.jsonlURL(package: $0), encoding: .utf8) }
        #expect(contents.count == 2 && contents.contains { $0.contains("Another title") })
    }

    // MARK: Conversations Opened Before Their Turn

    @Test(arguments: [false, true]) @MainActor
    func `what was opened before the migration begins is counted, also when that was all and the app was closed`(isAll: Bool) async throws {
        try await SyncedDevice.with("opened-before-\(isAll)", puller: History.first, oldDatabase: OldAppData.seed) { device in
            let chats = isAll ? 0 : Self.chats
            _ = try History.reset(chats: chats)
            Self.coordinator.startAtLaunch(awaitUserConfirmationOnFirstUpgrade: true)
            try await ConvTest.waitUntil(timeout: .seconds(20)) { Self.coordinator.isAwaitingFirstUpgradeConfirmation }
            for id in isAll ? OldAppData.chatIds : [OldAppData.chatIds[0]] { try await Self.open(id) }
            if isAll { await device.startAgain() } else { Self.coordinator.confirmFirstUpgradeMigration() }
            try await Self.waitUntilOver(device)
            // With nothing left to move after the app was closed, there is no session to show.
            if !isAll { #expect(Self.coordinator.currentSession == .init(phase: .finished, isRequested: false)) }
            #expect(Self.coordinator.uiSnapshot.value.updatedConversationCount == chats + OldAppData.chatIds.count)
        }
    }

    @Test(arguments: [false, true]) @MainActor
    func `one opened while the migration runs is counted once, also when the old history has it, too`(isInHistory: Bool) async throws {
        try await SyncedDevice.with("opened-during-\(isInHistory)", puller: History.first, oldDatabase: OldAppData.seed) { device in
            let history = try History.reset(chats: Self.chats)
            if isInHistory { try history.add(title: "From the other device", id: OldAppData.chatIds[0]) }
            Self.coordinator.pausesBeforePhase2ForTesting = true
            Self.coordinator.startAtLaunch()
            await Self.coordinator.waitForLaunchReady()
            try #require(Self.coordinator.currentSession == .init(phase: .running, isRequested: false))
            try await Self.open(OldAppData.chatIds[0])
            #expect(Self.coordinator.uiSnapshot.value.updatedConversationCount == 1)
            Self.coordinator.resumePausedPhase2ForTesting()
            try await Self.waitUntilOver(device)
            #expect(Self.coordinator.uiSnapshot.value.updatedConversationCount == Self.chats + OldAppData.chatIds.count)
        }
    }

    @Test @MainActor
    func `closed before the old history could be read, what that has, too, is not counted again`() async throws {
        try await SyncedDevice.with("counted-before", puller: History.first, oldDatabase: OldAppData.seed) { device in
            let history = try History.reset(chats: Self.chats)
            try history.add(title: "From the other device", id: OldAppData.chatIds[0])
            history.setOffline(true)
            _ = try await device.launch()
            try await Self.waitUntilOver(device)
            #expect(Self.coordinator.uiSnapshot.value.updatedConversationCount == OldAppData.chatIds.count)

            history.setOffline(false)
            await device.startAgain()
            try await Self.waitUntilOver(device)
            #expect(Self.coordinator.uiSnapshot.value.updatedConversationCount == Self.chats + OldAppData.chatIds.count)
        }
    }

    /// What is not here yet has something new in the old iCloud history.
    enum Awaited: CaseIterable, Sendable {
        case chat
        /// The marker of a chat that was deleted on another device.
        case deletion
        case model
    }

    @Test(arguments: Awaited.allCases) @MainActor
    func `Migrate Data that only waits for a download reads nothing again until it is here, and then goes on by itself`(awaited: Awaited) async throws {
        try await Self.with("waits-\(awaited)") { device, history in
            let area = try #require(FDConvDataArea.activeArea)
            let id = OldAppData.chatIds[0]
            let title = "From the other device"
            let arrive: () throws -> Void
            switch awaited {
            case .chat:
                let chat = try Evicted(id, device)
                await Self.notice(chat.package)
                arrive = chat.arrive
            case .deletion:
                let marker = ConversationDeletion.markerURL(root: area.conversationsURL, conversationId: id)
                let placeholder = try F.placeholder(for: marker)
                arrive = {
                    try FileManager.default.removeItem(at: placeholder)
                    try ConversationDeletion.markerData(deletedAt: ConversationTimestamp.milliseconds(of: Date())).write(to: marker)
                }
            case .model:
                let file = SmallFileKind.model.fileURL(in: area, id: OldAppData.modelId)
                let bytes = try Data(contentsOf: file)
                try FileManager.default.removeItem(at: file)
                let placeholder = try F.placeholder(for: file)
                arrive = {
                    try FileManager.default.removeItem(at: placeholder)
                    try bytes.write(to: file)
                }
            }
            if awaited == .model { try history.addModel(named: title) } else { try history.add(title: title, id: id) }

            Self.coordinator.openSession()
            try await Self.waitUntilOver(device)
            #expect(Self.coordinator.currentSession == .init(phase: .stopped, isRequested: true))
            let page = MigrationProgressViewState.make(from: Self.coordinator.uiSnapshot.value)
            #expect(page.title == String(localized: "Update Paused"))
            #expect(page.subtitle == String(localized: "Some conversations are still downloading from iCloud. The update continues automatically once they are here."))
            try await Self.expectNoDeletion(device)
            _ = history.takeRequests()

            for _ in 1 ... 2 {
                Self.coordinator.appDidEnterBackground()
                let outcome = await Self.coordinator.advanceLegacyHistoryPullInBackground(for: area, timeout: 5)
                #expect(outcome == .notNeeded)
                await Self.coordinator.appWillEnterForeground().value
                await Self.coordinator.resumeSession().value
                // Something else is new in the list.
                await Self.notice(FDConvStore.existingPackage(conversationId: OldAppData.chatIds[1], root: area.conversationsURL))
                await device.settle()
            }
            #expect(history.takeRequests().isEmpty)
            #expect(MigrationProgressViewState.make(from: Self.coordinator.uiSnapshot.value) == page)

            try arrive()
            switch awaited {
            case .chat: await Self.notice(FDConvStore.existingPackage(conversationId: id, root: area.conversationsURL))
            case .deletion: _ = await Task.detached { ConversationManager.shared.files.activeReconciler?.reconcileNow() }.value
            case .model: SmallFilesCoordinator.shared.handleFileProviderExternalChange()
            }
            try await ConvTest.waitUntil(timeout: .seconds(20)) { Self.coordinator.currentSession == .init(phase: .finished, isRequested: true) }
            await device.settle()
            switch awaited {
            case .chat: #expect(device.titlesInApp.contains(title))
            // Its package goes with iCloud, not with the migration.
            case .deletion: #expect(!ConversationManager.shared.usableConversations.contains { $0.id == id })
            case .model: #expect(ModelManager.shared.cloudModels.value.map(\.name).contains(title))
            }
            #expect(try Self.canDelete(device))
        }
    }

    @Test @MainActor
    func `of two chats that are not downloaded one is moved when the app comes to the front, not at once`() async throws {
        try await Self.with("one-of-two") { device, history in
            let titles = ["First from the other device", "Second from the other device"]
            let chats = try zip(OldAppData.chatIds, titles).map { id, title in
                let chat = try Evicted(id, device)
                try history.add(title: title, id: id)
                return chat
            }
            for chat in chats { await Self.notice(chat.package) }
            Self.coordinator.openSession()
            try await Self.waitUntilOver(device)
            _ = history.takeRequests()

            try chats[0].arrive()
            await Self.notice(chats[0].package)
            await device.settle()
            #expect(history.takeRequests().isEmpty)
            #expect(!device.titlesInApp.contains(titles[0]))

            await Self.coordinator.appWillEnterForeground().value
            try await Self.waitUntilOver(device)
            #expect(device.titlesInApp.contains(titles[0]))
            #expect(Self.coordinator.currentSession == .init(phase: .stopped, isRequested: true))
            try await Self.expectNoDeletion(device)
            _ = history.takeRequests()
            await Self.coordinator.appWillEnterForeground().value
            #expect(history.takeRequests().isEmpty)

            try chats[1].arrive()
            await Self.notice(chats[1].package)
            try await ConvTest.waitUntil(timeout: .seconds(20)) { Self.coordinator.currentSession?.phase == .finished }
            await device.settle()
            #expect(device.titlesInApp.contains(titles[1]))
            #expect(try Self.canDelete(device))
        }
    }

    @Test @MainActor
    func `what arrives while the app is in the background is moved once the app is back`() async throws {
        try await Self.with("arrives-in-background") { device, history in
            let chat = try Evicted(OldAppData.chatIds[0], device)
            await Self.notice(chat.package)
            try history.add(title: "From the other device", id: OldAppData.chatIds[0])
            Self.coordinator.openSession()
            try await Self.waitUntilOver(device)
            _ = history.takeRequests()

            Self.coordinator.appDidEnterBackground()
            try chat.arrive()
            await Self.notice(chat.package)
            await device.settle()
            #expect(history.takeRequests().isEmpty)
            #expect(Self.coordinator.currentSession == .init(phase: .stopped, isRequested: true))

            await Self.coordinator.appWillEnterForeground().value
            try await ConvTest.waitUntil(timeout: .seconds(20)) { Self.coordinator.currentSession?.phase == .finished }
            await device.settle()
            #expect(device.titlesInApp.contains("From the other device"))
        }
    }

    enum Arrival: CaseIterable, Sendable {
        case whileOpen, beforeTheNextLaunch
    }

    /// The second device of a person: what the first one converted is in iCloud, and not everything is downloaded yet.
    @Test(arguments: [false, true], Arrival.allCases) @MainActor
    func `a first upgrade that only waits for a chat to be downloaded is finished, and moves the chat once it is here`(isInOldDatabase: Bool, arrival: Arrival) async throws {
        try await Self.with("first-waits-\(isInOldDatabase)-\(arrival)") { device, history in
            let id = isInOldDatabase ? OldAppData.chatIds[0] : History.ids(1)[0]
            let chat = try Evicted(id, device)
            try history.add(title: "From the other device", id: id)
            let local = device.sandbox.directories.local
            await device.startAgain {
                try? FileManager.default.removeItem(at: local)
            }
            try await Self.waitUntilOver(device)
            #expect(!F.exists(chat.package), "nothing was written in its place")
            let page = MigrationProgressViewState.make(from: Self.coordinator.uiSnapshot.value)
            #expect(page.title == String(localized: "All Moved"))
            #expect(page.steps.map(\.status) == [.completed, .completed, .completed])
            #expect(page.actionBar.primaryAction == .getStarted)
            #expect(await DataPage().text(with: .synced).hasPrefix(DataPage.synced))
            try await Self.expectNoDeletion(device)
            _ = history.takeRequests()
            await Self.coordinator.appWillEnterForeground().value
            await device.settle()
            #expect(history.takeRequests().isEmpty)

            try chat.arrive()
            switch arrival {
            case .whileOpen: await Self.notice(chat.package)
            case .beforeTheNextLaunch: await device.startAgain()
            }
            try await ConvTest.waitUntil(timeout: .seconds(20)) { (try? Self.canDelete(device)) == true }
            await device.settle()
            #expect(device.titlesInApp.contains("From the other device"))
            #expect(Self.coordinator.currentSession?.phase != .stopped)
            #expect(MigrationProgressViewState.make(from: Self.coordinator.uiSnapshot.value).title == String(localized: "All Moved"))
        }
    }

    enum NotHere: CaseIterable, Sendable {
        case chat, chatChangedInHistory, model
    }

    private static let deviceDone = MigrationStepItem(
        kind: .conversations, status: .completed,
        result: String(format: String(localized: "Conversation Count (Migration Page)", defaultValue: "%lld"), OldAppData.chatIds.count),
    )

    /// Of what the first device converted, one thing is still only in iCloud.
    @MainActor
    private static func takeAway(_ notHere: NotHere, _ device: SyncedDevice, _ history: History) throws {
        guard notHere == .model else {
            _ = try Evicted(OldAppData.chatIds[0], device)
            if notHere == .chatChangedInHistory { try history.add(title: "From the other device", id: OldAppData.chatIds[0]) }
            return
        }
        let area = try #require(FDConvDataArea.activeArea)
        let file = SmallFileKind.model.fileURL(in: area, id: OldAppData.modelId)
        try FileManager.default.removeItem(at: file)
        _ = try F.placeholder(for: file)
    }

    @MainActor
    private static func page() -> MigrationProgressViewState { .make(from: coordinator.uiSnapshot.value) }

    @Test(arguments: NotHere.allCases) @MainActor
    func `this device stays done while the old history is read and moved, also when something of it is not downloaded`(notHere: NotHere) async throws {
        let explanation = String(localized: "Older conversations from your other devices are being added. How long this takes depends on your connection and how much history there is. Conversations on this device are ready, so you don't have to wait here.")
        let models = MigrationStepItem(kind: .smallFiles, status: .completed)
        try await Self.with("stays-done-\(notHere)") { device, history in
            try Self.takeAway(notHere, device, history)
            history.hold("t1")
            let local = device.sandbox.directories.local
            let launch = Task { await device.startAgain { try? FileManager.default.removeItem(at: local) } }
            try await history.waitUntilHeld("t1")
            await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
            let reading = Self.page()
            #expect(Array(reading.steps[..<2]) == [models, Self.deviceDone])
            #expect(reading.actionBar.primaryAction == .continueInBackground)
            #expect(reading.groups.last?.footer == explanation)
            #expect(try !Self.canDelete(device))

            let seen = Self.pages()
            history.answer("t1")
            _ = await launch.value
            try await Self.waitUntilOver(device)
            let moving = seen.all.filter { $0.title == String(localized: "Moving Your Data") }
            #expect(seen.all.allSatisfy { $0.steps[..<2] == [models, Self.deviceDone] })
            #expect(moving.allSatisfy { $0.actionBar.primaryAction == .continueInBackground && $0.actionBar.isPrimaryEnabled })
            #expect(moving.allSatisfy { $0.groups.last?.footer == explanation })
            // Only what the history has is counted, on its row.
            let count = notHere == .chatChangedInHistory ? Self.chats + 1 : Self.chats
            let counted = moving.compactMap(\.steps.last).filter { $0.fraction != nil }.map(\.status)
            #expect(counted.last == .running(detail: "\(count) / \(count)"))
            #expect(counted.allSatisfy { status in (0 ... count).contains { status == .running(detail: "\($0) / \(count)") } })
            #expect(MigrationProgressViewState.make(from: Self.coordinator.uiSnapshot.value).title == String(localized: "All Moved"))
            try await Self.expectNoDeletion(device)
        }
    }

    @Test(arguments: [NotHere.chat, .model]) @MainActor
    func `this device stays done when moving the old history stops, also when something of it is not downloaded`(notHere: NotHere) async throws {
        struct Broken: Error {}
        try await Self.with("stays-done-stopped-\(notHere)") { device, history in
            try Self.takeAway(notHere, device, history)
            let local = device.sandbox.directories.local
            await device.startAgain {
                try? FileManager.default.removeItem(at: local)
                Self.coordinator.beforeItemHook = { key, _ in if key.id == History.ids(1)[0] { throw Broken() } }
            }
            try await Self.waitUntilOver(device)
            let page = Self.page()
            #expect(page.title == String(localized: "Update Paused"))
            #expect(page.steps[0].status == .completed)
            #expect(page.steps[1] == Self.deviceDone)
            #expect(page.steps[2].status == .pending, "it was read, and not moved")
            #expect(page.actionBar.primaryAction == .tryAgain && page.actionBar.secondaryAction == .dismissLater)
            try await Self.expectNoDeletion(device)
        }
    }

    private static let oneOfTwo = MigrationStepItem(kind: .conversations, status: .warning(count: 1), result: "1 / 2")

    @Test @MainActor
    func `with one chat not downloaded and one failed this device says how many are there while the old history is read and moved`() async throws {
        struct Broken: Error {}
        try await Self.with("waits-and-fails") { device, history in
            try Self.takeAway(.chat, device, history)
            history.hold("t1")
            let local = device.sandbox.directories.local
            let launch = Task {
                await device.startAgain {
                    try? FileManager.default.removeItem(at: local)
                    Self.coordinator.itemFailureHook = { if $0.id == OldAppData.chatIds[1] { throw Broken() } }
                }
            }
            try await history.waitUntilHeld("t1")
            await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
            #expect(Self.page().steps[1] == Self.oneOfTwo)
            #expect(try !Self.canDelete(device))

            let seen = Self.pages()
            history.answer("t1")
            _ = await launch.value
            try await Self.waitUntilOver(device)
            #expect(seen.all.contains { $0.steps.last?.fraction != nil }, "it was not seen moving")
            #expect(seen.all.allSatisfy { $0.steps[1] == Self.oneOfTwo })
            #expect(Self.page().title == String(localized: "All Set"))
            try await Self.expectNoDeletion(device)
        }
    }

    @Test @MainActor
    func `a chat that only the old history has fails there, also when its run stops, and at the next launch`() async throws {
        struct Broken: Error {}
        try await Self.with("fails-in-history") { device, history in
            let ids = History.ids(2)
            @MainActor func fail() { Self.coordinator.itemFailureHook = { if $0.id == ids[0] { throw Broken() } } }
            let local = device.sandbox.directories.local
            await device.startAgain {
                try? FileManager.default.removeItem(at: local)
                fail()
                Self.coordinator.beforeItemHook = { key, _ in if key.id == ids[1] { throw Broken() } }
            }
            try await Self.waitUntilOver(device)
            try #require(Self.coordinator.failedItems.value.map(\.id) == [ids[0]])
            #expect(Self.page().title == String(localized: "Update Paused"))
            #expect(Self.page().steps[1] == Self.deviceDone)
            #expect(Self.page().steps[2].status == .pending)
            try await Self.expectNoDeletion(device)

            // It was read to its end: only who is signed in is asked again.
            history.hold("account")
            let launch = Task { await device.startAgain { fail() } }
            try await history.waitUntilHeld("account")
            #expect(try !Self.canDelete(device))
            let seen = Self.pages()
            history.answer("account")
            _ = await launch.value
            try await Self.waitUntilOver(device)
            let moving = seen.all.filter { if case .running = $0.historyStatus { true } else { false } }
            #expect(!moving.isEmpty)
            #expect(moving.allSatisfy { $0.steps[1] == Self.deviceDone })
            #expect(Self.page().steps[1] == Self.deviceDone)
            #expect(Self.page().steps[2] == MigrationStepItem(kind: .legacyCloud, status: .warning(count: 1), result: "2 / 3"))
            try await Self.expectNoDeletion(device)
        }
    }

    @Test(arguments: [NotHere.chat, .model]) @MainActor
    func `Retry with something not downloaded counts only what the old history has, on its row`(notHere: NotHere) async throws {
        struct Broken: Error {}
        try await Self.with("retry-waits-\(notHere)") { device, history in
            try Self.takeAway(notHere, device, history)
            let local = device.sandbox.directories.local
            await device.startAgain {
                try? FileManager.default.removeItem(at: local)
                Self.coordinator.itemFailureHook = { if $0.id == OldAppData.chatIds[1] { throw Broken() } }
            }
            try await Self.waitUntilOver(device)
            try #require(Self.page().steps[1] == Self.oneOfTwo && Self.page().actionBar.primaryAction == .retryFailedItems)
            try await Self.expectNoDeletion(device)

            Self.coordinator.itemFailureHook = nil
            let seen = Self.pages()
            Self.coordinator.prepareForRetry(isReimport: false)
            _ = try await Self.coordinator.retryFailedItems()
            await device.settle()
            let counted = seen.all.flatMap(\.steps).filter { $0.fraction != nil }
            #expect(counted.last?.status == .running(detail: "\(Self.chats) / \(Self.chats)"))
            #expect(counted.allSatisfy { item in
                item.kind == .legacyCloud && (0 ... Self.chats).contains { item.status == .running(detail: "\($0) / \(Self.chats)") }
            })
            #expect(Self.page().steps[1] == Self.deviceDone)
            try await Self.expectNoDeletion(device)
        }
    }

    /// A chat of it is out of automatic retries, and one of this device is still not downloaded.
    @Test @MainActor
    func `the numbers of this device are never those of the old history, also at a launch that does not ask for it`() async throws {
        struct Broken: Error {}
        try await Self.with("numbers-of-device") { device, history in
            try Self.takeAway(.chat, device, history)
            @MainActor func fail() { Self.coordinator.itemFailureHook = { if $0.id == History.ids(1)[0] { throw Broken() } } }
            let local = device.sandbox.directories.local
            for launch in 1 ... 3 {
                await device.startAgain {
                    if launch == 1 { try? FileManager.default.removeItem(at: local) }
                    fail()
                }
                try await Self.waitUntilOver(device)
            }
            try #require(Self.coordinator.failedItems.value.map(\.attempts) == [3])

            let (pulls, seen) = (history.pulls, Self.pages())
            await device.startAgain { fail() }
            try await Self.waitUntilOver(device)
            try #require(history.pulls == pulls)
            #expect(seen.all.contains { $0.steps[1].fraction != nil }, "this device was not gone through")
            let rows = seen.all.flatMap(\.steps).filter { $0.kind == .legacyCloud }
            #expect(rows.contains { $0.status == .running(detail: nil) })
            #expect(rows.allSatisfy { $0.fraction == nil })
            try await Self.expectNoDeletion(device)
        }
    }

    enum Waiting: CaseIterable, Sendable {
        case changedInHistory, unchanged, onlyInHistory
    }

    @Test(arguments: Waiting.allCases) @MainActor
    func `a first upgrade that only waits for a download never says that the old history is unread, also offline at the next launch`(waiting: Waiting) async throws {
        let id = waiting == .onlyInHistory ? History.ids(1)[0] : OldAppData.chatIds[0]
        try await Self.withFirstUpgrade("waits-offline-\(waiting)", waitingFor: id, hasNews: waiting == .changedInHistory) { device, history, chat in
            #expect(await DataPage().text(with: .synced).hasPrefix(DataPage.synced))
            history.setOffline(true)
            for _ in 1 ... 2 {
                await device.startAgain()
                try await Self.waitUntilOver(device)
                try #require(Self.coordinator.uiSnapshot.value.legacyCloudPullDeferred, "it was not asked for again")
                #expect(!Self.coordinator.uiSnapshot.value.isHistoryUnread)
                #expect(await DataPage().text(with: .synced).hasPrefix(DataPage.synced))
                try await Self.expectNoDeletion(device)
            }

            // Here, and still offline.
            try chat.arrive()
            await device.startAgain()
            try await Self.waitUntilOver(device)
            #expect(await DataPage().text(with: .synced).hasPrefix(DataPage.synced))
            #expect(try !Self.canDelete(device))

            history.setOffline(false)
            Self.coordinator.resumeSession()
            try await ConvTest.waitUntil(timeout: .seconds(20)) { (try? Self.canDelete(device)) == true }
            #expect(await DataPage().text(with: .synced).hasPrefix(DataPage.synced))
        }
    }

    enum Interruption: CaseIterable, Sendable {
        case offline, error
        /// The run is one of a background task, and offline.
        case offlineInBackground
    }

    @Test(arguments: Interruption.allCases, [false, true]) @MainActor
    func `what arrived goes on after its run was interrupted, when the app comes to the front and when the network is back`(interruption: Interruption, comesToFront: Bool) async throws {
        struct Broken: Error {}
        // A background task only reads the old history.
        let id = interruption == .offlineInBackground ? History.ids(1)[0] : OldAppData.chatIds[0]
        try await Self.withFirstUpgrade("interrupted-\(interruption)-\(comesToFront)", waitingFor: id) { device, history, chat in
            let errors = OSAllocatedUnfairLock(initialState: 0)
            if interruption == .error {
                Self.coordinator.beforeItemHook = { key, _ in
                    guard key.id == id else { return }
                    errors.withLock { $0 += 1 }
                    throw Broken()
                }
            } else {
                history.setOffline(true)
            }
            let attempts = { interruption == .error ? errors.withLock { $0 } : history.pulls }
            let goOn = { (comesToFront: Bool) in
                comesToFront ? Self.coordinator.appWillEnterForeground() : Self.coordinator.resumeSession()
            }
            let area = try #require(FDConvDataArea.activeArea)
            let before = attempts()
            if interruption == .offlineInBackground {
                Self.coordinator.appDidEnterBackground()
                try chat.arrive()
                await Self.notice(chat.package)
                #expect(await Self.coordinator.advanceLegacyHistoryPullInBackground(for: area, timeout: 5) == .deferred)
            } else {
                try chat.arrive()
                await Self.notice(chat.package)
                try await ConvTest.waitUntil(timeout: .seconds(20)) { attempts() > before }
            }
            try await Self.waitUntilOver(device)
            #expect(try !Self.canDelete(device))

            // Nothing is different by itself, and each event is one attempt.
            await Self.notice(FDConvStore.existingPackage(conversationId: OldAppData.chatIds[1], root: area.conversationsURL))
            await device.settle()
            #expect(attempts() == before + 1)
            await goOn(comesToFront || interruption == .offlineInBackground).value
            try await Self.waitUntilOver(device)
            #expect(attempts() == before + 2)
            #expect(Self.coordinator.currentSession == .init(phase: .stopped, isRequested: false))

            history.setOffline(false)
            Self.coordinator.beforeItemHook = nil
            let pulls = history.pulls
            for _ in 1 ... 3 { _ = goOn(comesToFront) }
            try await ConvTest.waitUntil(timeout: .seconds(20)) { (try? Self.canDelete(device)) == true }
            try await Self.waitUntilOver(device)
            #expect(device.titlesInApp.contains("From the other device"))
            #expect(Self.coordinator.currentSession?.phase == .finished)
            await goOn(comesToFront).value
            await device.settle()
            #expect(history.pulls == pulls + 1)
            #expect(history.mostAtOnce == 1)
        }
    }

    @Test @MainActor
    func `when the network is back before the run for what arrived gives up, that goes on right after`() async throws {
        try await Self.withFirstUpgrade("back-too-early", waitingFor: OldAppData.chatIds[0]) { device, history, chat in
            let before = history.pulls
            history.hold("account")
            try chat.arrive()
            await Self.notice(chat.package)
            try await history.waitUntilHeld("account")
            Self.coordinator.resumeSession()
            history.answer("account", fails: true)
            try await ConvTest.waitUntil(timeout: .seconds(20)) { (try? Self.canDelete(device)) == true }
            await device.settle()
            #expect(device.titlesInApp.contains("From the other device"))
            #expect(history.pulls == before + 2)
            #expect(history.mostAtOnce == 1)
        }
    }

    @Test @MainActor
    func `what could not be written is not forgotten when the chat is not downloaded at the next launch`() async throws {
        struct Broken: Error {}
        try await Self.with("failed-then-gone") { device, history in
            let id = OldAppData.chatIds[0]
            try history.add(title: "From the other device", id: id)
            Self.coordinator.itemFailureHook = { if $0.id == id { throw Broken() } }
            Self.coordinator.openSession()
            try await Self.waitUntilOver(device)
            try #require(Self.coordinator.failedItems.value.map(\.id) == [id])
            try #require(Self.coordinator.currentSession == .init(phase: .finished, isRequested: true))
            Self.coordinator.endSession()

            let chat = try Evicted(id, device)
            for _ in 1 ... 2 {
                await device.startAgain()
                #expect(Self.coordinator.failedItems.value.map(\.id) == [id])
                #expect(try !Self.canDelete(device))
            }

            try chat.arrive()
            await device.startAgain()
            #expect(device.titlesInApp.contains("From the other device"))
            #expect(Self.coordinator.failedItems.value.isEmpty)
            #expect(try Self.canDelete(device))
        }
    }

    @Test @MainActor
    func `while a chat with something new from the old history is not downloaded it is not over, and goes on once the chat is here`() async throws {
        try await Self.with("waits-for-download") { device, history in
            let chat = try Evicted(OldAppData.chatIds[0], device)
            try history.add(title: "From the other device", id: OldAppData.chatIds[0])
            Self.coordinator.openSession()
            try await Self.waitUntilOver(device)
            #expect(Self.coordinator.currentSession == .init(phase: .stopped, isRequested: true))
            let page = MigrationProgressViewState.make(from: Self.coordinator.uiSnapshot.value)
            #expect(page.title == String(localized: "Update Paused") && page.actionBar.primaryAction == .tryAgain)

            await device.startAgain()
            try await Self.waitUntilOver(device)
            #expect(Self.coordinator.currentSession == .init(phase: .stopped, isRequested: true))
            #expect(!F.exists(chat.package), "nothing was written in its place")

            try chat.arrive()
            await device.startAgain()
            try await Self.waitUntilOver(device)
            #expect(Self.coordinator.currentSession == .init(phase: .finished, isRequested: true))
            #expect(device.titlesInApp.contains("From the other device"))
        }
    }

    // MARK: Conversations Deleted Outside The App

    @Test @MainActor
    func `after the data folder was deleted only Migrate Data brings the conversations back, and only once`() async throws {
        try await Self.with("gone") { device, history in
            let all = (OldAppData.chatIds + History.ids(Self.chats)).sorted()
            try FileManager.default.removeItem(at: device.sandbox.container.appendingPathComponent("FlowDown", isDirectory: true))
            await device.startAgain()
            let area = try #require(FDConvDataArea.activeArea)
            Self.coordinator.appDidEnterBackground()
            _ = await Self.coordinator.advanceLegacyHistoryPullInBackground(for: area, timeout: 60)
            await Self.coordinator.appWillEnterForeground().value
            await device.settle()
            try await DataAreaSwitchCoordinator.shared.runSerializedOperation {
                try await Self.coordinator.moveOldDataBeforeDeletion()
            }
            await device.settle()
            #expect(Self.old(in: area, device).isEmpty)
            #expect(area.deletionMarkers().isEmpty)

            for isGone in [true, false] {
                _ = history.takeRequests()
                let seen = Self.progress()
                Self.coordinator.openSession()
                try await Self.waitUntilOver(device)
                #expect(Self.old(in: area, device) == all)
                let written = Self.counted(seen.all)
                if isGone {
                    #expect(written.map(\.first?.completed) == [0, 0], "shown: \(written)")
                    #expect(written.map(\.last?.completed) == [OldAppData.chatIds.count, Self.chats], "shown: \(written)")
                }
                #expect(area.deletionMarkers().isEmpty)
                Self.coordinator.endSession()
            }
        }
    }

    @Test @MainActor
    func `one from the old history that was deleted by hand is not opened empty, and Migrate Data brings it back whole`() async throws {
        try await Self.with("gone-opened") { device, _ in
            let id = History.ids(1)[0]
            func lines(in area: any DataArea) throws -> [ConversationLine] {
                try ConvArea.contents(#require(FDConvStore.existingPackage(conversationId: id, root: area.conversationsURL))).lines
            }
            let before = try lines(in: #require(FDConvDataArea.activeArea))
            try #require(!before.isEmpty)
            try FileManager.default.removeItem(at: device.sandbox.container.appendingPathComponent("FlowDown", isDirectory: true))
            await device.startAgain()
            let area = try #require(FDConvDataArea.activeArea)
            let error = try await DataAreaQueue.conversation(id).perform { () -> FDConvStore.StoreError? in
                let opening = FDConvSession.openOnQueue(
                    conversationId: id, creation: Date(), packageRelativePath: nil, storage: AppEnvironment.current.legacyDatabase, localModels: [:],
                )
                guard case let .unavailable(_, error) = opening else { return nil }
                return error as? FDConvStore.StoreError
            }
            #expect(error == .missingPackage(id))
            #expect(FDConvStore.existingPackage(conversationId: id, root: area.conversationsURL) == nil)

            Self.coordinator.openSession()
            try await Self.waitUntilOver(device)
            let after = try lines(in: area)
            #expect(after.map(\.id) == before.map(\.id))
        }
    }

    @Test @MainActor
    func `closed while it brings them back, the session goes on with the rest`() async throws {
        struct Closed: Error {}
        try await Self.with("gone-killed") { device, _ in
            try FileManager.default.removeItem(at: device.sandbox.container.appendingPathComponent("FlowDown", isDirectory: true))
            await device.startAgain()
            // The last one is only in the old database.
            Self.coordinator.beforeItemHook = { key, _ in if key.id == OldAppData.chatIds[0] { throw Closed() } }
            Self.coordinator.openSession()
            try await Self.waitUntilOver(device)
            let area = try #require(FDConvDataArea.activeArea)
            #expect(!Self.old(in: area, device).contains(OldAppData.chatIds[0]))

            await device.startAgain()
            try await Self.waitUntilOver(device)
            #expect(Self.old(in: area, device) == (OldAppData.chatIds + History.ids(Self.chats)).sorted())
            #expect(Self.coordinator.uiSnapshot.value.updatedConversationCount == Self.chats + OldAppData.chatIds.count)
        }
    }

    @Test @MainActor
    func `one with a deletion marker never comes back, and is not counted`() async throws {
        try await Self.with("marked") { device, _ in
            let area = try #require(FDConvDataArea.activeArea)
            let deleted = [OldAppData.chatIds[0], History.ids(1)[0]]
            for id in deleted {
                try FileManager.default.removeItem(at: #require(FDConvStore.existingPackage(conversationId: id, root: area.conversationsURL)))
                try ConversationDeletion.writeMarker(at: ConversationDeletion.markerURL(root: area.conversationsURL, conversationId: id), deletedAt: .max)
            }
            let seen = Self.progress()
            Self.coordinator.openSession()
            try await Self.waitUntilOver(device)
            let left = (OldAppData.chatIds + History.ids(Self.chats)).filter { !deleted.contains($0) }.sorted()
            #expect(Self.old(in: area, device) == left)
            let written = Self.counted(seen.all)
            for (updates, count) in zip(written, [OldAppData.chatIds.count - 1, Self.chats - 1]) {
                #expect(!updates.isEmpty && updates.allSatisfy { $0.total == count && $0.completed <= count }, "shown: \(updates)")
                #expect(updates.last?.completed == count)
            }
            #expect(Self.coordinator.uiSnapshot.value.updatedConversationCount == Self.chats - 1, "without the deleted one")
        }
    }

    @Test @MainActor
    func `one that is only not downloaded is not gone, and is not written again`() async throws {
        try await Self.with("evicted") { device, _ in
            let area = try #require(FDConvDataArea.activeArea)
            let packages = try [OldAppData.chatIds[0], History.ids(1)[0]].map {
                try #require(FDConvStore.existingPackage(conversationId: $0, root: area.conversationsURL))
            }
            // The person renamed the second one: nothing but its contents says whose it is.
            let renamed = packages[1].deletingLastPathComponent().appendingPathComponent("My trip.fdconv", isDirectory: true)
            for (package, name) in [(packages[0], packages[0]), (packages[1], renamed)] {
                try FileManager.default.removeItem(at: package)
                _ = try F.placeholder(for: name)
            }
            Self.coordinator.openSession()
            try await Self.waitUntilOver(device)
            #expect(packages.allSatisfy { !F.exists($0) })
            #expect(!F.exists(renamed))
            #expect(area.deletionMarkers().isEmpty)
        }
    }

    @Test @MainActor
    func `one that only iCloud has, with nothing of it on the disk, is not written again`() async throws {
        let originalScanner = ConversationManager.makePackageScanner
        defer { ConversationManager.makePackageScanner = originalScanner }
        try await Self.with("only-in-icloud") { device, _ in
            let area = try #require(FDConvDataArea.activeArea)
            let packages = try [OldAppData.chatIds[0], History.ids(1)[0]].map {
                try #require(FDConvStore.existingPackage(conversationId: $0, root: area.conversationsURL))
            }
            let iCloud = Listing()
            await device.startAgain {
                ConversationManager.makePackageScanner = { $0.kind == .iCloud ? iCloud : DataAreaPackageScanners.make(for: $0) }
                packages.forEach { try? FileManager.default.removeItem(at: $0) }
            }
            // iCloud has the first one, and knows nothing of the second.
            iCloud.arrive(DataAreaDiscovery(packages: [DataAreaPackageSnapshot(
                relativePath: packages[0].pathComponents.suffix(3).joined(separator: "/"), packageURL: packages[0],
                isDownloaded: false, jsonlSize: -1, jsonlMtimeMs: -1,
            )]))
            await device.settle()

            Self.coordinator.openSession()
            try await Self.waitUntilOver(device)
            #expect(Self.old(in: area, device) == (OldAppData.chatIds + History.ids(Self.chats)).filter { $0 != OldAppData.chatIds[0] }.sorted())
            #expect(area.deletionMarkers().isEmpty)
        }
    }

    @Test @MainActor
    func `what is deleted in Files while the old history cannot be read stays deleted`() async throws {
        try await Self.with("deleted-offline") { device, history in
            history.setOffline(true)
            Self.coordinator.openSession()
            try await Self.waitUntilOver(device)
            let area = try #require(FDConvDataArea.activeArea)
            let deleted = [OldAppData.chatIds[0], History.ids(1)[0]]
            for id in deleted {
                try FileManager.default.removeItem(at: #require(FDConvStore.existingPackage(conversationId: id, root: area.conversationsURL)))
            }
            @MainActor func areBack() -> [String] { Self.old(in: area, device).filter(deleted.contains) }

            await device.startAgain()
            try await Self.waitUntilOver(device)
            #expect(areBack().isEmpty, "after a launch")
            Self.coordinator.appDidEnterBackground()
            _ = await Self.coordinator.advanceLegacyHistoryPullInBackground(for: area, timeout: 60)
            #expect(areBack().isEmpty, "after a background task")
            Self.coordinator.appWillEnterForeground()
            try await Self.waitUntilOver(device)
            #expect(areBack().isEmpty, "after coming back")
            #expect(Self.coordinator.currentSession == .init(phase: .stopped, isRequested: true))

            history.setOffline(false)
            Self.coordinator.resumeSession()
            try await Self.waitUntilOver(device)
            #expect(Self.coordinator.currentSession == .init(phase: .finished, isRequested: true))
            #expect(areBack().isEmpty, "after the history was read")
            #expect(area.deletionMarkers().isEmpty)
        }
    }

    enum GoesOn: CaseIterable, Sendable {
        case comingBack, atALaunch, afterRetry, afterAnErrorAndRetry
    }

    @Test(arguments: GoesOn.allCases) @MainActor
    func `what is gone and only in the old iCloud history comes back, too, when its read was interrupted`(how: GoesOn) async throws {
        struct Broken: Error {}
        try await Self.with("gone-interrupted-\(how)") { device, history in
            try FileManager.default.removeItem(at: device.sandbox.container.appendingPathComponent("FlowDown", isDirectory: true))
            await device.startAgain()
            let area = try #require(FDConvDataArea.activeArea)
            if how == .afterAnErrorAndRetry {
                // It stops on this device, before the history is asked for.
                Self.coordinator.beforeItemHook = { _, _ in throw Broken() }
                Self.coordinator.openSession()
            } else {
                history.hold("t1")
                Self.coordinator.openSession()
                try await history.waitUntilHeld("t1")
                Self.coordinator.appDidEnterBackground()
                history.answer("t1", fails: true)
            }
            try await Self.waitUntilOver(device)
            #expect(Self.old(in: area, device) == (how == .afterAnErrorAndRetry ? [] : OldAppData.chatIds.sorted()))

            Self.coordinator.beforeItemHook = nil
            switch how {
            case .comingBack:
                break
            case .atALaunch:
                await device.startAgain()
            case .afterRetry, .afterAnErrorAndRetry:
                _ = try await Self.coordinator.retryFailedItems()
                await device.settle()
                #expect(Self.old(in: area, device) == OldAppData.chatIds.sorted())
                #expect(Self.coordinator.currentSession == .init(phase: .stopped, isRequested: true))
            }
            Self.coordinator.appWillEnterForeground()
            try await Self.waitUntilOver(device)
            #expect(history.takeRequests() == (how == .afterAnErrorAndRetry ? Self.wholeRead : ["nil", "t1", "t1", "t2"]))
            #expect(Self.old(in: area, device) == (OldAppData.chatIds + History.ids(Self.chats)).sorted())
            #expect(Self.coordinator.currentSession == .init(phase: .finished, isRequested: true))
        }
    }

    @Test @MainActor
    func `of the chats that are gone only those deleted before the tap come back by themselves`() async throws {
        try await Self.with("gone-before-and-after") { device, history in
            let area = try #require(FDConvDataArea.activeArea)
            func delete(_ id: String) throws {
                try FileManager.default.removeItem(at: #require(FDConvStore.existingPackage(conversationId: id, root: area.conversationsURL)))
            }
            let before = History.ids(1)[0], after = [OldAppData.chatIds[0], History.ids(2)[1]]
            try delete(before)
            history.setOffline(true)
            Self.coordinator.openSession()
            try await Self.waitUntilOver(device)
            #expect(Self.coordinator.currentSession == .init(phase: .stopped, isRequested: true))
            for id in after { try delete(id) }

            await device.startAgain()
            try await Self.waitUntilOver(device)
            history.setOffline(false)
            Self.coordinator.resumeSession()
            try await Self.waitUntilOver(device)
            #expect(Self.coordinator.currentSession == .init(phase: .finished, isRequested: true))
            #expect(Self.old(in: area, device) == (OldAppData.chatIds + History.ids(Self.chats)).filter { !after.contains($0) }.sorted())
            #expect(area.deletionMarkers().isEmpty)
        }
    }

    /// What is gone is only in the old data then: in the old database on this device, or in the old iCloud history.
    @Test @MainActor
    func `with sync turned off before it has looked for what is gone, that is there again before the old data can go`() async throws {
        struct Broken: Error {}
        try await Self.with("gone-sync-off") { device, _ in
            let area = try #require(FDConvDataArea.activeArea)
            let all = (OldAppData.chatIds + History.ids(Self.chats)).sorted()
            let onlyInHistory = History.ids(1)[0]
            for id in [OldAppData.chatIds[0], onlyInHistory] {
                try FileManager.default.removeItem(at: #require(FDConvStore.existingPackage(conversationId: id, root: area.conversationsURL)))
            }
            Self.coordinator.beforeItemHook = { _, _ in throw Broken() }
            Self.coordinator.openSession()
            try await Self.waitUntilOver(device)
            try #require(Self.coordinator.currentSession == .init(phase: .stopped, isRequested: true))
            Self.coordinator.beforeItemHook = nil

            let local = try await device.setSync(false)
            try #require(local.kind == .local)
            #expect(Self.old(in: local, device) == all.filter { $0 != onlyInHistory })
            try await DataAreaSwitchCoordinator.shared.runSerializedOperation {
                try await Self.coordinator.moveOldDataBeforeDeletion()
            }
            await device.settle()
            #expect(Self.old(in: local, device) == all)
        }
    }

    @Test(arguments: [false, true]) @MainActor
    func `with sync turned off an old history that was not read to its end is read on this device`(isOneDeleted: Bool) async throws {
        try await Self.with("unread-sync-off-\(isOneDeleted)") { device, history in
            let all = OldAppData.chatIds + History.ids(Self.chats + 1)
            try history.add(title: "From the other device", id: all[all.count - 1])
            history.setOffline(true)
            let state = device.sandbox.directories.local
            await device.startAgain { try? FileManager.default.removeItem(at: state) }
            try await Self.waitUntilOver(device)
            try #require(Self.coordinator.currentSession == .init(phase: .stopped, isRequested: false))
            let area = try #require(FDConvDataArea.activeArea)
            let deleted = isOneDeleted ? [OldAppData.chatIds[0]] : []
            for id in deleted {
                try FileManager.default.removeItem(at: #require(FDConvStore.existingPackage(conversationId: id, root: area.conversationsURL)))
            }
            history.setOffline(false)
            try #require(history.takeRequests().isEmpty)

            let local = try await device.setSync(false)
            try #require(local.kind == .local)
            #expect(history.takeRequests() == Self.wholeRead + ["t3"])
            #expect(Self.old(in: local, device) == all.filter { !deleted.contains($0) }.sorted())
            #expect(Self.coordinator.currentState?.hasUnreadLegacyHistory == false)
        }
    }

    /// Asks for the old history when the app does: `LegacyCloudKitPuller` leaves it out with sync off, unless the person asked for
    /// it, and where there is no iCloud, as on a simulator.
    private final class AsInTheApp: LegacyCloudKitPulling, Sendable {
        let hasICloud = OSAllocatedUnfairLock(initialState: true)

        func pull(sinceChangeToken _: Data?, force _: Bool, timeout _: TimeInterval) async -> LegacyCloudKitPullResult { .skipped }

        func pull(_ request: LegacyPullRequest) async -> LegacyCloudKitPullResult {
            guard request.force || SyncSettings.isSyncEnabled || LegacyPullStage.wasRequested(at: request.stageFolder),
                  hasICloud.withLock({ $0 })
            else { return .skipped }
            return await History.first.pull(request)
        }
    }

    enum NotRead: CaseIterable, Sendable {
        case syncTurnedOff, withoutICloud
    }

    @Test(arguments: NotRead.allCases) @MainActor
    func `an old history that was left out is not shown as read, and is read by itself later`(why: NotRead) async throws {
        let puller = AsInTheApp()
        try await SyncedDevice.with("session-left-out-\(why)", puller: puller, oldDatabase: OldAppData.seed) { device in
            let history = try History.reset(chats: Self.chats)
            if why == .syncTurnedOff { history.setOffline(true) } else { puller.hasICloud.withLock { $0 = false } }
            _ = try await device.launch()
            try await Self.waitUntilOver(device)
            if why == .syncTurnedOff {
                try #require(Self.coordinator.currentState?.hasUnreadLegacyHistory == true)
                try #require(Self.page().historyStatus == .skippedOffline)
                history.setOffline(false)
                let local = try await device.setSync(false)
                try #require(local.kind == .local)
                try await Self.waitUntilOver(device)
            }

            #expect(history.takeRequests().isEmpty)
            #expect(Self.coordinator.currentState?.pendingLegacyCloudPull == false, "nothing says any more that it is due")
            #expect(Self.coordinator.currentState?.legacyPullCompletedOnce == false)
            let page = Self.page()
            #expect(page.title == String(localized: "All Moved"))
            #expect(page.subtitle == String(localized: "The data on this device has been moved. Previous iCloud history has not been read. It will be read automatically after you sign in to iCloud and turn on iCloud Sync."))
            #expect(page.steps[1] == Self.deviceDone)
            #expect(page.steps.last == MigrationStepItem(kind: .legacyCloud, status: .pending, result: String(localized: "Not read")))
            #expect(page.actionBar.primaryAction == .getStarted)
            try await Self.expectNoDeletion(device)

            if why == .syncTurnedOff {
                await device.startAgain()
                try await Self.waitUntilOver(device)
                #expect(history.takeRequests().isEmpty)
                try await Self.expectNoDeletion(device)
                _ = try await device.setSync(true)
            } else {
                puller.hasICloud.withLock { $0 = true }
                await device.startAgain()
            }
            try await Self.waitUntilOver(device)
            #expect(history.takeRequests() == Self.wholeRead)
            let area = try #require(FDConvDataArea.activeArea)
            #expect(area.kind == .iCloud)
            #expect(Self.old(in: area, device) == (OldAppData.chatIds + History.ids(Self.chats)).sorted())
            #expect(Self.coordinator.currentState?.legacyPullCompletedOnce == true)
            #expect(Self.page().steps.last == MigrationStepItem(
                kind: .legacyCloud, status: .completed, result: String(localized: "3 conversations added"),
            ))
            #expect(Self.page().subtitle == String(localized: "Everything from the earlier version is now in this version."))
        }
    }

    @Test(arguments: [false, true]) @MainActor
    func `Retry brings back what failed, and nothing that was deleted in Files since`(isInHistory: Bool) async throws {
        struct Broken: Error {}
        try await Self.with("deleted-before-retry-\(isInHistory)") { device, _ in
            let area = try #require(FDConvDataArea.activeArea)
            func delete(_ id: String) throws {
                try FileManager.default.removeItem(at: #require(FDConvStore.existingPackage(conversationId: id, root: area.conversationsURL)))
            }
            let failed = isInHistory ? History.ids(2)[1] : OldAppData.chatIds[1]
            let deleted = [OldAppData.chatIds[0], History.ids(1)[0]]
            let left = (OldAppData.chatIds + History.ids(Self.chats)).filter { !deleted.contains($0) }.sorted()
            try delete(failed)
            Self.coordinator.itemFailureHook = { if $0.id == failed { throw Broken() } }
            Self.coordinator.openSession()
            try await Self.waitUntilOver(device)
            try #require(Self.coordinator.currentSession == .init(phase: .finished, isRequested: true))
            try #require(Self.coordinator.failedItems.value.map(\.id) == [failed])

            for id in deleted { try delete(id) }
            Self.coordinator.itemFailureHook = nil
            _ = try await Self.coordinator.retryFailedItems()
            await device.settle()
            #expect(Self.coordinator.failedItems.value.isEmpty)
            #expect(Self.old(in: area, device) == left, "after Retry")

            try await DataAreaSwitchCoordinator.shared.runSerializedOperation {
                try await Self.coordinator.moveOldDataBeforeDeletion()
            }
            await device.settle()
            #expect(Self.old(in: area, device) == left, "before the old data is deleted")
            #expect(area.deletionMarkers().isEmpty)
        }
    }

    @Test(arguments: [true, false]) @MainActor
    func `before iCloud has listed its packages nothing counts as gone, and the request waits for that`(listsInTime: Bool) async throws {
        let originalScanner = ConversationManager.makePackageScanner
        defer { ConversationManager.makePackageScanner = originalScanner }
        try await Self.with("late-listing-\(listsInTime)") { device, history in
            let area = try #require(FDConvDataArea.activeArea)
            let packages = try [OldAppData.chatIds[0], History.ids(1)[0]].map {
                try #require(FDConvStore.existingPackage(conversationId: $0, root: area.conversationsURL))
            }
            let iCloud = Listing()
            await device.startAgain {
                ConversationManager.makePackageScanner = { $0.kind == .iCloud ? iCloud : DataAreaPackageScanners.make(for: $0) }
                packages.forEach { try? FileManager.default.removeItem(at: $0) }
            }
            // iCloud has the first one, and knows nothing of the second.
            let listing = DataAreaDiscovery(packages: [DataAreaPackageSnapshot(
                relativePath: packages[0].pathComponents.suffix(3).joined(separator: "/"), packageURL: packages[0],
                isDownloaded: false, jsonlSize: -1, jsonlMtimeMs: -1,
            )])
            let all = OldAppData.chatIds + History.ids(Self.chats)
            if !listsInTime { Self.coordinator.firstListingTimeout = 0.2 }

            Self.coordinator.openSession()
            if listsInTime {
                // Long enough for one that does not wait.
                try? await ConvTest.waitUntil(timeout: .seconds(3)) { Self.coordinator.currentSession?.phase != .running }
            } else {
                try await Self.waitUntilOver(device)
                #expect(Self.old(in: area, device) == all.filter { ![OldAppData.chatIds[0], History.ids(1)[0]].contains($0) }.sorted())
                #expect(Self.coordinator.currentSession == .init(phase: .stopped, isRequested: true))
                #expect(MigrationProgressViewState.make(from: Self.coordinator.uiSnapshot.value).actionBar.primaryAction == .tryAgain)
            }
            iCloud.arrive(listing)
            if !listsInTime {
                await device.settle()
                Self.coordinator.resumeSession()
            }
            try await Self.waitUntilOver(device)
            #expect(Self.old(in: area, device) == all.filter { $0 != OldAppData.chatIds[0] }.sorted())
            #expect(Self.coordinator.currentSession == .init(phase: .finished, isRequested: true))
            #expect(history.takeRequests() == Self.wholeRead + (listsInTime ? [] : ["t3"]), "what was read is kept until then")
        }
    }

    // MARK: Delete Old Data Checks First

    @Test(arguments: [false, true]) @MainActor
    func `Delete Old Data says that it checks, until right before the first thing is deleted`(isMigrationPageOpen: Bool) async throws {
        try await Self.with("check-first") { device, history in
            if isMigrationPageOpen {
                Self.coordinator.openSession()
                try await Self.waitUntilOver(device)
            }
            try await Self.withDeletion(device) { settings, deleted in
                let run = OldDataDeletionRun.shared
                history.tellsCount()
                history.hold("t2")
                run.start(onOwnPage: true) { try await settings.performLegacyDataDeletion() }
                let first = try await Self.page(over: settings) { MigrationFlow.present(from: settings, entry: .deletion(.oldData)) }
                try await history.waitUntilHeld("t2")
                try await ConvTest.waitUntil { run.progress.value.itemsRead == 2 }
                let checking = [
                    String(localized: "Checking Old Data"),
                    Self.row(.check, String(format: String(localized: "%lld items read"), 2), "spinner"),
                    Self.row(.device, String(localized: "Waiting")), Self.row(.previousCloud, String(localized: "Waiting")),
                ]
                #expect(Self.shown(on: first) == checking)
                if !isMigrationPageOpen {
                    let line = SidebarSyncStatusModel.display(for: .init(migration: Self.coordinator.progress.value))
                    #expect(line?.text == String(localized: "Reading previous iCloud history"))
                }

                // Left meanwhile, and opened again with the line in the sidebar.
                #expect(first.actionBar.primaryButton.isEnabled && first.viewState?.actionBar.primaryAction == .continueInBackground)
                first.actionBar.primaryButton.sendActions(for: .touchUpInside)
                try await ConvTest.waitUntil(timeout: .seconds(5)) { settings.presentedViewController == nil }
                let sidebar = Sidebar()
                settings.view.addSubview(sidebar)
                let page = try await Self.page(over: settings) { sidebar.syncStatusView.onTap?(.showMigrationProgress) }
                sidebar.removeFromSuperview()
                #expect(Self.shown(on: page) == checking)
                #expect(deleted.all.isEmpty && F.exists(AppEnvironment.current.legacyDatabase.databaseLocation))

                deleted.look = { Self.shown(on: page) }
                history.answer("t2")
                try await ConvTest.waitUntil(timeout: .seconds(30)) { page.viewState?.actionBar == .deletionFinished }
                let (isRead, isDeleted) = (String(format: String(localized: "%lld items read"), 3), String(localized: "Deleted"))
                #expect(deleted.all == [
                    .init(what: "device", shown: [
                        String(localized: "Deleting Old Data"), Self.row(.check, isRead, "checkmark"),
                        Self.row(.device, "spinner"), Self.row(.previousCloud, String(localized: "Waiting")),
                    ]),
                    .init(what: "iCloud", shown: [
                        String(localized: "Deleting Old Data"), Self.row(.check, isRead, "checkmark"),
                        Self.row(.device, isDeleted, "checkmark"), Self.row(.previousCloud, "spinner"),
                    ]),
                ])
                #expect(Self.shown(on: page) == [
                    String(localized: "Old Data Deleted"), Self.row(.check, isRead, "checkmark"),
                    Self.row(.device, isDeleted, "checkmark"), Self.row(.previousCloud, isDeleted, "checkmark"),
                ])
            }
        }
    }

    @Test @MainActor
    func `the finished migration page says that it checks, and that it deletes only when it does`() async throws {
        try await Self.with("check-on-page") { device, history in
            Self.coordinator.openSession()
            try await Self.waitUntilOver(device)
            try await Self.withDeletion(device) { settings, deleted in
                let dependencies = try #require(settings.legacyCleanupDependencies)
                let page = MigrationProgressPage(flow: MigrationFlow(entry: .reimport), isReimport: true)
                page.canDeleteOldData = { $0.progress.phase == .completed }
                page.deleteOldData = { try await SettingController.SettingContent.MaintenanceController.deleteLegacyData(using: dependencies) }
                try await withAsyncWindow(size: CGSize(width: 390, height: 1200), root: page) { _, _ in
                    let look: @MainActor () -> [String] = {
                        page.view.layoutIfNeeded()
                        let row = IndexPath(row: 0, section: page.tableView.numberOfSections - 1)
                        return [(page.tableView.cellForRow(at: row) as? MigrationStepCell)?.nameLabel.text ?? "no row"]
                    }
                    #expect(look() == [String(localized: "Delete Old Data…")])
                    deleted.look = look
                    history.hold("t2")
                    let deletion = try #require(page.performDeletion())
                    try await history.waitUntilHeld("t2")
                    #expect(look() == [String(localized: "Checking…")])
                    #expect(page.currentViewState.actionBar.primaryAction == .continueInBackground)
                    #expect(deleted.all.isEmpty && F.exists(AppEnvironment.current.legacyDatabase.databaseLocation))

                    history.answer("t2")
                    await deletion.value
                    #expect(deleted.all == ["device", "iCloud"].map { .init(what: $0, shown: [String(localized: "Deleting…")]) })
                    #expect(look() == [String(localized: "Deleted")])
                }
            }
        }
    }

    @Test @MainActor
    func `closed while it checks nothing is deleted, not at the next launch either, until it is asked for again`() async throws {
        try await Self.with("check-killed") { device, history in
            try await Self.withDeletion(device) { settings, deleted in
                let run = OldDataDeletionRun.shared
                let start = { run.start(onOwnPage: true) { try await settings.performLegacyDataDeletion() } }
                history.hold("t2")
                let closed = try #require(start())
                try await history.waitUntilHeld("t2")
                // The app is closed now. Only what is on the disk at this moment is left of it.
                let files = FileManager.default
                let folder = device.sandbox.folder, left = files.temporaryDirectory.appendingPathComponent("left-\(UUID().uuidString)")
                try files.copyItem(at: folder, to: left)
                defer { try? files.removeItem(at: left) }
                history.answer("t2", fails: true)
                await closed.value
                run.forgetResult()

                var begun = 0
                let watching = run.phase.dropFirst().sink { _ in begun += 1 }
                await device.startAgain {
                    do {
                        for name in try files.contentsOfDirectory(atPath: folder.path) { try files.removeItem(at: folder.appendingPathComponent(name)) }
                        for name in try files.contentsOfDirectory(atPath: left.path) {
                            try files.copyItem(at: left.appendingPathComponent(name), to: folder.appendingPathComponent(name))
                        }
                    } catch { Issue.record(error) }
                }
                await device.settle()
                watching.cancel()
                #expect(begun == 0 && !MigrationFlow.showsRunningDeletion(from: settings))
                #expect(deleted.all.isEmpty && F.exists(AppEnvironment.current.legacyDatabase.databaseLocation))

                #expect(try Self.canDelete(device))
                await start()?.value
                #expect(!run.hasFailed)
                #expect(deleted.all.map(\.what) == ["device", "iCloud"])
            }
        }
    }

    @Test @MainActor
    func `when the check fails nothing is deleted, and it can be tried again`() async throws {
        try await Self.with("check-offline") { device, history in
            try await Self.withDeletion(device) { settings, deleted in
                let run = OldDataDeletionRun.shared
                history.setOffline(true)
                run.start(onOwnPage: true) { try await settings.performLegacyDataDeletion() }
                let page = try await Self.page(over: settings) { MigrationFlow.present(from: settings, entry: .deletion(.oldData)) }
                for _ in 1 ... 2 {
                    try await ConvTest.waitUntil(timeout: .seconds(30)) { page.viewState?.actionBar == .deletionFailed }
                    #expect(Self.shown(on: page) == [
                        String(localized: "Check Not Finished"), Self.row(.check, "warning"),
                        Self.row(.device, String(localized: "Waiting")), Self.row(.previousCloud, String(localized: "Waiting")),
                    ])
                    #expect(page.subtitleLabel.text == LegacyDataCleanupError.oldICloudNotRead.errorDescription)
                    #expect(deleted.all.isEmpty && F.exists(AppEnvironment.current.legacyDatabase.databaseLocation))
                    page.actionBar.primaryButton.sendActions(for: .touchUpInside)
                    #expect(run.isChecking && page.titleLabel.text == String(localized: "Checking Old Data"))
                }
                try await ConvTest.waitUntil(timeout: .seconds(30)) { page.viewState?.actionBar == .deletionFailed }
                history.setOffline(false)
                page.actionBar.primaryButton.sendActions(for: .touchUpInside)
                try await ConvTest.waitUntil(timeout: .seconds(30)) { page.viewState?.actionBar == .deletionFinished }
                #expect(deleted.all.map(\.what) == ["device", "iCloud"])
            }
        }
    }

    /// Why the check did not pass.
    enum Obstacle: CaseIterable, Sendable {
        case notDelivered, notMoved, keyNotStored

        var error: LegacyDataCleanupError {
            switch self {
            case .notDelivered: .oldICloudNotRead
            case .notMoved: .migrationNotFinished
            case .keyNotStored: .notChecked
            }
        }
    }

    @Test(arguments: Obstacle.allCases) @MainActor
    func `when the check does not pass nothing is deleted, and the page says why and what can be done`(_ obstacle: Obstacle) async throws {
        try await Self.with("check-\(obstacle)") { device, history in
            try await Self.withDeletion(device) { settings, deleted in
                let chat = OldAppData.chatIds[0]
                switch obstacle {
                case .notDelivered: history.failToDeliver(after: "t1")
                case .notMoved: Self.coordinator.itemFailureHook = { if $0.id == chat { throw CocoaError(.fileWriteUnknown) } }
                case .keyNotStored:
                    let area = try #require(FDConvDataArea.activeArea)
                    try LocalSecretFailures.recordFailure(kind: .model, id: "not-stored", in: LocalSecretFailures.fileURL(for: area))
                }
                defer { Self.coordinator.itemFailureHook = nil }
                let run = OldDataDeletionRun.shared
                run.start(onOwnPage: true) { try await settings.performLegacyDataDeletion() }
                let page = try await Self.page(over: settings) { MigrationFlow.present(from: settings, entry: .deletion(.oldData)) }
                try await ConvTest.waitUntil(timeout: .seconds(30)) { run.hasFailed }
                #expect(run.progress.value.step == .checking)
                #expect(deleted.all.isEmpty && F.exists(AppEnvironment.current.legacyDatabase.databaseLocation))
                #expect(Self.shown(on: page) == [
                    String(localized: "Check Not Finished"), Self.row(.check, "warning"),
                    Self.row(.device, String(localized: "Waiting")), Self.row(.previousCloud, String(localized: "Waiting")),
                ])
                #expect(page.subtitleLabel.text == obstacle.error.errorDescription)
                #expect(page.viewState?.actionBar == (obstacle == .notMoved ? .migrationNeeded : .deletionFailed))
                #expect(settings.deleteLegacyDataRow?.descriptionLabel.text == String(localized: "Not all old data has been deleted. Tap to try again."))
                guard obstacle == .notMoved else { return }

                // Trying again would find the same: the button opens the migration page, which moves it.
                Self.coordinator.itemFailureHook = nil
                page.actionBar.primaryButton.sendActions(for: .touchUpInside)
                try await ConvTest.waitUntil(timeout: .seconds(20)) {
                    (settings.presentedViewController as? UINavigationController)?.topViewController is MigrationProgressPage
                }
                try await Self.waitUntilOver(device)
                #expect(Self.coordinator.currentSession == .init(phase: .finished, isRequested: true))
                #expect(Self.coordinator.failedItems.value.isEmpty)
                #expect(try Self.canDelete(device) && deleted.all.isEmpty)
                #expect(!run.showsFailureOnOwnPage(), "the row asks whether to delete, and does not say again that something is left")
            }
        }
    }

    enum LeftBehind: CaseIterable, Sendable { case notDownloaded, failed }

    /// The page of an earlier migration was left with "Continue in Background" and never ended: that session is still there.
    @Test(arguments: LeftBehind.allCases) @MainActor
    func `after a check that did not pass, "Migrate Data" does not say that all is moved`(_ reason: LeftBehind) async throws {
        try await Self.with("check-then-migrate-\(reason)") { device, history in
            Self.coordinator.openSession()
            try await Self.waitUntilOver(device)
            try #require(Self.coordinator.currentSession == .init(phase: .finished, isRequested: true))
            let id = OldAppData.chatIds[0]
            try history.add(title: "From the other device", id: id)
            let evicted = reason == .notDownloaded ? try Evicted(id, device) : nil
            if reason == .failed { Self.coordinator.itemFailureHook = { if $0.id == id { throw CocoaError(.fileWriteUnknown) } } }
            defer { Self.coordinator.itemFailureHook = nil }

            try await Self.withDeletion(device) { settings, deleted in
                let run = OldDataDeletionRun.shared
                run.start(onOwnPage: true) { try await settings.performLegacyDataDeletion() }
                let page = try await Self.page(over: settings) { MigrationFlow.present(from: settings, entry: .deletion(.oldData)) }
                try await ConvTest.waitUntil(timeout: .seconds(30)) { run.hasFailed }
                try #require(page.viewState?.actionBar == .migrationNeeded)
                try #require(Self.coordinator.currentSession == .init(phase: .finished, isRequested: true))
                _ = history.takeRequests()

                if reason == .failed {
                    // Or with "Later" and the row.
                    page.handleAction(.dismissLater)
                    try await ConvTest.waitUntil(timeout: .seconds(20)) { settings.presentedViewController == nil }
                    MigrationFlow.present(from: settings, entry: .reimport)
                } else {
                    page.actionBar.primaryButton.sendActions(for: .touchUpInside)
                }
                try await ConvTest.waitUntil(timeout: .seconds(20)) {
                    (settings.presentedViewController as? UINavigationController)?.topViewController is MigrationProgressPage
                }
                #expect(!run.showsFailureOnOwnPage(), "out of date")
                try await Self.waitUntilOver(device)
                let shown = MigrationProgressViewState.make(from: Self.coordinator.uiSnapshot.value)
                #expect(shown.title != String(localized: "All Moved"))
                guard let evicted else {
                    // It is as it was, and offers to try the failed one again.
                    #expect(shown.actionBar.primaryAction == .retryFailedItems)
                    #expect(Self.coordinator.currentSession == .init(phase: .finished, isRequested: true) && history.takeRequests().isEmpty)
                    return
                }
                #expect(Self.coordinator.currentSession == .init(phase: .stopped, isRequested: true) && !history.takeRequests().isEmpty)

                try evicted.arrive()
                await Self.notice(evicted.package)
                try await ConvTest.waitUntil(timeout: .seconds(20)) { Self.coordinator.currentSession?.phase == .finished }
                await device.settle()
                #expect(MigrationProgressViewState.make(from: Self.coordinator.uiSnapshot.value).title == String(localized: "All Moved"))
                #expect(device.titlesInApp.contains("From the other device"))
                #expect(try Self.canDelete(device) && deleted.all.isEmpty)
            }
        }
    }

    enum AccountChange: CaseIterable, Sendable { case whileItIsChecked, whileTheDeviceIsEmptied }

    @Test(arguments: AccountChange.allCases) @MainActor
    func `the old iCloud data of an account that was not checked is not deleted`(_ change: AccountChange) async throws {
        try await Self.with("check-account-\(change)") { device, history in
            // With sync on the check itself stops when the account changes.
            _ = try await device.setSync(false)
            try #require(FDConvDataArea.activeArea?.kind == .local)
            try await Self.withDeletion(device) { settings, deleted in
                try #require(try Self.canDelete(device))
                let signIn = { @MainActor in device.account.withLock { $0 = .init(container: device.containerB, token: DataAreaSandbox.tokenB) } }
                switch change {
                case .whileItIsChecked: history.hold("t2")
                case .whileTheDeviceIsEmptied:
                    deleted.look = {
                        signIn()
                        return []
                    }
                }
                let run = OldDataDeletionRun.shared
                let deletion = run.start(onOwnPage: true) { try await settings.performLegacyDataDeletion() }
                if change == .whileItIsChecked {
                    try await history.waitUntilHeld("t2")
                    signIn()
                    history.answer("t2")
                }
                await deletion?.value
                guard case let .failed(error) = run.phase.value else {
                    Issue.record("not stopped")
                    return
                }
                #expect(error as? LegacyDataCleanupError == (change == .whileItIsChecked ? .notChecked : .cloudDeleteFailed))
                #expect(deleted.all.map(\.what) == (change == .whileItIsChecked ? [] : ["device"]))
            }
        }
    }

    @Test @MainActor
    func `the chat list shows what is new, renamed and deleted while the old data is checked`() async throws {
        try await Self.with("check-list") { device, history in
            try await Self.withDeletion(device) { settings, deleted in
                try await ArrivingConversationTests.withSidebar { view, _ in
                    try await SidebarBench.settle()
                    let there = SidebarBench.shown(in: view)
                    try #require(Set(there) == Set(OldAppData.chatIds + History.ids(Self.chats)))
                    history.hold("t2")
                    let deletion = OldDataDeletionRun.shared.start(onOwnPage: true) { try await settings.performLegacyDataDeletion() }
                    try await history.waitUntilHeld("t2")

                    let manager = ConversationManager.shared
                    let new = manager.createNewConversation { $0.update(\.title, to: "New") }.id
                    manager.editConversation(identifier: there[0]) { $0.update(\.title, to: "Renamed") }
                    manager.deleteConversation(identifier: there[1])
                    try await SidebarBench.settle()
                    #expect(Set(SidebarBench.shown(in: view)) == Set(there + [new]).subtracting([there[1]]))
                    #expect(SidebarBench.title(of: there[0], in: view) == "Renamed")
                    for id in SidebarBench.shown(in: view) { manager.deleteConversation(identifier: id) }
                    try await SidebarBench.settle()
                    #expect(SidebarBench.shown(in: view).isEmpty, "also the last one")
                    #expect(OldDataDeletionRun.shared.isChecking && deleted.all.isEmpty)

                    history.answer("t2")
                    await deletion?.value
                    try await SidebarBench.settle()
                    #expect(deleted.all.map(\.what) == ["device", "iCloud"])
                    #expect(SidebarBench.shown(in: view).isEmpty)
                }
            }
        }
    }

    // MARK: Delete Old Data After Erase All Data

    /// Whose old iCloud history it is with sync off, which leaves no deletion marker.
    enum Erased: CaseIterable, Sendable {
        /// This device never had 5.x.
        case withoutDatabase
        /// 5.x was used here by somebody else.
        case withDatabaseOfAnother
    }

    @Test(arguments: Erased.allCases) @MainActor
    func `what was erased with sync off does not come back when the old data is deleted`(_ erased: Erased) async throws {
        try await Self.withModelFromHistory("erased-\(erased)", erased) { device, history, local in
            try await DataMaintenance.eraseAllData()
            await device.settle()
            try #require(device.modelFiles(in: local).isEmpty && device.conversationIds(in: local).isEmpty)
            _ = history.takeRequests()
            // The ones in the iCloud Keychain are the other devices', too, and stay with sync off.
            let keys = device.idsInKeychain

            try await Self.withDeletion(device) { settings, deleted in
                let (_, asked) = await LegacyDataCleanup.confirmation(), run = OldDataDeletionRun.shared
                try #require(asked.isHistoryErased)
                await run.start(onOwnPage: true, asked: asked) { try await settings.performLegacyDataDeletion() }?.value
                #expect(!run.hasFailed)
                await device.settle()
                #expect(device.modelFiles(in: local).isEmpty && ModelManager.shared.cloudModels.value.isEmpty)
                #expect(device.conversationIds(in: local).isEmpty && device.titlesInApp.isEmpty)
                #expect(device.idsInKeychain == keys)
                #expect(history.takeRequests().isEmpty)
                #expect(deleted.all.map(\.what) == ["iCloud"], "the database of somebody else stays for them")
            }
        }
    }

    /// Nothing of that one was erased, and its old data exists nowhere else.
    @Test @MainActor
    func `the old history of an account that signed in after everything was erased is read before it is deleted`() async throws {
        try await Self.withModelFromHistory("erased-other", .withoutDatabase) { device, _, local in
            try await DataMaintenance.eraseAllData()
            await device.settle()
            let theirs = try History.reset(chats: 0), chat = History.ids(2)[1]
            Self.coordinator.clock = theirs.clock
            theirs.setAccount("user-c")
            try theirs.add(title: "Theirs", id: chat)
            try theirs.addModel(named: "Theirs")
            _ = try await device.changeAccount(container: device.containerB, token: DataAreaSandbox.tokenB)
            try #require(FDConvDataArea.activeArea?.kind == .local)
            try await Self.withDeletion(device) { settings, deleted in
                try await settings.performLegacyDataDeletion()
                await device.settle()
                #expect(ModelManager.shared.cloudModels.value.map(\.name) == ["Theirs"] && device.modelFiles(in: local).count == 1)
                #expect(Self.old(in: local, device) == [chat])
                #expect(deleted.all.map(\.what) == ["iCloud"])
            }
        }
    }

    /// With sync off, a chat and a model with a key came out of the old iCloud history with "Migrate Data".
    @MainActor
    private static func withModelFromHistory(
        _ label: String, _ erased: Erased, _ body: (SyncedDevice, History, any DataArea) async throws -> Void,
    ) async throws {
        let isOfAnother = erased == .withDatabaseOfAnother
        let seed: ((SQLiteTestSeeder) throws -> Void)? = isOfAnother ? { try OldAppData.seed($0) } : nil
        try await SyncedDevice.with("session-\(label)", puller: History.first, oldDatabase: seed) { device in
            if isOfAnother {
                let empty = try History.reset(chats: 0)
                let first = try await device.launch()
                try #require(first.kind == .iCloud)
                empty.setAccount("user-b")
                _ = try await device.changeAccount(container: device.containerB, token: DataAreaSandbox.tokenB)
            }
            let history = try History.reset(chats: 1)
            history.setAccount(isOfAnother ? "user-b" : "user-a")
            try history.addModel(named: "From the old history")
            if isOfAnother { _ = try await device.setSync(false) } else {
                SyncSettings.setSyncEnabled(false)
                _ = try await device.launch()
            }
            let local = try #require(FDConvDataArea.activeArea)
            try #require(local.kind == .local)
            coordinator.clock = history.clock
            coordinator.openSession()
            try await waitUntilOver(device)
            try #require(coordinator.currentSession == .init(phase: .finished, isRequested: true))
            try #require(old(in: local, device) == History.ids(1) && device.modelFiles(in: local).count == 1)
            coordinator.endSession()
            try await body(device, history, local)
        }
    }

    /// "Delete Old Data" in Settings, on this device only.
    @MainActor
    private static func withDeletion(
        _ device: SyncedDevice, _ body: (SettingController.SettingContent.MaintenanceController, Deleted) async throws -> Void,
    ) async throws {
        let (defaults, suite) = try StorageUnitTestSupport.makeDefaults("Deletion")
        defer {
            defaults.removePersistentDomain(forName: suite)
            OldDataDeletionRun.shared.phase.send(.none)
        }
        let folder = device.sandbox.folder, deleted = Deleted()
        let settings = SettingController.SettingContent.MaintenanceController()
        settings.legacyCleanupDependencies = LegacyDataCleanup.Dependencies(
            documentsDirectory: { folder },
            fileManager: deleted,
            closeLegacyReader: { AppEnvironment.current.legacyDatabase.close() },
            deleteCloudZone: { deleted.note("iCloud") },
            defaults: defaults,
        )
        try await withAsyncWindow(size: CGSize(width: 390, height: 844), root: settings) { _, _ in try await body(settings, deleted) }
    }

    /// Everything "Delete Old Data" deleted, each with what the page said right before it was gone.
    private final class Deleted: FileManager, @unchecked Sendable {
        struct Item: Equatable, Sendable {
            let what: String
            let shown: [String]
        }

        private let items = OSAllocatedUnfairLock(initialState: [Item]())
        @MainActor var look: () -> [String] = { [] }
        var all: [Item] { items.withLock { $0 } }

        func note(_ what: String) {
            let look: @Sendable () -> [String] = { MainActor.assumeIsolated { self.look() } }
            let shown = Thread.isMainThread ? look() : DispatchQueue.main.sync(execute: look)
            items.withLock { $0.append(Item(what: what, shown: shown)) }
        }

        override func removeItem(at url: URL) throws {
            note("device")
            try super.removeItem(at: url)
        }
    }

    @MainActor
    private static func page(over presenter: UIViewController, _ present: () -> Void) async throws -> DeletionPage {
        present()
        let page = try #require((presenter.presentedViewController as? UINavigationController)?.topViewController as? DeletionPage)
        try await ConvTest.waitUntil(timeout: .seconds(20)) { page.viewIfLoaded?.window != nil }
        return page
    }

    /// The title, then each row: its name, what stands beside it, and its symbol.
    @MainActor
    private static func shown(on page: DeletionPage) -> [String] {
        page.view.layoutIfNeeded()
        return [page.titleLabel.text ?? ""] + (0 ..< page.tableView.numberOfRows(inSection: 0)).map { index in
            guard let cell = page.tableView.cellForRow(at: IndexPath(row: index, section: 0)) as? MigrationStepCell else { return "no row" }
            let detail = cell.detailLabel.isHidden ? nil : cell.detailLabel.text
            let symbol = cell.icon.tintColor == .systemOrange ? "warning" : "checkmark"
            return [cell.nameLabel.text, detail, cell.spinner.isHidden ? nil : "spinner", cell.icon.isHidden ? nil : symbol]
                .compactMap(\.self).joined(separator: ", ")
        }
    }

    private static func row(_ kind: MigrationStepKind, _ others: String...) -> String {
        ([kind.localizedTitle] + others).joined(separator: ", ")
    }

    // MARK: Helpers

    /// What iCloud lists, when the test says so.
    private final class Listing: DataAreaPackageScanner {
        private let onUpdate = OSAllocatedUnfairLock<(@Sendable (DataAreaDiscovery) -> Void)?>(initialState: nil)

        func scan() -> DataAreaDiscovery { DataAreaDiscovery() }
        func start(onUpdate update: @escaping @Sendable (DataAreaDiscovery) -> Void, onDelta _: @escaping @Sendable (DataAreaDelta) -> Void) {
            onUpdate.withLock { $0 = update }
        }

        func triggerScan() {}
        func stop() { onUpdate.withLock { $0 = nil } }
        func arrive(_ discovery: DataAreaDiscovery) { onUpdate.withLock { $0 }?(discovery) }
    }

    /// A device that moved everything at its first launch, with `chats` chats in the old iCloud history besides those of
    /// `OldAppData`, and nothing open.
    @MainActor
    private static func with(_ label: String, _ body: (SyncedDevice, History) async throws -> Void) async throws {
        try await SyncedDevice.with("session-\(label)", puller: History.first, oldDatabase: OldAppData.seed) { device in
            let history = try History.reset(chats: chats)
            let area = try await device.launch()
            try #require(area.kind == .iCloud)
            try #require(old(in: area, device) == (OldAppData.chatIds + History.ids(chats)).sorted())
            try #require(history.takeRequests() == wholeRead)
            coordinator.endSession()
            coordinator.clock = history.clock
            try await body(device, history)
        }
    }

    /// The second device of a person at its first launch. `id` is still only in iCloud, and with `hasNews` the old iCloud history
    /// has something new for it. That upgrade is finished, and its page still open.
    @MainActor
    private static func withFirstUpgrade(
        _ label: String, waitingFor id: String, hasNews: Bool = true, _ body: (SyncedDevice, History, Evicted) async throws -> Void,
    ) async throws {
        try await with(label) { device, history in
            let chat = try Evicted(id, device)
            if hasNews { try history.add(title: "From the other device", id: id) }
            let local = device.sandbox.directories.local
            await device.startAgain { try? FileManager.default.removeItem(at: local) }
            try await waitUntilOver(device)
            try #require(coordinator.currentSession == .init(phase: .finished, isRequested: false))
            try await body(device, history, chat)
        }
    }

    @MainActor
    private static func old(in area: any DataArea, _ device: SyncedDevice) -> [String] {
        device.conversationIds(in: area).filter { (OldAppData.chatIds + History.ids(9)).contains($0) }
    }

    /// A chat that is only in iCloud until it arrives.
    @MainActor
    private struct Evicted {
        let package: URL
        private let placeholder: URL
        private let away: URL

        init(_ id: String, _ device: SyncedDevice) throws {
            let area = try #require(FDConvDataArea.activeArea)
            package = try #require(FDConvStore.existingPackage(conversationId: id, root: area.conversationsURL))
            away = device.sandbox.folder.appendingPathComponent("away-\(id).fdconv", isDirectory: true)
            try FileManager.default.moveItem(at: package, to: away)
            placeholder = try F.placeholder(for: package)
        }

        func arrive() throws {
            try FileManager.default.removeItem(at: placeholder)
            try FileManager.default.moveItem(at: away, to: package)
        }
    }

    /// What iCloud tells the app about a package that came or went, or that has something new.
    @MainActor
    private static func notice(_ package: URL?) async {
        guard let package, let reconciler = ConversationManager.shared.files.activeReconciler else {
            Issue.record("nothing to tell")
            return
        }
        await withCheckedContinuation { continuation in reconciler.reconcilePackage(at: package, completion: { continuation.resume() }) }
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
    }

    /// Whether "Delete Old Data" is offered, with settings of its own.
    @MainActor
    private static func canDelete(_: SyncedDevice) throws -> Bool {
        let (defaults, suite) = try StorageUnitTestSupport.makeDefaults("CanDelete")
        defer { defaults.removePersistentDomain(forName: suite) }
        return LegacyDataCleanup.canDelete(coordinator.uiSnapshot.value, persisted: .live, hasLegacyDatabase: true, defaults: defaults)
    }

    /// "Delete Old Data" in Settings, on the migration page, and when it is tapped all the same.
    @MainActor
    private static func expectNoDeletion(_ device: SyncedDevice, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let (defaults, suite) = try StorageUnitTestSupport.makeDefaults("NoDeletion")
        defer { defaults.removePersistentDomain(forName: suite) }
        let folder = device.sandbox.folder
        let zoneDeletions = OSAllocatedUnfairLock(initialState: 0)
        let settings = SettingController.SettingContent.MaintenanceController()
        settings.legacyCleanupDependencies = LegacyDataCleanup.Dependencies(
            documentsDirectory: { folder },
            fileManager: .default,
            closeLegacyReader: { AppEnvironment.current.legacyDatabase.close() },
            deleteCloudZone: { zoneDeletions.withLock { $0 += 1 } },
            defaults: defaults,
        )
        settings.loadViewIfNeeded()
        #expect(settings.deleteLegacyDataContainer?.isHidden == true, "in Settings", sourceLocation: sourceLocation)

        let page = MigrationProgressPage(flow: MigrationFlow(entry: .progress))
        page.canDeleteOldData = { LegacyDataCleanup.canDelete($0, persisted: .live, hasLegacyDatabase: true, defaults: defaults) }
        page.loadViewIfNeeded()
        #expect(page.currentViewState.deletion == .unavailable, "on the page", sourceLocation: sourceLocation)

        await #expect(throws: LegacyDataCleanupError.migrationNotFinished, "at the tap", sourceLocation: sourceLocation) {
            try await settings.performLegacyDataDeletion()
        }
        #expect(F.exists(AppEnvironment.current.legacyDatabase.databaseLocation), sourceLocation: sourceLocation)
        #expect(zoneDeletions.withLock { $0 } == 0, sourceLocation: sourceLocation)
    }

    /// As a chat does that is opened before it was moved.
    @MainActor
    private static func open(_ id: String) async throws {
        let outcome = try await coordinator.ensureConversationMigrated(id: id)
        if case .migrated = outcome {} else { Issue.record("\(outcome)") }
        // The page hears of it on the main thread.
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
    }

    /// Until nothing runs any more and the page says so.
    @MainActor
    private static func waitUntilOver(_ device: SyncedDevice) async throws {
        await device.settle()
        try await ConvTest.waitUntil(timeout: .seconds(20)) {
            [.completed, .stopped].contains(coordinator.uiSnapshot.value.progress.phase) && coordinator.currentSession?.phase != .running
        }
        await device.settle()
    }

    /// Everything the page is told from now on.
    @MainActor
    private static func progress() -> Seen<MigrationProgress> {
        let seen = Seen<MigrationProgress>()
        seen.watching = coordinator.progress.dropFirst().sink { update in seen.list.withLock { $0.append(update) } }
        return seen
    }

    /// Everything the page shows from now on.
    @MainActor
    private static func pages() -> Seen<MigrationProgressViewState> {
        let seen = Seen<MigrationProgressViewState>()
        seen.watching = coordinator.uiSnapshot.dropFirst().sink { snapshot in seen.list.withLock { $0.append(.make(from: snapshot)) } }
        return seen
    }

    private final class Seen<Value: Sendable>: @unchecked Sendable {
        let list = OSAllocatedUnfairLock(initialState: [Value]())
        var watching: AnyCancellable?
        var all: [Value] { list.withLock { $0 } }
    }

    private static func expectNeverBack(_ updates: [MigrationProgress], sourceLocation: SourceLocation = #_sourceLocation) {
        // This device first, then the old iCloud history and what it adds.
        let order: [MigrationProgress.Phase] = [.idle, .smallFiles, .conversations, .pullingLegacyCloud, .smallFiles, .conversations, .completed]
        var (place, before) = (0, MigrationProgress())
        for after in updates {
            let next = order[place...].firstIndex(of: after.phase) ?? -1
            #expect(next > place || (next == place && after.completed >= before.completed), "\(before) then \(after)", sourceLocation: sourceLocation)
            (place, before) = (max(next, place), after)
        }
    }

    /// The numbers of the conversations of this device, and those of the old iCloud history.
    private static func counted(_ updates: [MigrationProgress]) -> [[MigrationProgress]] {
        let reading = updates.firstIndex { $0.phase == .pullingLegacyCloud } ?? updates.endIndex
        return [updates[..<reading], updates[reading...]].map { $0.filter { $0.phase == .conversations && $0.total > 0 } }
    }

    /// The 5.x CloudKit zone of one person, one chat per batch; the token after batch `n` is `"t<n>"`. Never the real CloudKit.
    /// Gives up like the real one: after a minute without anything, by the clock of the pull.
    private final class History: LegacyZoneFetching, LegacyCloudKitPulling, @unchecked Sendable {
        private struct State {
            var batches: [LegacyFetchedBatch] = []
            var account = "user-a"
            var isOffline = false
            var requests: [String] = []
            var held: Set<String> = []
            var undelivered: Set<String> = []
            var waiting: [String: CheckedContinuation<Bool, Never>] = [:]
            var pulls = 0
            var running = 0
            var mostAtOnce = 0
            var time = Date(timeIntervalSince1970: 1_766_000_000)
            var clock: LegacyPullClock?
            var tellsCount = false
            var onRecordsRead: (@Sendable (Int) -> Void)?
        }

        /// `SyncedDevice` wants it before its body can make one.
        static let first = History()
        private let state = OSAllocatedUnfairLock(initialState: State())

        static func ids(_ count: Int) -> [String] { (0 ..< count).map { "d0d0d0d\($0 + 1)-0000-4000-8000-000000000000" } }

        static func reset(chats: Int) throws -> History {
            let batches = try ids(chats).enumerated().map { try batch(title: "Old history \($0 + 1)", id: $1, seconds: $0) }
            let clock = LegacyPullClock(date: { first.state.withLock { $0.time } })
            // What a failed test left waiting would keep the next one from starting anything.
            let left = first.state.withLock { s -> [CheckedContinuation<Bool, Never>] in
                defer { s = State(batches: batches, clock: clock) }
                return Array(s.waiting.values)
            }
            left.forEach { $0.resume(returning: false) }
            return first
        }

        private static func batch(title: String, id: String, seconds: Int) throws -> LegacyFetchedBatch {
            let conversation = Conversation(deviceId: "other-device")
            conversation.update(\.objectId, to: id)
            conversation.update(\.title, to: title)
            conversation.update(\.creation, to: OldAppData.date.addingTimeInterval(1000))
            conversation.update(\.modified, to: OldAppData.date.addingTimeInterval(1000 + Double(seconds)))
            return try LegacyFetchedBatch(records: [LegacyCloudKitTestRecord.serverRecord(for: conversation, tableName: Conversation.tableName).legacyFetched])
        }

        func add(title: String, id: String) throws {
            let batch = try Self.batch(title: title, id: id, seconds: 100)
            state.withLock { $0.batches.append(batch) }
        }

        /// The model of `OldAppData`, renamed on another device.
        func addModel(named name: String) throws {
            let model = OldAppData.model()
            model.update(\.name, to: name)
            model.markModified(OldAppData.date.addingTimeInterval(1100))
            let batch = try LegacyFetchedBatch(records: [LegacyCloudKitTestRecord.serverRecord(for: model, tableName: CloudModel.tableName).legacyFetched])
            state.withLock { $0.batches.append(batch) }
        }

        var clock: LegacyPullClock { state.withLock { $0.clock } ?? .shared }
        /// How often a run asked for the history, also without getting as far as a request.
        var pulls: Int { state.withLock { $0.pulls } }
        var mostAtOnce: Int { state.withLock { $0.mostAtOnce } }
        func pass(_ seconds: TimeInterval) { state.withLock { $0.time += seconds } }
        func setAccount(_ account: String) { state.withLock { $0.account = account } }
        func setOffline(_ isOffline: Bool) { state.withLock { $0.isOffline = isOffline } }
        /// Says after every batch how much is read, as the real one does.
        func tellsCount() { state.withLock { $0.tellsCount = true } }
        /// Of the batch after `token` iCloud only names its record.
        func failToDeliver(after token: String) { state.withLock { _ = $0.undelivered.insert(token) } }

        func takeRequests() -> [String] {
            state.withLock { s -> [String] in
                defer { s.requests = [] }
                return s.requests
            }
        }

        /// The next request for the batch after `token` waits for `answer`; `"account"` is the question who is signed in.
        func hold(_ token: String) { state.withLock { _ = $0.held.insert(token) } }

        @MainActor
        func waitUntilHeld(_ token: String) async throws {
            try await ConvTest.waitUntil(timeout: .seconds(20)) { state.withLock { $0.waiting[token] != nil } }
        }

        func answer(_ token: String, fails: Bool = false) {
            state.withLock { $0.waiting.removeValue(forKey: token) }?.resume(returning: !fails)
        }

        struct Offline: Error {}

        func prepare(timeout _: TimeInterval) async throws -> String {
            if state.withLock({ $0.held.remove("account") != nil }), await !isAnswered("account") { throw Offline() }
            return try state.withLock { s -> String in
                if s.isOffline { throw Offline() }
                return s.account
            }
        }

        private func isAnswered(_ name: String) async -> Bool {
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    state.withLock { $0.waiting[name] = continuation }
                    if Task.isCancelled { answer(name, fails: true) }
                }
            } onCancel: { answer(name, fails: true) }
        }

        func fetchBatch(zone _: String, token: Data?, policy: LegacyPullTimeoutPolicy, startedAt: Date) async -> LegacyZoneFetchOutcome {
            let name = token.map { String(decoding: $0, as: UTF8.self) } ?? "nil"
            let askedAt = clock.now
            let waits = state.withLock { s -> Bool in
                s.requests.append(name)
                return s.held.remove(name) != nil
            }
            if waits {
                guard await isAnswered(name) else { return .failed("The connection was lost.") }
                if policy.shouldGiveUp(startedAt: startedAt, lastActivity: askedAt, now: clock.now) { return .failed("Timed out waiting for iCloud.") }
            }
            let done = Int(name.dropFirst()) ?? 0
            state.withLock { $0.tellsCount && done < $0.batches.count ? $0.onRecordsRead : nil }?(done + 1)
            return state.withLock { s -> LegacyZoneFetchOutcome in
                guard done < s.batches.count else {
                    return .batch(LegacyFetchedBatch(), token: Data(name.utf8), moreComing: false, undelivered: [])
                }
                let isLost = s.undelivered.contains(name)
                return .batch(
                    isLost ? LegacyFetchedBatch() : s.batches[done], token: Data("t\(done + 1)".utf8), moreComing: done + 1 < s.batches.count,
                    undelivered: isLost ? ["lost:\(Message.tableName)"] : [],
                )
            }
        }

        func pull(sinceChangeToken _: Data?, force _: Bool, timeout _: TimeInterval) async -> LegacyCloudKitPullResult {
            .deferred("not used")
        }

        func pull(_ request: LegacyPullRequest) async -> LegacyCloudKitPullResult {
            state.withLock { s in
                s.pulls += 1
                s.running += 1
                s.mostAtOnce = max(s.mostAtOnce, s.running)
                s.onRecordsRead = request.onRecordsRead
            }
            defer { state.withLock { $0.running -= 1 } }
            return await LegacyPullRunner(
                zoneNames: ["FlowDownSync"],
                fetcher: self,
                policy: LegacyPullTimeoutPolicy(inactivityTimeout: request.timeout),
                stageFolder: request.stageFolder,
                force: request.force,
                completedAccounts: request.completedAccounts,
                onFetching: request.onFetching,
                countsIncompleteAttempt: request.countsIncompleteAttempt,
                clock: clock,
            ).run()
        }
    }
}

private extension MigrationProgressViewState {
    /// Of the row of the previous iCloud, if there is one.
    var historyStatus: MigrationStepStatus? { steps.first { $0.kind == .legacyCloud }?.status }
}
