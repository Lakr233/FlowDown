import Combine
@preconcurrency @testable import FlowDown
import Foundation
import os
@testable import Storage
import Testing
import UIKit

/// The migration page: this device first, then the previous iCloud history, then what can be deleted.
@Suite(.serialized, .globalAppState)
struct MigrationPageTests {
    private static let moving = String(localized: "Moving Your Data")
    private static let explanation = String(localized: "Older conversations from your other devices are being added. How long this takes depends on your connection and how much history there is. Conversations on this device are ready, so you don't have to wait here.")

    private static func count(_ number: Int) -> String {
        String(format: String(localized: "Conversation Count (Migration Page)", defaultValue: "%lld"), number)
    }

    private static func added(_ number: Int) -> String {
        String(format: String(localized: "%lld conversations added"), number)
    }

    private static func snapshot(
        _ phase: MigrationProgress.Phase, _ completed: Int = 0, of total: Int = 0,
        _ change: (inout MigrationFlowSnapshot) -> Void = { _ in },
    ) -> MigrationFlowSnapshot {
        var snapshot = MigrationFlowSnapshot(
            progress: MigrationProgress(phase: phase, completed: completed, total: total),
            smallFilesCompleted: true, conversationsCompleted: true, showsLegacyCloudStep: true,
        )
        change(&snapshot)
        return snapshot
    }

    private static func finished(_ change: (inout MigrationFlowSnapshot) -> Void = { _ in }) -> MigrationFlowSnapshot {
        snapshot(.completed) {
            $0.legacyCloudPullCompleted = true
            $0.deviceConversationCount = 312
            $0.addedConversationCount = 46
            change(&$0)
        }
    }

    // MARK: What It Says

