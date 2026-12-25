import Combine
import ConfigurableKit
@preconcurrency @testable import FlowDown
import Foundation
@testable import Storage
import Testing
import UIKit

/// The page that shows how far a deletion is.
@Suite(.serialized, .globalAppState)
@MainActor
struct DeletionPageTests {
    typealias Progress = DataEraser.Progress

    private static func texts(in view: UIView) -> [String] {
        guard !view.isHidden else { return [] }
        return ((view as? UILabel)?.text.map { [$0] } ?? []) + view.subviews.flatMap(texts)
    }

    private static func views<T: UIView>(_: T.Type, in view: UIView, alsoHidden: Bool = false) -> [T] {
        guard alsoHidden || !view.isHidden else { return [] }
        return ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { views(T.self, in: $0, alsoHidden: alsoHidden) }
    }

    // MARK: Erase All Data

    @Test
    func `the page can be left once everything but the conversations is gone`() {
        let models = DeletionViewState.make(Progress(total: 40))
        #expect(models.actionBar == .deleting && !models.actionBar.isPrimaryEnabled && models.footer == nil)
        #expect(models.rows.map(\.status) == [.running(detail: nil), .pending])

        let running = DeletionViewState.make(Progress(step: .conversations, erased: 0, total: 40))
        #expect(running.actionBar == .deletingInBackground && running.actionBar.isPrimaryEnabled && running.footer != nil)
        #expect(running.rows.map(\.status) == [.completed, .running(detail: "0 / 40")])
        #expect(running.rows[1].fraction == 0)
        #expect(DeletionViewState.make(Progress(step: .conversations, erased: 10, total: 40)).rows[1].fraction == 0.25)
    }

    @Test
    func `it says where the data is deleted, and how many are left`() {
        #expect(DeletionViewState.make(Progress(isSynced: true)).subtitle != DeletionViewState.make(Progress()).subtitle)
        func failed(_ left: Int?) -> DeletionViewState { .make(Progress(step: .failed(left: left), erased: 40 - (left ?? 40), total: 40)) }
        #expect(failed(1).subtitle == String(localized: "1 conversation was not deleted. You can try again now."))
        #expect(failed(3).subtitle == String(format: String(localized: "%lld conversations were not deleted. You can try again now."), 3))
        #expect(failed(3).rows.map(\.result) == [String(localized: "Deleted"), "37 / 40"])
        #expect(failed(nil).subtitle == String(localized: "Some data was not deleted. You can try again now."))
        #expect([failed(1), failed(nil)].allSatisfy { $0.actionBar == .deletionFailed && $0.title == String(localized: "Deletion Not Finished") })
    }

    @Test
    func `every state has at most one spinner or bar`() async throws {
        let states: [Progress.Step] = [.models, .conversations, .finished, .failed(left: 2), .failed(left: nil)]
        try await Self.withProgress { progress in
            for step in states {
                progress.send(Progress(step: step, erased: 5, total: step == .models ? 0 : 7))
                let page = DeletionPage(flow: MigrationFlow(entry: .deletion(.everything)), kind: .everything)
                try await withAsyncWindow(size: CGSize(width: 390, height: 844), root: page) { _, _ in
                    page.view.layoutIfNeeded()
                    let moving = Self.views(UIActivityIndicatorView.self, in: page.tableView).count + Self.views(CapsuleProgressBar.self, in: page.tableView).count
                    #expect(moving == (step == .models || step == .conversations ? 1 : 0), "\(step)")
                    #expect(page.tableView.numberOfRows(inSection: 0) == 2)
                }
            }
        }
    }

    @Test
    func `the bar stays the same one while the number moves, and the text below it comes with the button`() async throws {
        try await Self.withProgress { progress in
            progress.send(Progress(total: 9))
            let page = DeletionPage(flow: MigrationFlow(entry: .deletion(.everything)), kind: .everything)
            try await withAsyncWindow(size: CGSize(width: 390, height: 844), root: page) { _, _ in
                let footer = String(localized: "You can leave this page while the deletion continues. New conversations you start now won't be deleted.")
                page.view.layoutIfNeeded()
                #expect(!Self.texts(in: page.tableView).contains(footer))
                progress.send(Progress(step: .conversations, total: 9))
                page.view.layoutIfNeeded()
                #expect(Self.texts(in: page.tableView).contains(footer))
                let bar = try #require(Self.views(CapsuleProgressBar.self, in: page.tableView).first)
                for erased in 1 ... 9 {
                    progress.send(Progress(step: .conversations, erased: erased, total: 9))
                    page.view.layoutIfNeeded()
                    #expect(Self.views(CapsuleProgressBar.self, in: page.tableView).first === bar)
                    #expect(Self.texts(in: page.tableView).contains("\(erased) / 9"))
                }
            }
        }
    }

    /// Everything the pages say is told to them here, not by what is erased.
    private static func withProgress(_ body: (CurrentValueSubject<Progress?, Never>) async throws -> Void) async throws {
        let progress = DataEraser.shared.progress
        defer { progress.send(nil) }
        try await body(progress)
    }

