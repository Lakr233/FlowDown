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

    private static func page(over presenter: UIViewController, _ present: () -> Void) throws -> DeletionPage {
        present()
        let navigation = try #require(presenter.presentedViewController as? UINavigationController)
        let page = try #require(navigation.viewControllers.first as? DeletionPage)
        // UIKit may do so only when the presentation begins.
        page.loadViewIfNeeded()
        return page
    }
}
