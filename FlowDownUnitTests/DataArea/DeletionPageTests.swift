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

    // MARK: Reset and Delete iCloud Data

    @Test
    func `a reset cannot be left, and nothing on this device goes when iCloud fails`() async throws {
        let run = ICloudResetRun.shared
        let (deleteICloudData, reset) = (run.deleteICloudData, run.reset)
        defer {
            (run.deleteICloudData, run.reset) = (deleteICloudData, reset)
            run.phase.send(.none)
        }
        var done: [String] = []
        run.deleteICloudData = {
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