    @Test
    func `the row in Maintenance says while it goes on`() async throws {
        try await Self.withProgress { progress in
            let maintenance = SettingController.SettingContent.MaintenanceController()
            maintenance.loadViewIfNeeded()
            let row = try #require(maintenance.eraseAllDataRow)
            let explanation = row.descriptionLabel.text, running = String(localized: "Deleting…")
            #expect(explanation != running)
            for step in [Progress.Step.models, .conversations] {
                progress.send(Progress(step: step, total: 7))
                #expect(row.descriptionLabel.text == running)
            }
            for step in [Progress.Step.failed(left: 2), .finished] {
                progress.send(Progress(step: step, total: 7))
                #expect(row.descriptionLabel.text == explanation)
            }
        }
    }

    // MARK: On the Phone

    @Test
    func `it is closed while the rest is erased, opened again, and told that it is finished`() async throws {
        try await SyncedDevice.with("page-background", oldDatabase: OldAppData.seed) { device in
            let area = try await device.launch()
            for index in 0 ..< 10 { try DataAreaFixtures.package(id: DataAreaFixtures.newId(), entries: ["Old \(index)"], root: area.conversationsURL) }
            await device.startAgain()
            let presenter = UIViewController()
            try await withAsyncWindow(size: CGSize(width: 390, height: 844), root: presenter) { _, _ in
                let isHeld = DataAreaNotes<Bool>(), goOn = DispatchSemaphore(value: 0)
                DataAreaFiles.accessProbe = { _ in
                    guard let progress = DataEraser.shared.latest, progress.step == .conversations, progress.erased == 4, isHeld.all.isEmpty else { return }
                    isHeld.add(true)
                    _ = goOn.wait(timeout: .now() + 60)
                }
                defer {
                    DataAreaFiles.accessProbe = nil
                    goOn.signal()
                }
                #expect(!MigrationFlow.showsRunningDeletion(from: presenter))
                #expect(DataEraser.shared.start())
                #expect(!DataEraser.shared.start(), "one at a time")
                let first = try Self.page(over: presenter) { MigrationFlow.present(from: presenter, entry: .deletion(.everything)) }
                try await ConvTest.waitUntil(timeout: .seconds(30)) { !isHeld.all.isEmpty && first.viewState?.actionBar == .deletingInBackground }
                first.actionBar.primaryButton.sendActions(for: .touchUpInside)
                try await ConvTest.waitUntil(timeout: .seconds(5)) { presenter.presentedViewController == nil }
                #expect(DataEraser.shared.isRunning)

                // Nothing else begins: this page is shown instead.
                let second = try Self.page(over: presenter) { #expect(MigrationFlow.showsRunningDeletion(from: presenter)) }
                #expect(second.viewState?.rows[1].status == .running(detail: "4 / 12"))
                goOn.signal()
                try await ConvTest.waitUntil(timeout: .seconds(30)) { second.viewState?.actionBar == .deletionFinished }
                second.actionBar.primaryButton.sendActions(for: .touchUpInside)
                try await ConvTest.waitUntil(timeout: .seconds(5)) { presenter.presentedViewController == nil }
                #expect(DataEraser.shared.progress.value == nil)
                #expect(!MigrationFlow.showsRunningDeletion(from: presenter))
            }
        }
    }

    @Test
    func `while it goes on, no row and no switch in Settings begins anything else, also not for later`() async throws {
        try await SyncedDevice.with("page-others", oldDatabase: OldAppData.seed) { device in
            let area = try await device.launch()
            let maintenance = SettingController.SettingContent.MaintenanceController()
            let data = SettingController.SettingContent.DataControlController()
            try await withAsyncWindow(size: CGSize(width: 390, height: 844), root: maintenance) { window, _ in
                let isHeld = DataAreaNotes<Bool>(), goOn = DispatchSemaphore(value: 0)
                DataAreaFiles.accessProbe = { _ in
                    guard DataEraser.shared.latest?.step == .conversations, isHeld.all.isEmpty else { return }
                    isHeld.add(true)
                    _ = goOn.wait(timeout: .now() + 60)
                }
                defer {
                    DataAreaFiles.accessProbe = nil
                    goOn.signal()
                }
                DataEraser.shared.start()
                try await ConvTest.waitUntil(timeout: .seconds(30)) { !isHeld.all.isEmpty && DataEraser.shared.progress.value?.step == .conversations }

                @MainActor func expectPage(over presenter: UIViewController, _ how: String, _ tap: () async -> Void) async throws {
                    await tap()
                    let page = (presenter.presentedViewController as? UINavigationController)?.viewControllers.first as? DeletionPage
                    try #require(page != nil, "\(how)")
                    try await ConvTest.waitUntil(timeout: .seconds(5)) { page?.viewIfLoaded?.window != nil }
                    page?.actionBar.primaryButton.sendActions(for: .touchUpInside)
                    try await ConvTest.waitUntil(timeout: .seconds(5)) { presenter.presentedViewController == nil }
                }
                for title: String.LocalizationValue in ["Erase All Data", "Reset", "Migrate Data", "Delete Old Data"] {
                    let name = String(localized: title)
                    let row = try #require(Self.views(ConfigurableActionView.self, in: maintenance.view, alsoHidden: true).first { $0.titleLabel.text == name })
                    try await expectPage(over: maintenance, name) { await row.actionBlock(maintenance) }
                }
                window.rootViewController = data
                data.loadViewIfNeeded()
                let toggle = try #require(data.syncToggleRow)
                try #require(toggle.boolValue)
                try await expectPage(over: data, "iCloud Sync") {
                    toggle.switchView.isOn = false
                    toggle.valueChanged()
                }
                #expect(toggle.boolValue && toggle.switchView.isOn)

                goOn.signal()
                try await ConvTest.waitUntil(timeout: .seconds(30)) { DataEraser.shared.progress.value?.step == .finished }
                await device.settle()
                #expect(SyncSettings.isSyncEnabled && FDConvDataArea.activeArea?.identity == area.identity)
                #expect(!DataAreaSwitchCoordinator.shared.isTransitioning)
                #expect(DataAreaMigrationCoordinator.shared.uiSnapshot.value.progress.phase == .completed)
                #expect(!OldDataDeletionRun.shared.isRunning)
            }
        }
    }

    // MARK: Delete Old Data

    @Test
    func `old data is checked, deleted on this device, then in iCloud, and what failed is tried again`() async throws {
        let run = OldDataDeletionRun.shared
        defer { run.phase.send(.none) }
        let presenter = UIViewController()
        try await withAsyncWindow(size: CGSize(width: 390, height: 844), root: presenter) { _, _ in
            var tries = 0
            let (steps, next) = AsyncStream.makeStream(of: Void.self)
            var iterator = steps.makeAsyncIterator()
            run.start(onOwnPage: true) {
                tries += 1
                await iterator.next()
                run.progress.value.step = .device
                await iterator.next()
                run.progress.value.step = .cloud
                await iterator.next()
                if tries == 1 { throw LegacyDataCleanupError.cloudDeleteFailed }
            }
            let (checking, deleting) = (String(localized: "Checking Old Data"), String(localized: "Deleting Old Data"))
            #expect(run.isRunning && !run.isOnPage, "not on the migration page")
            // What "Migrate Data" and all the others open meanwhile.
            let page = try Self.page(over: presenter) { #expect(MigrationFlow.showsRunningDeletion(from: presenter)) }
            #expect(page.viewState?.rows.map(\.kind) == [.check, .device, .previousCloud])
            #expect(page.viewState?.rows.map(\.status) == [.running(detail: nil), .pending, .pending])
            #expect(page.titleLabel.text == checking)
            #expect(page.viewState?.actionBar == .deletingInBackground)
            for count in [1, 40] {
                run.progress.value.itemsRead = count
                #expect(page.viewState?.rows[0].status == .running(detail: MigrationProgressViewState.itemsRead(count)))
                #expect(page.titleLabel.text == checking)
            }
            next.yield()
            try await ConvTest.waitUntil { page.viewState?.rows.map(\.status) == [.completed, .running(detail: nil), .pending] }
            #expect(page.titleLabel.text == deleting)
            #expect(page.viewState?.rows[0].result == MigrationProgressViewState.itemsRead(40))
            #expect(page.viewState?.actionBar == .deletingInBackground)
            next.yield()
            try await ConvTest.waitUntil { page.viewState?.rows.map(\.status) == [.completed, .completed, .running(detail: nil)] }
            #expect(page.titleLabel.text == deleting)

            next.yield()
            try await ConvTest.waitUntil { page.viewState?.actionBar == .deletionFailed }
            #expect(page.titleLabel.text == String(localized: "Deletion Not Finished"))
            #expect(page.subtitleLabel.text == LegacyDataCleanupError.cloudDeleteFailed.errorDescription)
            #expect(page.viewState?.rows.map(\.status) == [.completed, .completed, .warning(count: 0)])
            #expect(run.hasFailed)

            page.actionBar.primaryButton.sendActions(for: .touchUpInside)
            #expect(page.titleLabel.text == checking, "everything once more")
            #expect(page.viewState?.rows.map(\.status) == [.running(detail: nil), .pending, .pending])
            for _ in 1 ... 3 { next.yield() }
            try await ConvTest.waitUntil { page.viewState?.actionBar == .deletionFinished }
            #expect(tries == 2 && !run.hasFailed)
            #expect(page.titleLabel.text == String(localized: "Old Data Deleted"))
            page.actionBar.primaryButton.sendActions(for: .touchUpInside)
            try await ConvTest.waitUntil(timeout: .seconds(5)) { presenter.presentedViewController == nil }
            if case .none = run.phase.value {} else { Issue.record("still told") }
        }
    }

    @Test
    func `the row in Maintenance says what "Delete Old Data" does`() async throws {
        let run = OldDataDeletionRun.shared
        defer { run.phase.send(.none) }
        let maintenance = SettingController.SettingContent.MaintenanceController()
        maintenance.loadViewIfNeeded()
        let row = try #require(maintenance.deleteLegacyDataRow)
        let (goesOn, goOn) = AsyncStream.makeStream(of: Void.self)
        let deletion = run.start(onOwnPage: true) { for await _ in goesOn {} }
        #expect(row.descriptionLabel.text == String(localized: "Checking…"))
        run.progress.value.itemsRead = 40
        #expect(row.descriptionLabel.text == String(localized: "Checking…"))
        for step in [OldDataDeletionRun.Progress.Step.device, .cloud] {
            run.progress.value.step = step
            #expect(row.descriptionLabel.text == String(localized: "Deleting…"))
        }
        goOn.finish()
        await deletion?.value
        #expect(![String(localized: "Checking…"), String(localized: "Deleting…")].contains(row.descriptionLabel.text))
    }

    @Test
    func `one that a migration page began stays on that page`() async {
        let run = OldDataDeletionRun.shared
        defer { run.phase.send(.none) }
        let deletion = run.start {}
        #expect(run.isRunning && run.isOnPage && !run.hasOwnPage)
        await deletion?.value
    }

    @Test
    func `the row opens the page that says why the last one failed, not the question whether to delete`() async throws {
        let run = OldDataDeletionRun.shared
        defer { run.forgetResult() }
        let maintenance = SettingController.SettingContent.MaintenanceController()
        try await withAsyncWindow(size: CGSize(width: 390, height: 844), root: maintenance) { _, _ in
            let row = try #require(maintenance.deleteLegacyDataRow)
            // Also one of a migration page that was closed.
            for hasOwnPage in [true, false] {
                await run.start(onOwnPage: hasOwnPage) { throw LegacyDataCleanupError.oldICloudNotRead }?.value
                try #require(run.hasFailed)
                await row.actionBlock(maintenance)
                let page = try #require((maintenance.presentedViewController as? UINavigationController)?.viewControllers.first as? DeletionPage)
                try await ConvTest.waitUntil(timeout: .seconds(5)) { page.viewIfLoaded?.window != nil }
                #expect(page.subtitleLabel.text == LegacyDataCleanupError.oldICloudNotRead.errorDescription)
                #expect(page.viewState?.actionBar == .deletionFailed)
                // "Try Again" goes on there.
                page.actionBar.primaryButton.sendActions(for: .touchUpInside)
                #expect(run.isRunning && run.hasOwnPage)
                try await ConvTest.waitUntil(timeout: .seconds(5)) { !run.isRunning }
                await withCheckedContinuation { continuation in page.dismiss(animated: false) { continuation.resume() } }
                run.forgetResult()
            }
        }
    }

    @Test
    func `a deletion that iCloud never answers ends in time`() async throws {
        let start = ContinuousClock.now, isOver = DataAreaNotes<Bool>()
        await #expect(throws: LegacyDataCleanupError.cloudDeleteFailed) {
            try await LegacyCloudKitZoneDeleter.answer(within: 0.2) {
                // Does not care about being cancelled.
                await withCheckedContinuation { continuation in
                    DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
                        isOver.add(true)
                        continuation.resume()
                    }
                }
            }
        }
        #expect(isOver.all.isEmpty && ContinuousClock.now - start < .seconds(2))
        #expect(try await LegacyCloudKitZoneDeleter.answer(within: 60) { 7 } == 7)
        await #expect(throws: LegacyDataCleanupError.iCloudUnavailable) {
            try await LegacyCloudKitZoneDeleter.answer(within: 60) { throw LegacyDataCleanupError.iCloudUnavailable }
        }
    }

    // MARK: Reset and Delete iCloud Data

    @Test(arguments: [false, true])
    func `a reset that was closed says what is left at the next launch, once, and goes on when the person wants it`(isICloudDeleted: Bool) async throws {
        try await Self.withClosedReset("page", isICloudDeleted: isICloudDeleted) { device, area, isEnded in
            let run = ICloudResetRun.shared
            // Another device goes on meanwhile.
            let new = DataAreaFixtures.newId(), newKey = ModelSecret(token: "new-key")
            try DataAreaFixtures.package(id: new, entries: ["Made since"], root: area.conversationsURL)
            try device.secretStore.writeModelSecret(newKey, for: "new-model")

            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
            @MainActor func launch() async throws -> (controller: MainController, shown: [MigrationFlow.Entry]) {
                run.findClosed()
                let controller = MainController()
                (controller.hasScheduledLaunchExperience, controller.launchMigrationPresentationDelay) = (true, 0.02)
                var shown: [MigrationFlow.Entry] = []
                controller.launchMigrationPresenter = { presenter, entry in
                    shown.append(entry)
                    return MigrationFlow.present(from: presenter, entry: entry) != nil
                }
                window.rootViewController = controller
                window.makeKeyAndVisible()
                controller.view.layoutIfNeeded()
                controller.hasScheduledWelcome = !run.wasClosed
                controller.handleLaunchMigrationDecision(.notNeeded)
                try await Task.sleep(for: .milliseconds(400))
                return (controller, shown)
            }
            let (controller, shown) = try await launch()
            defer {
                controller.chatView.cancellables.removeAll()
                window.isHidden = true
                window.rootViewController = nil
            }
            #expect(shown == [.deletion(.reset)])
            let page = try #require((controller.presentedViewController as? UINavigationController)?.viewControllers.first as? DeletionPage)
            #expect(page.viewState?.title == String(localized: "Reset Not Finished"))
            #expect(page.viewState?.rows.map(\.status) == (isICloudDeleted ? [.completed, .warning(count: 0)] : [.warning(count: 0), .pending]))
            #expect(page.viewState?.actionBar == .deletionFailed)
            #expect(isEnded.all.isEmpty, "nothing is deleted by itself")

            // "Later": it is not said again. Its file is put back for "Try Again".
            let file = DataMaintenance.unfinishedResetURL, note = try Data(contentsOf: file)
            page.handleAction(.dismissLater)
            #expect(!DataAreaFixtures.exists(file) && !run.wasClosed)
            try await ConvTest.waitUntil(timeout: .seconds(5)) { controller.presentedViewController == nil }
            controller.chatView.cancellables.removeAll()
            let (next, shownNext) = try await launch()
            #expect(shownNext.isEmpty)
            next.chatView.cancellables.removeAll()

            try note.write(to: file)
            let (last, _) = try await launch()
            defer { last.chatView.cancellables.removeAll() }
            let lastPage = try #require((last.presentedViewController as? UINavigationController)?.viewControllers.first as? DeletionPage)
            lastPage.handleAction(.tryAgain)
            try await ConvTest.waitUntil(timeout: .seconds(30)) { !isEnded.all.isEmpty }
            #expect(!DataAreaFixtures.exists(device.sandbox.directories.localData))
            #expect(!DataAreaFixtures.exists(file), "gone last")
            #expect(DataAreaFixtures.exists(area.rootURL) == isICloudDeleted, "not a second time")
            #expect((FDConvStore.existingPackage(conversationId: new, root: area.conversationsURL) != nil) == isICloudDeleted)
            #expect((device.secretStore.readModelSecret(for: "new-model") == newKey) == isICloudDeleted)
            // Nor does the old iCloud history bring back what was deleted.
            let oldData = try OldDatabaseRecordStore.read(from: device.sandbox.directories.local.appendingPathComponent(OldDatabaseRecordStore.fileName))
            #expect(oldData?.pulledHistories?.keys.contains("area:\(area.identity)") == true)
            await withCheckedContinuation { continuation in lastPage.dismiss(animated: false) { continuation.resume() } }
        }
    }

    enum SignedIn: CaseIterable, Sendable { case other, nobody }

    @Test(arguments: [false, true], SignedIn.allCases)
    func `with another account or none, a reset that was closed deletes no iCloud`(isICloudDeleted: Bool, _ signedIn: SignedIn) async throws {
        try await Self.withClosedReset("account-\(signedIn)", isICloudDeleted: isICloudDeleted) { device, area, isEnded in
            let run = ICloudResetRun.shared
            let owner = device.account.withLock { $0 }
            // Somebody else's, and what the owner made since.
            let theirs = device.containerB.appendingPathComponent("FlowDown/Conversations", isDirectory: true)
            let ids = [DataAreaFixtures.newId(), DataAreaFixtures.newId()]
            try DataAreaFixtures.package(id: ids[0], entries: ["Theirs"], root: theirs)
            try DataAreaFixtures.package(id: ids[1], entries: ["Made since"], root: area.conversationsURL)
            func isThere() -> [Bool] { zip(ids, [theirs, area.conversationsURL]).map { FDConvStore.existingPackage(conversationId: $0, root: $1) != nil } }
            await device.startAgain {
                device.account.withLock { $0 = signedIn == .other ? .init(container: device.containerB, token: DataAreaSandbox.tokenB) : .init(container: nil, token: nil) }
            }
            run.findClosed()
            try #require(run.wasClosed)

            await run.tryAgain()?.value
            #expect(isThere() == [true, true])
            guard !isICloudDeleted else {
                // Only this device is left, whoever is signed in.
                #expect(!isEnded.all.isEmpty && !DataAreaFixtures.exists(device.sandbox.directories.localData))
                return
            }
            #expect(isEnded.all.isEmpty)
            let page = DeletionViewState.makeReset(run.phase.value)
            #expect(page?.subtitle == DataMaintenanceError.iCloudUnavailable.errorDescription && page?.actionBar == .deletionFailed)

            _ = try await device.changeAccount(container: owner.container, token: owner.token)
            await run.tryAgain()?.value
            #expect(!isEnded.all.isEmpty && isThere() == [true, false])
        }
    }

    @Test
    func `once iCloud is deleted the background task reads no old iCloud history into it, until the person decides`() async throws {
        let history = EraseInterruptedTests.LateHistory(), id = EraseInterruptedTests.LateHistory.id
        try await Self.withClosedReset("background", isICloudDeleted: true, puller: history, oldDatabase: OldAppData.seed) { device, _, _ in
            let run = ICloudResetRun.shared
            await device.startAgain(waitsForContinue: true)
            let iCloud = try #require(FDConvDataArea.activeArea)
            try #require(iCloud.kind == .iCloud && history.isAskedFor)
            history.comeOnline()
            #expect(await DataAreaMigrationCoordinator.shared.advanceLegacyHistoryPullInBackground(for: iCloud, timeout: 20) == .skippedBusy)
            await device.settle()
            #expect(!device.conversationIds(in: iCloud).contains(id))

            run.findClosed()
            run.forgetClosed()
            try await ConvTest.waitUntil(timeout: .seconds(30)) { device.conversationIds(in: iCloud).contains(id) }
        }
    }

    @Test
    func `what is written in another window while a closed reset waits for its answer is not lost`() async throws {
        try await Self.withClosedReset("window", isICloudDeleted: true, oldDatabase: OldAppData.seed, before: { _, area in
            try MigrationStateStore.update(at: MigrationStateStore.fileURL(for: area)) { state in
                state.conversationsCompleted = false
                state.completedConversations[OldAppData.chatIds[0]] = nil
            }
        }) { device, _, _ in
            let manager = ConversationManager.shared
            await device.startAgain(waitsForContinue: true)
            let iCloud = try #require(FDConvDataArea.activeArea)

            // A new conversation goes into its file.
            let made = manager.createNewConversation().id, session = ConversationSessionManager.shared.session(for: made)
            session.appendNewMessage(role: .user) { $0.update(\.document, to: "Hello") }
            session.save()
            try await ConvTest.waitUntil(timeout: .seconds(10)) { session.engine?.isOpening == false }
            await DataAreaQueue.drainAllQueues()
            #expect(device.conversationIds(in: iCloud) == [made])

            // One that may be old waits, and what is sent there is in its composer when the app is closed.
            let old = OldAppData.chatIds[0], waiting = ConversationSessionManager.shared.session(for: old)
            defer { manager.clearRichEditorObject() }
            waiting.doInfere(modelID: "none", inputObject: .init(text: "Written")) {}
            #expect(waiting.engine?.isOpening == true)
            #expect(await SwitchedWhileInUseTests.stored(old) == ["Written"])
            waiting.currentTask?.cancel()

            #expect(throws: ShortcutError.self) { try ShortcutEnvironmentGuard.ensureBootstrapped() }
            ICloudResetRun.shared.findClosed()
            ICloudResetRun.shared.forgetClosed()
            #expect(throws: Never.self) { try ShortcutEnvironmentGuard.ensureBootstrapped() }
            await device.settle()
        }
    }

    @Test
    func `when the account changes before its turn comes, a reset deletes no iCloud`() async throws {
        try await Self.withClosedReset("turn", isICloudDeleted: false) { device, area, isEnded in
            let run = ICloudResetRun.shared, owner = device.account.withLock { $0 }
            let theirs = device.containerB.appendingPathComponent("FlowDown/Conversations", isDirectory: true)
            try DataAreaFixtures.package(id: DataAreaFixtures.newId(), entries: ["Theirs"], root: theirs)
            let hasBegun = DataAreaNotes<Bool>(), (goesOn, end) = AsyncStream.makeStream(of: Void.self)
            let other = Task {
                await DataAreaSwitchCoordinator.shared.runSerializedOperation(keepsArea: true) {
                    hasBegun.add(true)
                    for await _ in goesOn {}
                }
            }
            try await ConvTest.waitUntil(timeout: .seconds(10)) { !hasBegun.all.isEmpty }
            let reset = run.start()
            device.account.withLock { $0 = .init(container: device.containerB, token: DataAreaSandbox.tokenB) }
            end.finish()
            await other.value
            await reset?.value
            guard case let .failed(error) = run.phase.value else {
                Issue.record("\(run.phase.value)")
                return
            }
            #expect(error.localizedDescription == DataMaintenanceError.iCloudUnavailable.errorDescription)
            #expect(isEnded.all.isEmpty && !DataAreaFixtures.exists(DataMaintenance.unfinishedResetURL))
            #expect(FDConvStore.packages(root: theirs).count == 1 && FDConvStore.packages(root: area.conversationsURL).count == 1)
            _ = try await device.changeAccount(container: owner.container, token: owner.token)
        }
    }

    @Test
    func `once iCloud is deleted nothing old goes there from this device, until the person decides to finish the reset later`() async throws {
        let waited = DataAreaFixtures.newId()
        try await Self.withClosedReset("held", isICloudDeleted: true, oldDatabase: OldAppData.seed, before: { device, area in
            // One waits to go into iCloud, and one of the old data is not moved yet.
            let local = LocalDataArea(rootURL: device.sandbox.directories.localData, versions: FakeVersionProvider())
            try DataAreaFixtures.package(id: waited, entries: ["Waited"], root: local.conversationsURL)
            try ICloudMoveStore.begin(
                from: local, to: area.identity, token: DataAreaSandbox.tokenA, at: ICloudMoveStore.fileURL(in: device.sandbox.directories.local),
            )
            let state = MigrationStateStore.fileURL(for: area)
            try MigrationStateStore.update(at: state) { state in
                state.conversationsCompleted = false
                state.completedConversations[OldAppData.chatIds[0]] = nil
            }
        }) { device, _, isEnded in
            let run = ICloudResetRun.shared, old = Set(OldAppData.chatIds + [waited])
            // The one the first screen opens behind the page. Opening an old one moves it.
            let opened = try #require(await device.startAgain(waitsForContinue: true))
            #expect(old.contains(opened) && ConversationSessionManager.shared.session(for: opened).engine?.isOpening == true)
            let iCloud = try #require(FDConvDataArea.activeArea)
            try #require(iCloud.kind == .iCloud)
            #expect(old.isDisjoint(with: device.conversationIds(in: iCloud)))

            run.findClosed()
            try #require(run.wasClosed)
            run.forgetClosed()
            try await ConvTest.waitUntil(timeout: .seconds(30)) { old.subtracting(device.conversationIds(in: iCloud)) == [OldAppData.chatIds[1]] }
            await device.settle()
            #expect(isEnded.all.isEmpty && ConversationSessionManager.shared.session(for: opened).engine?.isOpening == false)
        }
    }

    @Test
    func `signed in behind the page, nothing old goes into the emptied iCloud until the person decides to finish the reset later`() async throws {
        let onDevice = DataAreaFixtures.newId(), inOldData = OldAppData.chatIds[0]
        try await Self.withClosedReset("signed-in", isICloudDeleted: true, oldDatabase: OldAppData.seed, before: { device, area in
            let local = LocalDataArea(rootURL: device.sandbox.directories.localData, versions: FakeVersionProvider())
            try DataAreaFixtures.package(id: onDevice, entries: ["Never in iCloud"], root: local.conversationsURL)
            try MigrationStateStore.update(at: MigrationStateStore.fileURL(for: area)) { state in
                state.conversationsCompleted = false
                state.completedConversations[inOldData] = nil
            }
        }) { device, _, isEnded in
            let run = ICloudResetRun.shared, old: Set = [onDevice, inOldData]
            let owner = device.account.withLock { now in
                defer { now = .init(container: nil, token: nil) }
                return now
            }
            await device.startAgain(waitsForContinue: true)
            run.findClosed()
            try #require(run.wasClosed && FDConvDataArea.activeArea?.kind == .local)

            let iCloud = try await device.changeAccount(container: owner.container, token: owner.token)
            try #require(iCloud.kind == .iCloud)
            // As the first screen does behind the page. Opening an old one moves it.
            _ = ConversationSessionManager.shared.session(for: inOldData)
            await device.settle()
            #expect(old.isDisjoint(with: device.conversationIds(in: iCloud)))

            run.forgetClosed()
            try await ConvTest.waitUntil(timeout: .seconds(30)) { old.isSubset(of: device.conversationIds(in: iCloud)) }
            await device.settle()
            #expect(isEnded.all.isEmpty)
        }
    }

    @Test
    func `a conversation file shared before the reset waits until the person decides to finish it later`() async throws {
        let saved = ConversationManager.inboxURL
        defer { ConversationManager.inboxURL = saved }
        try await Self.withClosedReset("shared", isICloudDeleted: true) { device, _, _ in
            let run = ICloudResetRun.shared, id = DataAreaFixtures.newId()
            let inbox = device.sandbox.folder.appendingPathComponent("Inbox", isDirectory: true)
            ConversationManager.inboxURL = inbox
            let package = try DataAreaFixtures.package(id: id, entries: ["Shared"], root: device.sandbox.folder.appendingPathComponent("sent", isDirectory: true))
            let file = inbox.appendingPathComponent("Shared.fdconv", isDirectory: true)
            try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: package, to: file)
            await device.startAgain()
            run.findClosed()
            let iCloud = try #require(FDConvDataArea.activeArea)
            try #require(run.wasClosed && iCloud.kind == .iCloud)

            await ConversationManager.shared.importConversationFilesLeftInInbox()
            #expect(!device.conversationIds(in: iCloud).contains(id) && DataAreaFixtures.exists(file))
            run.forgetClosed()
            // As the next launch does.
            await ConversationManager.shared.importConversationFilesLeftInInbox()
            #expect(device.conversationIds(in: iCloud).contains(id) && !DataAreaFixtures.exists(file))
        }
    }

    /// "Reset and Delete iCloud Data" of a device that uses iCloud, closed in the first or in the second part. `before` is what is
    /// there then. What is deleted from then on is deleted for real.
    private static func withClosedReset(
        _ label: String, isICloudDeleted: Bool, puller: (any LegacyCloudKitPulling)? = nil, oldDatabase: ((SQLiteTestSeeder) throws -> Void)? = nil,
        before: (SyncedDevice, any DataArea) throws -> Void = { _, _ in },
        _ body: (SyncedDevice, any DataArea, DataAreaNotes<Bool>) async throws -> Void,
    ) async throws {
        try await SyncedDevice.with("reset-closed-\(label)-\(isICloudDeleted)", puller: puller, oldDatabase: oldDatabase) { device in
            let area = try await device.launch()
            try #require(area.kind == .iCloud)
            try DataAreaFixtures.package(id: DataAreaFixtures.newId(), entries: ["Old"], root: area.conversationsURL)
            try before(device, area)
            let run = ICloudResetRun.shared
            let (deleteICloudData, reset) = (run.deleteICloudData, run.reset)
            let (made, suite) = try StorageUnitTestSupport.makeDefaults("ResetClosed")
            nonisolated(unsafe) let defaults = made
            defer {
                (run.deleteICloudData, run.reset) = (deleteICloudData, reset)
                DataMaintenance.forgetUnfinishedReset()
                run.phase.send(.none)
                defaults.removePersistentDomain(forName: suite)
            }
            let library = device.sandbox.directories.applicationSupport, database = device.sandbox.folder.appendingPathComponent("NoObjects.db", isDirectory: true)
            let temporary = device.sandbox.folder.appendingPathComponent("tmp", isDirectory: true)
            DataMaintenance.resetTargetsProvider = {
                .init(
                    documents: [], library: [library], temporary: temporary, databaseDir: database,
                    defaults: defaults, domain: suite, cleanCaches: {}, legacyDatabaseReset: {},
                )
            }
            let isEnded = DataAreaNotes<Bool>()
            DataMaintenance.terminationHandler = { isEnded.add(true) }

            // The app is closed in one of the two parts: nothing comes after it.
            let (isClosed, end) = AsyncStream.makeStream(of: Void.self)
            defer { end.finish() }
            if isICloudDeleted {
                run.reset = {}
                run.deleteICloudData = { account in
                    try await deleteICloudData(account)
                    #expect(ICloudResetRun.holdsWhatIsHere, "noted as part of it")
                }
            } else {
                run.deleteICloudData = { _ in
                    for await _ in isClosed {}
                    throw CancellationError()
                }
            }
            let first = run.start()
            if isICloudDeleted {
                await first?.value
                #expect(!DataAreaFixtures.exists(area.rootURL))
            } else {
                await Task.yield()
            }
            (run.deleteICloudData, run.reset) = (deleteICloudData, reset)
            run.phase.send(.none)
            DataMaintenance.deletedICloudArea = nil

            try await body(device, area, isEnded)
            end.finish()
            await first?.value
        }
    }

    @Test
    func `a reset cannot be left, and nothing on this device goes when iCloud fails`() async throws {
        let run = ICloudResetRun.shared
        let (deleteICloudData, reset) = (run.deleteICloudData, run.reset)
        defer {
            (run.deleteICloudData, run.reset) = (deleteICloudData, reset)
            run.phase.send(.none)
            DataMaintenance.forgetUnfinishedReset()
        }
        var done: [String] = []
        run.deleteICloudData = { _ in
            done.append("iCloud")
            if done.count == 1 { throw DataMaintenanceError.iCloudUnavailable }
        }
        run.reset = { done.append("device") }
        let presenter = UIViewController()
        try await withAsyncWindow(size: CGSize(width: 390, height: 844), root: presenter) { _, _ in
            let first = try #require(run.start())
            #expect(run.start() == nil, "one at a time")
            let page = try Self.page(over: presenter) { MigrationFlow.present(from: presenter, entry: .deletion(.reset)) }
            #expect(page.viewState?.actionBar == .deleting && !page.actionBar.primaryButton.isEnabled)
            #expect(page.viewState?.rows.map(\.status) == [.running(detail: nil), .pending])
            #expect(page.navigationController?.isModalInPresentation == true)
            await first.value
            #expect(done == ["iCloud"])
            #expect(page.subtitleLabel.text == DataMaintenanceError.iCloudUnavailable.errorDescription)
            #expect(page.viewState?.actionBar == .deletionFailed)

            page.actionBar.primaryButton.sendActions(for: .touchUpInside)
            try await ConvTest.waitUntil { done == ["iCloud", "iCloud", "device"] }
            #expect(page.viewState?.rows.map(\.status) == [.completed, .running(detail: nil)])
            #expect(page.viewState?.actionBar == .deleting && !page.actionBar.primaryButton.isEnabled)
        }
    }

    private static func page(over presenter: UIViewController, _ present: () -> Void) throws -> DeletionPage {
        present()
        let navigation = try #require(presenter.presentedViewController as? UINavigationController)
        let page = try #require(navigation.viewControllers.first as? DeletionPage)
        // UIKit may do so only when the presentation begins.
        page.loadViewIfNeeded()
        return page
    }
}