    @Test
    func `this device comes first, with a bar, while the previous iCloud waits`() {
        let state = MigrationProgressViewState.make(from: Self.snapshot(.conversations, 128, of: 312) { $0.conversationsCompleted = false })
        #expect(state.title == Self.moving)
        #expect(state.groups == [
            MigrationStepGroup(place: .device, items: [
                MigrationStepItem(kind: .smallFiles, status: .completed),
                MigrationStepItem(kind: .conversations, status: .running(detail: "128 / 312"), fraction: 128.0 / 312),
            ]),
            MigrationStepGroup(place: .previousCloud, items: [MigrationStepItem(kind: .legacyCloud, status: .pending)]),
        ])
        #expect(state.actionBar.primaryAction == .continueInBackground)
        #expect(state.actionBar.isPrimaryEnabled)
    }

    @Test
    func `reading says how many, without a bar, and that this device is ready`() {
        func reading(_ count: Int) -> MigrationProgressViewState {
            MigrationProgressViewState.make(from: Self.snapshot(.pullingLegacyCloud, count) { $0.deviceConversationCount = 312 })
        }
        let state = reading(3335)
        #expect(state.title == Self.moving)
        #expect(state.steps[1] == MigrationStepItem(
            kind: .conversations, status: .completed, result: Self.count(312),
        ))
        // As in "128 / 312", nothing separates the thousands.
        #expect(state.steps[2] == MigrationStepItem(
            kind: .legacyCloud, status: .running(detail: String(localized: "%lld items read").replacingOccurrences(of: "%lld", with: "3335")),
        ))
        #expect(state.groups.map(\.footer) == [nil, Self.explanation])
        #expect(reading(1).steps[2].status == .running(detail: String(localized: "1 item read")))
        #expect(reading(0).steps[2].status == .running(detail: nil))
        #expect(state.actionBar.primaryAction == .continueInBackground)

        // Not before they are.
        let early = MigrationProgressViewState.make(from: Self.snapshot(.pullingLegacyCloud, 7) { $0.conversationsCompleted = false })
        #expect(early.groups.map(\.footer) == [nil, nil])
    }

    @Test
    func `what the previous iCloud brought is counted there`() {
        let state = MigrationProgressViewState.make(from: Self.snapshot(.conversations, 12, of: 46) {
            $0.legacyCloudPullCompleted = true
            $0.isMovingPulledHistory = true
        })
        #expect(state.steps.map(\.status) == [.completed, .completed, .running(detail: "12 / 46")])
        #expect(state.steps.map(\.fraction) == [nil, nil, 12.0 / 46])
        #expect(state.groups[1].footer == Self.explanation)
    }

    @Test
    func `finished says what came of both`() {
        func results(device: Int?, added: Int?) -> [String?] {
            let state = MigrationProgressViewState.make(from: Self.finished {
                $0.deviceConversationCount = device
                $0.addedConversationCount = added
            })
            #expect(state.title == String(localized: "All Moved"))
            #expect(state.subtitle == String(localized: "Everything from the earlier version is now in this version."))
            #expect(state.steps.map(\.status) == [.completed, .completed, .completed])
            return state.steps.map(\.result)
        }
        #expect(results(device: 312, added: 46) == [
            nil, Self.count(312), Self.added(46),
        ])
        #expect(results(device: 1, added: 1)[2] == String(localized: "1 conversation added"))
        #expect(results(device: 0, added: 0) == [nil, String(localized: "Nothing to move"), String(localized: "Nothing new")])
        // A number nobody counted is not made up.
        #expect(results(device: nil, added: nil) == [nil, nil, nil])
    }

    @Test
    func `with some not moved each side says how many of all are`() {
        func rows(_ change: (inout MigrationFlowSnapshot) -> Void) -> [MigrationStepItem] {
            MigrationProgressViewState.make(from: Self.finished {
                $0.totalFailedCount = 3
                change(&$0)
            }).steps
        }
        let done = [
            MigrationStepItem(kind: .smallFiles, status: .completed),
            MigrationStepItem(kind: .conversations, status: .completed, result: Self.count(312)),
            MigrationStepItem(kind: .legacyCloud, status: .completed, result: Self.added(46)),
        ]
        // All 312 are there: of the three an older file is.
        let ofDevice = rows { ($0.conversationFailedCount, $0.deviceConversationTotal) = (3, 312) }
        #expect(ofDevice == [done[0], MigrationStepItem(kind: .conversations, status: .warning(count: 3), result: "309 / 312"), done[2]])
        let ofICloud = rows { ($0.addedConversationFailedCount, $0.addedConversationTotal) = (3, 46) }
        #expect(ofICloud == [done[0], done[1], MigrationStepItem(kind: .legacyCloud, status: .warning(count: 3), result: "43 / 46")])
        // What nobody counted is not made up.
        #expect(rows { $0.conversationFailedCount = 3 }[1] == MigrationStepItem(kind: .conversations, status: .warning(count: 3)))
        #expect(rows { $0.addedConversationFailedCount = 3 }[2] == MigrationStepItem(kind: .legacyCloud, status: .warning(count: 3)))
    }

    @Test
    func `conversations deleted in this version are named under this device, on the finished page only`() {
        func footers(_ count: Int, in snapshot: MigrationFlowSnapshot = Self.finished()) -> [String?] {
            var snapshot = snapshot
            snapshot.deletedConversationCount = count
            return MigrationProgressViewState.make(from: snapshot).groups.map(\.footer)
        }
        #expect(footers(0) == [nil, nil])
        #expect(footers(1) == [String(localized: "1 more was deleted on this or another device and was not moved again."), nil])
        #expect(footers(3) == [String(format: String(localized: "%lld more were deleted on this or another device and were not moved again."), 3), nil])
        #expect(footers(3, in: Self.snapshot(.conversations, 1, of: 2)) == [nil, nil])
    }

    @Test
    func `the first launch ends with Get Started, every other time with Done`() {
        func button(_ isFirstUpgrade: Bool) -> MigrationActionBarState {
            MigrationProgressViewState.make(from: Self.finished { $0.isFirstUpgrade = isFirstUpgrade }).actionBar
        }
        #expect(button(true).primaryTitle == String(localized: "Get Started"))
        #expect(button(false).primaryTitle == String(localized: "Done"))
        #expect(button(false).primaryAction == .getStarted)
    }

    @Test
    func `without sync only this device is shown, and offline it is paused, not finished`() {
        let off = MigrationProgressViewState.make(from: Self.finished { $0.showsLegacyCloudStep = false })
        #expect(off.groups.map(\.place) == [.device])

        let offline = MigrationProgressViewState.make(from: Self.finished {
            $0.legacyCloudPullDeferred = true
            $0.legacyCloudPullCompleted = false
        })
        #expect(offline.title == String(localized: "Update Paused"))
        #expect(offline.actionBar.primaryAction == .tryAgain && offline.actionBar.secondaryAction == .dismissLater)
        #expect(offline.steps.map(\.status) == [.completed, .completed, .skippedOffline])
    }

    @Test @MainActor
    func `finished without the previous iCloud the page says that this was not read, and shows no checkmark there`() throws {
        let leftOut = Self.finished { ($0.isHistoryLeftOut, $0.legacyCloudPullCompleted, $0.addedConversationCount) = (true, false, nil) }
        let state = MigrationProgressViewState.make(from: leftOut)
        #expect(state.title == String(localized: "All Moved"))
        #expect(state.subtitle == Self.notRead)
        #expect(state.steps.map(\.status) == [.completed, .completed, .pending])
        #expect(state.steps.map(\.result) == [nil, Self.count(312), String(localized: "Not read")])
        #expect(state.actionBar == MigrationProgressViewState.make(from: Self.finished()).actionBar)

        // Read, with nothing new in it.
        let read = MigrationProgressViewState.make(from: Self.finished { $0.addedConversationCount = 0 })
        #expect(read.subtitle == String(localized: "Everything from the earlier version is now in this version."))
        #expect(read.steps[2] == MigrationStepItem(kind: .legacyCloud, status: .completed, result: String(localized: "Nothing new")))

        // What could not be moved is more important than that.
        let failed = MigrationProgressViewState.make(from: Self.finished {
            ($0.isHistoryLeftOut, $0.legacyCloudPullCompleted, $0.conversationFailedCount, $0.totalFailedCount) = (true, false, 1, 1)
        })
        #expect(failed.subtitle == String(localized: "Your original data is untouched. 1 item could not be updated and remains readable."))
        #expect(failed.steps[2].status == .pending)

        let page = Self.makePage()
        page.canDeleteOldData = { LegacyDataCleanup.isMigrationFullyCompleted($0, persisted: .live) }
        page.apply(snapshot: leftOut)
        page.view.layoutIfNeeded()
        #expect(page.subtitleLabel.text == Self.notRead)
        #expect(!Self.texts(in: page.tableView).contains(String(localized: "Delete Old Data…")))
        let cell = MigrationStepCell(style: .default, reuseIdentifier: nil)
        cell.show(state.steps[2])
        #expect(cell.detailLabel.text == String(localized: "Not read") && cell.icon.isHidden && cell.spinner.isHidden)
        #expect(cell.nameLabel.textColor == .tertiaryLabel)
        #expect(cell.accessibilityValue == String(localized: "Not read"))
    }

    private static let notReadKey = "The data on this device has been moved. Previous iCloud history has not been read. It will be read automatically after you sign in to iCloud and turn on iCloud Sync."
    private static let notRead = String(localized: .init(notReadKey))

    /// The sentence names the switch the person has to turn on.
    @Test
    func `in every language it is said what to turn on to have the previous iCloud read`() throws {
        // Where it is not the name of the switch, word for word.
        let names = ["de": "iCloud-Synchronisation", "es": "sincronización con iCloud", "fr": "synchronisation iCloud"]
        for language in ["en", "de", "es", "fr", "ja", "ko", "zh-Hans", "zh-Hant"] {
            let path = try #require(Bundle(for: MainController.self).path(forResource: language, ofType: "lproj"))
            let bundle = try #require(Bundle(path: path))
            let sentence = bundle.localizedString(forKey: Self.notReadKey, value: nil, table: nil)
            #expect(sentence.contains(names[language] ?? bundle.localizedString(forKey: "iCloud Sync", value: nil, table: nil)), "\(language)")
            #expect(language == "en" || sentence != Self.notReadKey && bundle.localizedString(forKey: "Not read", value: nil, table: nil) != "Not read", "\(language)")
        }
    }

    @Test
    func `old data is only offered for deletion when everything was moved`() {
        #expect(MigrationProgressViewState.make(from: Self.finished(), deletion: .offered).deletion == .offered)
        #expect(MigrationProgressViewState.make(from: Self.finished()).deletion == .unavailable)
        #expect(MigrationProgressViewState.make(from: Self.finished { $0.totalFailedCount = 1 }, deletion: .offered).deletion == .unavailable)
        #expect(MigrationProgressViewState.make(from: Self.snapshot(.pullingLegacyCloud), deletion: .offered).deletion == .unavailable)
        // An earlier migration did everything, "Migrate Data" has not yet.
        #expect(MigrationProgressViewState.make(from: Self.finished { $0.isUnfinished = true }, deletion: .offered).deletion == .unavailable)

        // While it is being deleted the page can be left, but its finishing button is not there yet.
        let running = MigrationProgressViewState.make(from: Self.finished(), deletion: .running).actionBar
        #expect(running.primaryTitle == String(localized: "Continue in Background"))
        #expect(running.isPrimaryEnabled && running.primaryAction == .continueInBackground)
        #expect(MigrationProgressViewState.make(from: Self.finished(), deletion: .done).actionBar.primaryAction == .getStarted)
    }

    @Test
    func `a migration that only waits for downloads says so, and nothing else does`() {
        func subtitle(_ change: (inout MigrationFlowSnapshot) -> Void = { _ in }) -> String {
            let state = MigrationProgressViewState.make(from: Self.finished {
                $0.isUnfinished = true
                $0.isWaitingForDownload = true
                change(&$0)
            })
            #expect(state.title == String(localized: "Update Paused"))
            #expect(state.actionBar.primaryAction == .tryAgain && state.actionBar.secondaryAction == .dismissLater)
            return state.subtitle
        }
        #expect(subtitle() == String(localized: "Some conversations are still downloading from iCloud. The update continues automatically once they are here."))
        // There is something to do for the person.
        #expect(subtitle { $0.legacyCloudPullDeferred = true } == String(localized: "Check your internet connection and iCloud settings, then try again."))
        #expect(subtitle { $0.totalFailedCount = 1 } == String(localized: "The update paused before finishing. You can try again now."))
        #expect(subtitle { $0.isWaitingForDownload = false } == String(localized: "The update paused before finishing. You can try again now."))
    }

    /// The page does not speak of an update here and of a move there, and is not finished with something missing.
    @Test
    func `in every language the paused and the failed page say that the data moves`() throws {
        let short = ["Update Paused", "All Set", "Retry Unupdated Items", "Updating…"]
        let sentences = [
            "The update paused before finishing. You can try again now.",
            "Some conversations are still downloading from iCloud. The update continues automatically once they are here.",
            "Your original data is untouched. 1 item could not be updated and remains readable.",
            "Your original data is untouched. %lld items could not be updated and remain readable.",
        ]
        let expected: [(language: String, update: [String], short: [String])] = [
            ("en", ["updat"], ["Move Paused", "Some Items Not Moved", "Retry Items Not Moved", "Moving…"]),
            ("zh-Hans", ["更新"], ["迁移已暂停", "部分内容未能迁移", "重试未迁移项", "正在迁移…"]),
            ("zh-Hant", ["更新"], ["遷移已暫停", "部分內容未能遷移", "重試未遷移項目", "正在遷移…"]),
            ("ja", ["更新"], ["移行が一時停止されました", "移行できなかった項目があります", "未移行の項目を再試行", "移行中…"]),
            ("ko", ["업데이트"], ["이전이 일시 중단됨", "일부 항목을 이전하지 못함", "이전되지 않은 항목 다시 시도", "이전 중…"]),
            ("de", ["aktualis"], ["Übertragung angehalten", "Nicht alles übertragen", "Nicht übertragene Einträge wiederholen", "Wird übertragen…"]),
            ("fr", ["mise à jour", "mis à jour"], ["Transfert en pause", "Transfert incomplet", "Réessayer les éléments non transférés", "Transfert…"]),
            ("es", ["actualiz"], ["Traslado en pausa", "Traslado incompleto", "Reintentar elementos no movidos", "Moviendo…"]),
        ]
        for (language, update, texts) in expected {
            let path = try #require(Bundle(for: MainController.self).path(forResource: language, ofType: "lproj"))
            let bundle = try #require(Bundle(path: path))
            let localized = { (key: String) in bundle.localizedString(forKey: key, value: nil, table: nil) }
            #expect(short.map(localized) == texts, "\(language)")
            for text in sentences.map(localized) {
                #expect(!update.contains { text.lowercased().contains($0) }, "\(language): \(text)")
            }
        }
    }

    /// Something of it is not downloaded, so nothing of it is saved as completed yet.
    @Test
    func `gone through, this device is done in every phase, also while something of it is not downloaded`() {
        let state = MigrationState(
            targetAreaIdentity: "area", smallFilesCompleted: true, conversationsCompleted: true, legacyPullCompletedOnce: true,
            completedConversations: ["a": 1],
        )
        let persisted = LegacyDataCleanup.PersistedMigration(state: state, areaIdentity: "area", syncEnabled: true)
        #expect(LegacyDataCleanup.isMigrationFullyCompleted(Self.finished(), persisted: persisted), "nothing else is in the way")

        let buttons: [(phase: MigrationProgress.Phase, primary: MigrationBarAction, secondary: MigrationBarAction)] = [
            // At a launch, before the conversation list is there.
            (.idle, .none, .none),
            (.pullingLegacyCloud, .continueInBackground, .none),
            (.smallFiles, .continueInBackground, .none),
            (.conversations, .continueInBackground, .none),
            (.completed, .getStarted, .none),
            (.stopped, .tryAgain, .dismissLater),
        ]
        func snapshot(_ phase: MigrationProgress.Phase, _ change: (inout MigrationFlowSnapshot) -> Void = { _ in }) -> MigrationFlowSnapshot {
            Self.snapshot(phase, 12, of: 46) {
                ($0.smallFilesCompleted, $0.conversationsCompleted, $0.isDeviceGoneThrough) = (false, false, true)
                $0.isMovingPulledHistory = $0.progress.isMigrating
                ($0.deviceConversationCount, $0.deviceConversationTotal) = (312, 312)
                change(&$0)
            }
        }
        for (phase, primary, secondary) in buttons {
            let page = MigrationProgressViewState.make(from: snapshot(phase))
            #expect(page.steps[..<2] == [
                MigrationStepItem(kind: .smallFiles, status: .completed),
                MigrationStepItem(kind: .conversations, status: .completed, result: Self.count(312)),
            ], "\(phase)")
            #expect(page.actionBar.primaryAction == primary && page.actionBar.secondaryAction == secondary, "\(phase)")
            #expect(page.actionBar.isPrimaryEnabled == (primary != .none), "\(phase)")
            #expect(page.groups[1].footer == (snapshot(phase).progress.isMigrating ? Self.explanation : nil), "\(phase)")
            #expect(!LegacyDataCleanup.isMigrationFullyCompleted(snapshot(phase), persisted: persisted), "\(phase)")

            let failed = MigrationProgressViewState.make(from: snapshot(phase) { ($0.smallFileFailedCount, $0.conversationFailedCount) = (1, 3) })
            #expect(failed.steps[..<2] == [
                MigrationStepItem(kind: .smallFiles, status: .warning(count: 1)),
                MigrationStepItem(kind: .conversations, status: .warning(count: 3), result: "309 / 312"),
            ], "\(phase)")
        }
        // Gone through again at the next launch, before the list is there.
        let again = MigrationProgressViewState.make(from: snapshot(.smallFiles) { $0.isMovingPulledHistory = false })
        #expect(again.steps[0].status == .running(detail: nil))
        #expect(!again.actionBar.isPrimaryEnabled)
    }

    // MARK: The Page

    @MainActor
    private static func texts(in view: UIView) -> [String] {
        guard !view.isHidden else { return [] }
        return ((view as? UILabel)?.text.map { [$0] } ?? []) + view.subviews.flatMap(texts)
    }

    @MainActor
    private static func makePage() -> MigrationProgressPage {
        let page = MigrationProgressPage(flow: MigrationFlow(entry: .progress))
        page.canDeleteOldData = { $0.progress.phase == .completed }
        page.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        page.apply(snapshot: finished())
        page.view.layoutIfNeeded()
        return page
    }

    @Test @MainActor
    func `while old data is deleted the page stays on what is finished`() async throws {
        defer { OldDataDeletionRun.shared.phase.send(.none) }
        let page = Self.makePage()
        #expect(Self.texts(in: page.tableView).contains(String(localized: "Delete Old Data…")))

        let (goesOn, goOn) = AsyncStream.makeStream(of: Void.self)
        page.deleteOldData = { for await _ in goesOn {} }
        let deletion = try #require(page.performDeletion())
        // What moving everything once more reports.
        for snapshot in [Self.snapshot(.idle), Self.snapshot(.pullingLegacyCloud, 40), Self.snapshot(.conversations, 1, of: 2), Self.finished()] {
            page.apply(snapshot: snapshot)
            page.view.layoutIfNeeded()
            #expect(page.titleLabel.text == String(localized: "All Moved"))
            #expect(Self.texts(in: page.tableView).contains(String(localized: "Checking…")))
            #expect(page.performDeletion() == nil)
        }
        #expect(page.currentViewState.actionBar.primaryAction == .continueInBackground)
        for step in [OldDataDeletionRun.Progress.Step.device, .cloud] {
            OldDataDeletionRun.shared.progress.value.step = step
            page.view.layoutIfNeeded()
            #expect(Self.texts(in: page.tableView).contains(String(localized: "Deleting…")))
        }
        #expect(page.actionBar.primaryButton.isEnabled)
        #expect(page.currentViewState.actionBar.primaryAction == .continueInBackground)

        goOn.finish()
        await deletion.value
        page.view.layoutIfNeeded()
        #expect(page.titleLabel.text == String(localized: "All Moved"))
        #expect(Self.texts(in: page.tableView).contains(String(localized: "Deleted")))
        #expect(page.actionBar.primaryButton.isEnabled)
        #expect(page.currentViewState.actionBar.primaryAction == .getStarted)
    }

    @Test @MainActor
    func `what is said about the old data stands below its button, as long as it can be deleted`() async throws {
        defer { OldDataDeletionRun.shared.phase.send(.none) }
        let page = Self.makePage()
        func shown() throws -> (row: [String], footer: [String]) {
            page.view.layoutIfNeeded()
            let section = page.tableView.numberOfSections - 1
            let cell = try #require(page.tableView.cellForRow(at: IndexPath(row: 0, section: section)))
            return (Self.texts(in: cell), page.tableView.footerView(forSection: section).map(Self.texts) ?? [])
        }
        try #require(page.currentViewState.deletion == .offered)
        #expect(try shown().row == [String(localized: "Delete Old Data…")])
        #expect(try shown().footer == [String(localized: "Data the earlier version of FlowDown left on this device and in iCloud. Keeping it does no harm, and you can delete it later in Maintenance.")])

        let (goesOn, goOn) = AsyncStream.makeStream(of: Void.self)
        page.deleteOldData = { for await _ in goesOn {} }
        let deletion = try #require(page.performDeletion())
        #expect(try shown().row == [String(localized: "Checking…")])
        #expect(try shown().footer.isEmpty)
        OldDataDeletionRun.shared.progress.value.step = .device
        #expect(try shown().row == [String(localized: "Deleting…")])
        #expect(try shown().footer.isEmpty)
        goOn.finish()
        await deletion.value
        #expect(try shown().row == [String(localized: "Deleted")])
        #expect(try shown().footer.isEmpty)
        // Its check mark is right below the ones above it.
        let marks = try (0 ..< page.tableView.numberOfSections).map { section in
            let cell = try #require(page.tableView.cellForRow(at: IndexPath(row: 0, section: section)) as? MigrationStepCell)
            try #require(!cell.icon.isHidden)
            return cell.icon.convert(cell.icon.bounds, to: page.tableView).maxX.rounded()
        }
        #expect(Set(marks).count == 1, "\(marks)")
    }

    enum Reopened: CaseIterable, Sendable { case whileItRuns, afterwards }

    @Test(arguments: [true, false], Reopened.allCases) @MainActor
    func `the page can be closed while old data is deleted, and the next one shows what came of it`(succeeds: Bool, reopened: Reopened) async throws {
        let coordinator = DataAreaMigrationCoordinator.shared
        let before = coordinator.uiSnapshot.value
        defer {
            coordinator.uiSnapshot.send(before)
            OldDataDeletionRun.shared.phase.send(.none)
        }
        coordinator.uiSnapshot.send(Self.finished())
        let (goesOn, goOn) = AsyncStream.makeStream(of: Void.self)
        let deletion = try {
            let closed = Self.makePage()
            closed.deleteOldData = {
                for await _ in goesOn {}
                if !succeeds { throw LegacyDataCleanupError.cloudDeleteFailed }
            }
            return try #require(closed.performDeletion())
        }()
        OldDataDeletionRun.shared.progress.value.step = .cloud

        var page: MigrationProgressPage?
        if reopened == .whileItRuns {
            let opened = Self.makePage()
            #expect(opened.currentViewState.deletion == .running)
            #expect(Self.texts(in: opened.tableView).contains(String(localized: "Deleting…")))
            #expect(opened.performDeletion() == nil)
            page = opened
        }
        goOn.finish()
        await deletion.value
        let opened = page ?? Self.makePage()
        opened.view.layoutIfNeeded()
        #expect(opened.currentViewState.deletion == (succeeds ? .done : .offered))
        #expect(Self.texts(in: opened.tableView).contains(succeeds ? String(localized: "Deleted") : String(localized: "Delete Old Data…")))

        // What went wrong is said once, on a page that is on the screen.
        #expect(OldDataDeletionRun.shared.hasFailed == !succeeds)
        let isOver: @MainActor () -> Bool = { if case .none = OldDataDeletionRun.shared.phase.value { true } else { false } }
        try await withAsyncWindow(size: CGSize(width: 390, height: 844), root: opened) { _, _ in
            guard !succeeds else { return try await Task.sleep(for: .milliseconds(200)) }
            try await ConvTest.waitUntil(timeout: .seconds(5), isOver)
        }
        guard succeeds else { return }
        // That it is deleted stays there, on every page, until "Done" is tapped.
        for _ in 1 ... 2 {
            #expect(!isOver())
            #expect(Self.texts(in: Self.makePage().tableView).contains(String(localized: "Deleted")))
        }
        opened.actionBar.primaryButton.sendActions(for: .touchUpInside)
        #expect(isOver())
        #expect(Self.makePage().currentViewState.deletion != .done)
    }

    @Test @MainActor
    func `when it cannot be deleted the page says what is true again`() async throws {
        let coordinator = DataAreaMigrationCoordinator.shared
        let before = coordinator.uiSnapshot.value
        defer { coordinator.uiSnapshot.send(before) }
        let page = Self.makePage()
        page.deleteOldData = { throw LegacyDataCleanupError.cloudDeleteFailed }

        defer { OldDataDeletionRun.shared.phase.send(.none) }
        coordinator.uiSnapshot.send(Self.finished { $0.addedConversationCount = 47 })
        await page.performDeletion()?.value
        #expect(page.currentViewState.deletion == .offered)
        #expect(page.currentViewState.steps[2].result == Self.added(47))

        // Something is left: no deletion until it is moved.
        coordinator.uiSnapshot.send(Self.finished {
            $0.legacyCloudPullDeferred = true
            $0.isReimportMode = true
        })
        page.canDeleteOldData = { !$0.legacyCloudPullDeferred }
        await page.performDeletion()?.value
        #expect(page.currentViewState.deletion == .unavailable)
        #expect(page.titleLabel.text == String(localized: "Update Paused"))
    }

    @Test @MainActor
    func `the spinner is kept while the number moves`() throws {
        let page = Self.makePage()
        try withWindow(size: CGSize(width: 390, height: 844), root: page) { _, _ in
            let row = IndexPath(row: 0, section: 1)
            page.apply(snapshot: Self.snapshot(.pullingLegacyCloud, 40))
            page.view.layoutIfNeeded()
            let cell = try #require(page.tableView.cellForRow(at: row) as? MigrationStepCell)
            #expect(cell.spinner.isAnimating)
            for count in 41 ... 45 {
                page.apply(snapshot: Self.snapshot(.pullingLegacyCloud, count))
                page.view.layoutIfNeeded()
                #expect(page.tableView.cellForRow(at: row) === cell)
                #expect(cell.detailLabel.text == String(format: String(localized: "%lld items read"), count))
                #expect(cell.bar.isHidden)
            }
        }
    }

    /// What turns or fills on a page, also inside a button.
    @MainActor
    private static func indicators(in view: UIView) -> [UIView] {
        guard !view.isHidden, view.alpha > 0 else { return [] }
        let isOne = view is UIActivityIndicatorView || view is UIProgressView || view is CapsuleProgressBar
            || (view as? UIButton)?.configuration?.showsActivityIndicator == true
        return (isOne ? [view] : []) + view.subviews.flatMap(indicators)
    }

    private struct Shown {
        let name: String
        let snapshot: MigrationFlowSnapshot
        let deletion: OldDataDeletionRun.Phase
        let step: OldDataDeletionRun.Progress.Step
        /// The title of the only row with a spinner or a bar.
        let working: String?

        init(
            _ name: String, _ snapshot: MigrationFlowSnapshot,
            deletion: OldDataDeletionRun.Phase = .none, step: OldDataDeletionRun.Progress.Step = .checking, working: String?,
        ) {
            self.name = name
            self.snapshot = snapshot
            self.deletion = deletion
            self.step = step
            self.working = working
        }
    }

    @MainActor
    private static var everyPage: [Shown] {
        typealias Change = (inout MigrationFlowSnapshot) -> Void
        let fresh: Change = { ($0.smallFilesCompleted, $0.conversationsCompleted) = (false, false) }
        let unmoved: Change = { $0.conversationsCompleted = false }
        let moving: Change = { ($0.isMovingPulledHistory, $0.legacyCloudPullCompleted) = (true, true) }
        let missing: Change = {
            fresh(&$0)
            ($0.isDeviceGoneThrough, $0.isFirstUpgrade, $0.deviceConversationCount) = (true, true, 312)
        }
        let failed: Change = { ($0.conversationFailedCount, $0.totalFailedCount, $0.deviceConversationTotal) = (3, 3, 312) }
        func both(_ changes: Change...) -> Change { { snapshot in changes.forEach { $0(&snapshot) } } }
        let alone: Change = { $0.showsLegacyCloudStep = false }
        let (models, conversations, history) = (
            MigrationStepKind.smallFiles.localizedTitle, MigrationStepKind.conversations.localizedTitle, MigrationStepKind.legacyCloud.localizedTitle,
        )
        return [
            Shown("just opened", snapshot(.idle, 0, of: 0, fresh), working: nil),
            Shown("models", snapshot(.smallFiles, 1, of: 4, fresh), working: models),
            Shown("conversations, not counted yet", snapshot(.conversations, 0, of: 0, unmoved), working: conversations),
            Shown("conversations", snapshot(.conversations, 128, of: 312, unmoved), working: conversations),
            Shown("conversations, without iCloud", snapshot(.conversations, 128, of: 312, both(unmoved, alone)), working: conversations),
            Shown("asking iCloud", snapshot(.pullingLegacyCloud), working: history),
            Shown("reading", snapshot(.pullingLegacyCloud, 3335), working: history),
            Shown("history, its models", snapshot(.smallFiles, 1, of: 4, moving), working: history),
            Shown("history, not counted yet", snapshot(.conversations, 0, of: 0, moving), working: history),
            Shown("history", snapshot(.conversations, 12, of: 46, moving), working: history),

            Shown("something is missing, launched again", snapshot(.idle, 0, of: 0, missing), working: nil),
            Shown("something is missing, models again", snapshot(.smallFiles, 1, of: 4, missing), working: models),
            Shown("something is missing, conversations again", snapshot(.conversations, 128, of: 312, missing), working: conversations),
            Shown("something is missing, reading", snapshot(.pullingLegacyCloud, 3335, of: 0, missing), working: history),
            Shown("something is missing, history, its models", snapshot(.smallFiles, 1, of: 4, both(missing, moving)), working: history),
            Shown("something is missing, history", snapshot(.conversations, 12, of: 46, both(missing, moving)), working: history),
            Shown("something is missing, finished", snapshot(.completed, 0, of: 0, missing), working: nil),

            Shown("waiting for downloads", finished { ($0.isUnfinished, $0.isWaitingForDownload) = (true, true) }, working: nil),
            Shown("waiting for iCloud", finished { ($0.isUnfinished, $0.legacyCloudPullDeferred) = (true, true) }, working: nil),
            Shown("stopped", snapshot(.stopped, 12, of: 46), working: nil),
            Shown("stopped with failures", snapshot(.stopped, 12, of: 46, failed), working: nil),
            Shown("finished with failures", finished(failed), working: nil),
            Shown("retry, models", snapshot(.smallFiles, 0, of: 0, failed), working: models),
            Shown("retry, conversations", snapshot(.conversations, 1, of: 312, both(failed, unmoved)), working: conversations),
            Shown("retry, reading", snapshot(.pullingLegacyCloud, 0, of: 0, failed), working: history),
            Shown("retry, history", snapshot(.conversations, 1, of: 46, both(failed, moving)), working: history),
            Shown("Migrate Data", snapshot(.smallFiles, 0, of: 0) { $0.isReimportMode = true }, working: models),
            Shown("finished", finished(), working: nil),
            Shown("finished without iCloud", finished { ($0.isHistoryLeftOut, $0.legacyCloudPullCompleted) = (true, false) }, working: nil),

            Shown("checking", finished(), deletion: .running, working: String(localized: "Checking…")),
            Shown("checking while models are moved", snapshot(.smallFiles, 1, of: 4), deletion: .running, working: models),
            Shown("checking while conversations are moved", snapshot(.conversations, 128, of: 312), deletion: .running, working: conversations),
            Shown("checking while it is read", snapshot(.pullingLegacyCloud, 40), deletion: .running, working: history),
            Shown("checking while the history is moved", snapshot(.conversations, 12, of: 46, moving), deletion: .running, working: history),
            Shown("checking, stopped", snapshot(.stopped), deletion: .running, working: nil),
            Shown("deleting on this device", finished(), deletion: .running, step: .device, working: String(localized: "Deleting…")),
            Shown("deleting in iCloud", finished(), deletion: .running, step: .cloud, working: String(localized: "Deleting…")),
            Shown("deleted", finished(), deletion: .done, step: .cloud, working: nil),
        ]
    }

    /// Never one in the header and one in a row, nor in two rows.
    @Test @MainActor
    func `the whole page has at most one spinner or bar, in the row that is worked on`() throws {
        let coordinator = DataAreaMigrationCoordinator.shared
        let before = coordinator.uiSnapshot.value
        defer {
            coordinator.uiSnapshot.send(before)
            OldDataDeletionRun.shared.phase.send(.none)
        }
        func check(_ page: MigrationProgressPage, _ window: UIWindow, _ shown: Shown, _ how: String) {
            window.layoutIfNeeded()
            page.tableView.layoutIfNeeded()
            let rows = Self.indicators(in: window).map { view in
                let cell = sequence(first: view) { $0.superview }.first { $0 is UITableViewCell }
                return cell.flatMap { Self.texts(in: $0).first } ?? "outside the rows"
            }
            #expect(rows == [shown.working].compactMap(\.self), "\(shown.name), \(how)")
        }
        let size = CGSize(width: 390, height: 1200)
        let first = Self.makePage()
        try withWindow(size: size, root: UINavigationController(rootViewController: first)) { window, _ in
            // One page through all of them: its cells are used again.
            for shown in Self.everyPage {
                guard case .none = shown.deletion else { continue }
                first.apply(snapshot: shown.snapshot)
                check(first, window, shown, "shown before")
            }
        }
        for shown in Self.everyPage {
            coordinator.uiSnapshot.send(shown.snapshot)
            OldDataDeletionRun.shared.progress.send(.init(step: shown.step))
            OldDataDeletionRun.shared.phase.send(shown.deletion)
            let page = MigrationProgressPage(flow: MigrationFlow(entry: .progress))
            page.canDeleteOldData = { $0.progress.phase == .completed }
            try withWindow(size: size, root: UINavigationController(rootViewController: page)) { window, _ in
                check(page, window, shown, "opened in it")
            }
        }
        let intro = MigrationIntroPage(flow: MigrationFlow(entry: .intro))
        try withWindow(size: size, root: UINavigationController(rootViewController: intro)) { window, _ in
            window.layoutIfNeeded()
            #expect(Self.indicators(in: window).isEmpty, "before Continue")
        }
    }

    /// Also in what no run gets to.
    @Test
    func `no snapshot has two rows that are worked on`() {
        let flags: [WritableKeyPath<MigrationFlowSnapshot, Bool>] = [
            \.smallFilesCompleted, \.conversationsCompleted, \.isDeviceGoneThrough, \.isMovingPulledHistory, \.showsLegacyCloudStep,
            \.legacyCloudPullDeferred, \.legacyCloudPullCompleted, \.isUnfinished,
        ]
        var wrong: [String] = []
        for phase in [MigrationProgress.Phase.idle, .smallFiles, .pullingLegacyCloud, .conversations, .completed, .stopped] {
            for bits in 0 ..< 1 << flags.count {
                var snapshot = Self.snapshot(phase, 1, of: 2)
                for (bit, flag) in flags.enumerated() { snapshot[keyPath: flag] = bits & 1 << bit != 0 }
                for deletion in [OldDataDeletion.checking, .running] {
                    let state = MigrationProgressViewState.make(from: snapshot, deletion: deletion)
                    let working = state.steps.filter { if case .running = $0.status { true } else { $0.fraction != nil } }
                    if working.count + (state.deletion.isUnderWay ? 1 : 0) > 1 { wrong.append("\(phase) \(bits) \(deletion)") }
                }
            }
        }
        #expect(wrong.isEmpty)
    }

    @Test @MainActor
    func `the number beside the warning is the one of those that were moved`() throws {
        let page = Self.makePage()
        try withWindow(size: CGSize(width: 390, height: 844), root: page) { _, _ in
            for (total, text) in [(312, "309 / 312"), (nil, "3")] as [(Int?, String)] {
                page.apply(snapshot: Self.finished {
                    ($0.conversationFailedCount, $0.totalFailedCount, $0.deviceConversationTotal) = (3, 3, total)
                })
                page.view.layoutIfNeeded()
                let cell = try #require(page.tableView.cellForRow(at: IndexPath(row: 1, section: 0)) as? MigrationStepCell)
                #expect(cell.detailLabel.text == text)
                #expect(cell.detailLabel.textColor == .systemOrange && !cell.icon.isHidden)
            }
        }
    }

    // MARK: A Real Run

    /// Offline until told otherwise, then with two conversations of another device.
    private final class TwoMore: LegacyCloudKitPulling, @unchecked Sendable {
        private let isOnline: OSAllocatedUnfairLock<Bool>

        init(isOnline: Bool) { self.isOnline = OSAllocatedUnfairLock(initialState: isOnline) }

        func goOnline() { isOnline.withLock { $0 = true } }

        func pull(sinceChangeToken _: Data?, force _: Bool, timeout _: TimeInterval) async -> LegacyCloudKitPullResult {
            guard isOnline.withLock({ $0 }) else { return .deferred("offline") }
            var delta = LegacyPullDelta()
            for number in 1 ... 2 {
                let id = "e0e0e0e0-0000-4000-8000-00000000000\(number)"
                let date = MigrationPageTests.baseDate.addingTimeInterval(Double(number) * 1000)
                delta.conversations.append(LegacyConversationRow(
                    objectId: id, title: "Elsewhere \(number)", creation: date, shouldAutoRename: false, modified: date,
                ))
                delta.messages.append(LegacyPulledMessage(conversationId: id, row: LegacyMessageRow(
                    objectId: "e0e0e0e0-0000-4000-8000-0000000000a\(number)", creation: date, modified: date,
                    role: Message.Role.user.rawValue, document: "Hello",
                )))
            }
            delta.nextChangeToken = Data("two-more".utf8)
            return .completed(delta)
        }
    }

    private static let baseDate = Date(timeIntervalSince1970: 1_766_000_000)

    private static func seed(_ seeder: SQLiteTestSeeder) throws {
        let id = try seeder.conversationMake { $0.update(\.title, to: "Here") }.id
        try seeder.makeMessage(with: id) {
            $0.update(\.role, to: .user)
            $0.update(\.document, to: "Hello")
        }
    }

    /// Every state the page would go through, from here on.
    @MainActor
    private static func recordedStates(during run: () async throws -> Void) async throws -> [MigrationProgressViewState] {
        var states: [MigrationProgressViewState] = []
        let subscription = DataAreaMigrationCoordinator.shared.uiSnapshot.dropFirst().sink { states.append(.make(from: $0)) }
        defer { subscription.cancel() }
        try await run()
        try await ConvTest.waitUntil(timeout: .seconds(5)) {
            DataAreaMigrationCoordinator.shared.uiSnapshot.value.progress.phase == .completed
        }
        return states
    }

    @Test @MainActor
    func `conversations of this device stay done while those of iCloud are written`() async throws {
        let puller = TwoMore(isOnline: false)
        try await SyncedDevice.with("page-catch-up", puller: puller, oldDatabase: Self.seed) { device in
            _ = try await device.launch()
            puller.goOnline()
            let states = try await Self.recordedStates { _ = try await device.launch() }
            let written = states.filter { $0.steps.last?.fraction != nil }
            #expect(!written.isEmpty)
            #expect(written.allSatisfy { $0.steps.map(\.kind) == [.smallFiles, .conversations, .legacyCloud] && $0.steps[1].status == .completed })
            #expect(states.allSatisfy { $0.steps[1].fraction == nil })
            #expect(states.last?.steps.map(\.status) == [.completed, .completed, .completed])
        }
    }

    /// At the first launch, too: the bar moves on once, when the conversations of this device are done.
    @Test @MainActor
    func `at the first launch the bar is on this device first, then in iCloud`() async throws {
        try await SyncedDevice.with("page-at-once", puller: TwoMore(isOnline: true), oldDatabase: Self.seed) { device in
            let states = try await Self.recordedStates { _ = try await device.launch() }
            let onDevice = try #require(states.lastIndex { $0.steps[1].fraction != nil })
            let inICloud = try #require(states.firstIndex { $0.steps.last?.kind == .legacyCloud && $0.steps.last?.fraction != nil })
            #expect(onDevice < inICloud)
        }
    }
}
