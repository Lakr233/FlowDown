import Combine
@preconcurrency @testable import FlowDown
import Foundation
import Storage
import Testing
import UIKit

@Suite(.serialized)
@MainActor
struct SidebarSyncStatusTests {
    private static let forbiddenDots = ["\u{00B7}", "\u{2022}", "\u{30FB}"]

    private func expectPlain(_ text: String) {
        for dot in Self.forbiddenDots {
            #expect(!text.contains(dot), "Forbidden joiner in \(text)")
        }
    }

    // MARK: - Pure Model

    @Test
    func idleIsHidden() {
        #expect(SidebarSyncStatusModel.display(for: SidebarSyncStatusInput()) == nil)
        // Healthy sync with nothing moving stays hidden too (no permanent "synced" text).
        let synced = SidebarSyncStatusInput(issue: SidebarSyncStatusInput.issue(for: .synced))
        #expect(SidebarSyncStatusModel.display(for: synced) == nil)
        let off = SidebarSyncStatusInput(issue: SidebarSyncStatusInput.issue(for: .syncOff))
        #expect(SidebarSyncStatusModel.display(for: off) == nil)
        let switching = SidebarSyncStatusInput(issue: SidebarSyncStatusInput.issue(for: .switching))
        #expect(SidebarSyncStatusModel.display(for: switching) == nil)
        // Finished or non-conversation migration phases do not show (reading the previous iCloud history does).
        for phase: MigrationProgress.Phase in [.idle, .smallFiles, .completed, .stopped] {
            let input = SidebarSyncStatusInput(migration: MigrationProgress(phase: phase, completed: 2, total: 5))
            #expect(SidebarSyncStatusModel.display(for: input) == nil)
        }
        #expect(SidebarSyncStatusModel.display(for: SidebarSyncStatusInput(
            migration: MigrationProgress(phase: .conversations, completed: 0, total: 0),
        )) == nil)
    }

    @Test
    func `what is erased comes before everything else, and opens its page also when it is not finished`() throws {
        func display(_ step: DataEraser.Progress.Step, total: Int = 370) -> SidebarSyncStatusDisplay? {
            SidebarSyncStatusModel.display(for: SidebarSyncStatusInput(
                erase: .init(step: step, erased: total == 0 ? 0 : 137, total: total),
                migration: MigrationProgress(phase: .conversations, completed: 1, total: 2),
                issue: .storageFull,
            ))
        }
        let running = try #require(display(.conversations))
        #expect(running.text == String(localized: "Deleting \(137)/\(370) conversations"))
        #expect(running.text.contains("137/370"))
        #expect(abs((running.progress ?? -1) - 137.0 / 370.0) < 0.0001)
        #expect(running.tapAction == .showDeletion && !running.isWarning)
        #expect(display(.conversations, total: 0)?.progress == nil)
        #expect(display(.models)?.text == String(localized: "Deleting Your Data"))
        for left in [3, nil] {
            let failed = try #require(display(.failed(left: left)))
            #expect(failed.text == String(localized: "Deletion Not Finished"))
            #expect(failed.isWarning && failed.progress == nil && failed.tapAction == .showDeletion)
        }
        // Then the next one has its turn.
        #expect(display(.finished)?.tapAction == .showMigrationProgress)
    }

    @Test
    func migrationShowsCountAndProgressAndOpensProgressPage() throws {
        let input = SidebarSyncStatusInput(
            migration: MigrationProgress(phase: .conversations, completed: 137, total: 369),
            uploadingConversations: 4,
            issue: .storageFull,
        )
        let display = try #require(SidebarSyncStatusModel.display(for: input))
        #expect(display.text == String(localized: "Updating conversations \(137)/\(369)"))
        #expect(display.text.contains("137/369"))
        #expect(!display.text.contains("("))
        #expect(abs((display.progress ?? -1) - 137.0 / 369.0) < 0.0001)
        #expect(display.tapAction == .showMigrationProgress)
        #expect(!display.isWarning)
        expectPlain(display.text)

        // Completed count never exceeds the total.
        let over = try #require(SidebarSyncStatusModel.display(for: SidebarSyncStatusInput(
            migration: MigrationProgress(phase: .conversations, completed: 9, total: 5),
        )))
        #expect(over.text.contains("5/5"))
        #expect(over.progress == 1)
    }

    @Test
    func readingPreviousICloudHistoryShowsWithoutBarAndOpensProgressPage() throws {
        let input = SidebarSyncStatusInput(
            migration: MigrationProgress(phase: .pullingLegacyCloud, completed: 0, total: 0),
            uploadingConversations: 2,
            issue: .notSignedIn,
        )
        let display = try #require(SidebarSyncStatusModel.display(for: input))
        #expect(display.text == String(localized: "Reading previous iCloud history"))
        #expect(display.progress == nil)
        #expect(!display.isWarning)
        #expect(display.tapAction == .showMigrationProgress)
        expectPlain(display.text)
    }

    @Test
    func uploadDownloadAndBothUseSpecificWording() throws {
        let up = try #require(SidebarSyncStatusModel.display(for: SidebarSyncStatusInput(uploadingConversations: 3)))
        #expect(up.text == String(localized: "Uploading \(3) conversations"))
        #expect(up.progress == nil)
        #expect(up.tapAction == .openDataSettings)

        let down = try #require(SidebarSyncStatusModel.display(for: SidebarSyncStatusInput(downloadingConversations: 12)))
        #expect(down.text == String(localized: "Downloading \(12) conversations"))

        let both = try #require(SidebarSyncStatusModel.display(for: SidebarSyncStatusInput(
            uploadingConversations: 3,
            downloadingConversations: 12,
        )))
        #expect(both.text == String(localized: "Syncing \(15) conversations"))

        #expect(SidebarSyncStatusModel.transferText(uploading: 1, downloading: 0) == String(localized: "Uploading 1 conversation"))
        #expect(SidebarSyncStatusModel.transferText(uploading: 0, downloading: 1) == String(localized: "Downloading 1 conversation"))
        #expect(SidebarSyncStatusModel.transferText(uploading: 0, downloading: 0) == nil)
        #expect(SidebarSyncStatusModel.transferText(uploading: -2, downloading: 0) == nil)
        for text in [up.text, down.text, both.text] {
            expectPlain(text)
        }
    }

    @Test
    func transferProgressUsesKnownTotal() throws {
        let display = try #require(SidebarSyncStatusModel.display(for: SidebarSyncStatusInput(
            uploadingConversations: 3,
            downloadingConversations: 12,
            transferTotal: 30,
        )))
        #expect(display.progress == 0.5)

        // Stale totals smaller than what is pending clamp to an empty bar.
        let clamped = try #require(SidebarSyncStatusModel.display(for: SidebarSyncStatusInput(
            downloadingConversations: 12,
            transferTotal: 5,
        )))
        #expect(clamped.progress == 0)
    }

    @Test
    func errorsShowReasonAndOpenDataSettings() throws {
        let cases: [(DataAreaSyncStatus, String)] = [
            (.storageFull, String(localized: "iCloud storage is full")),
            (.notSignedIn, String(localized: "Not signed in to iCloud")),
            (.iCloudDriveDisabled, String(localized: "iCloud Drive is off")),
            (.readOnlyNewerFormat(version: 2), String(localized: "Update FlowDown to make changes")),
        ]
        for (status, expected) in cases {
            let issue = try #require(SidebarSyncStatusInput.issue(for: status))
            let display = try #require(SidebarSyncStatusModel.display(for: SidebarSyncStatusInput(
                uploadingConversations: 3,
                issue: issue,
            )))
            #expect(display.text == expected)
            #expect(display.isWarning)
            #expect(display.progress == nil)
            #expect(display.tapAction == .openDataSettings)
            expectPlain(display.text)
        }
        #expect(SidebarSyncStatusInput.issue(for: .downloading(count: 3)) == nil)
    }

    @Test
    func transferBaselineTracksBatchAndResetsWhenIdle() {
        var baseline = SidebarSyncTransferBaseline()
        #expect(baseline.record(pending: 0) == nil)
        #expect(baseline.record(pending: 1) == nil)
        #expect(baseline.record(pending: 10) == 10)
        #expect(baseline.record(pending: 4) == 10)
        #expect(baseline.record(pending: 12) == 12)
        #expect(baseline.record(pending: 0) == nil)
        #expect(baseline.total == 0)
        #expect(baseline.record(pending: 3) == 3)
    }

    // MARK: - Status Row View

    @Test
    func statusRowHidesWhenIdleAndShowsOneTruncatingLine() {
        let row = SidebarSyncStatusView()
        row.frame = CGRect(x: 0, y: 0, width: 120, height: 32)
        row.update(migration: MigrationProgress(), status: .synced, transfer: .idle)
        #expect(row.isHidden)
        #expect(row.display == nil)

        row.update(
            migration: MigrationProgress(),
            status: .synced,
            transfer: DataAreaSyncTransfer(uploadingConversations: 3, downloadingConversations: 12),
        )
        #expect(!row.isHidden)
        #expect(row.label.text == String(localized: "Syncing \(15) conversations"))
        #expect(row.label.numberOfLines == 1)
        #expect(row.label.lineBreakMode == .byTruncatingTail)
        #expect(row.accessibilityLabel == row.label.text)
        // First record starts a 15-item batch, so the bar is visible at zero.
        #expect(!row.progressBar.isHidden && row.progressBar.fraction == 0)

        row.update(
            migration: MigrationProgress(),
            status: .synced,
            transfer: DataAreaSyncTransfer(uploadingConversations: 0, downloadingConversations: 5),
        )
        #expect(row.label.text == String(localized: "Downloading \(5) conversations"))
        #expect(abs((row.progressBar.fraction ?? 0) - 10.0 / 15.0) < 0.001)

        row.update(migration: MigrationProgress(), status: .storageFull, transfer: .idle)
        #expect(row.label.text == String(localized: "iCloud storage is full"))
        #expect(row.progressBar.isHidden)

        var taps: [SidebarSyncStatusDisplay.TapAction] = []
        row.onTap = { taps.append($0) }
        row.handleTap()
        #expect(taps == [.openDataSettings])

        row.update(migration: MigrationProgress(), status: .synced, transfer: .idle)
        #expect(row.isHidden)
        row.handleTap()
        #expect(taps == [.openDataSettings])
    }

    @Test
    func sidebarStatusRowSitsBetweenSettingsAndSearchWithoutSqueezingThem() {
        for width: CGFloat in [200, 320, 440] {
            let sidebar = Sidebar()
            sidebar.frame = CGRect(x: 0, y: 0, width: width, height: 700)
            sidebar.syncStatusView.apply(SidebarSyncStatusDisplay(
                text: String(localized: "Updating conversations \(137)/\(369)"),
                progress: 0.37,
                isWarning: false,
                tapAction: .showMigrationProgress,
            ))
            sidebar.layoutIfNeeded()
            #expect(sidebar.settingButton.frame.width == 32)
            #expect(sidebar.searchButton.frame.width == 32)
            #expect(sidebar.syncStatusView.frame.minX >= sidebar.settingButton.frame.maxX)
            #expect(sidebar.syncStatusView.frame.maxX <= sidebar.searchButton.frame.minX)
            #expect(sidebar.syncStatusView.frame.maxY == sidebar.bounds.maxY)
        }
    }

    // MARK: - Counts From Existing Sources

    @Test
    func monitorTransferCountsOnlyOnActiveICloudArea() throws {
        let monitor = DataAreaSyncStatusMonitor.shared
        defer { monitor.resetForTesting() }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("sidebar-sync-\(UUID().uuidString)", isDirectory: true)
        let icloud = ICloudDataArea(rootURL: root, identity: "sidebar-sync-test")
        let local = LocalDataArea(rootURL: root)
        monitor.uploadingConversationCountProvider = { _ in 3 }
        monitor.downloadingConversationCountProvider = { 12 }

        monitor.syncEnabledProvider = { true }
        monitor.activeAreaProvider = { icloud }
        #expect(monitor.currentTransfer() == DataAreaSyncTransfer(uploadingConversations: 3, downloadingConversations: 12))
        monitor.updateTransfer()
        #expect(monitor.transfer.value.pendingCount == 15)

        monitor.activeAreaProvider = { local }
        #expect(monitor.currentTransfer() == .idle)

        monitor.activeAreaProvider = { icloud }
        monitor.syncEnabledProvider = { false }
        #expect(monitor.currentTransfer() == .idle)
    }

    @Test
    func pendingUploadPackagesComeFromMetadataUploadedFlag() {
        let root = URL(fileURLWithPath: "/tmp/sidebar-sync-scan-\(UUID().uuidString)", isDirectory: true)
        let conversations = root.appendingPathComponent("Conversations", isDirectory: true)
        func item(_ rel: String, uploaded: Bool?) -> UbiquitousMetadataPackageScanner.MetadataItemSnapshot {
            UbiquitousMetadataPackageScanner.MetadataItemSnapshot(
                url: conversations.appendingPathComponent(rel),
                downloadingStatus: NSMetadataUbiquitousItemDownloadingStatusCurrent,
                isUploaded: uploaded,
            )
        }
        let items = [
            item("2026-12/2026-12-21/10-00-00-aaaa1111.fdconv/conversation.jsonl", uploaded: false),
            item("2026-12/2026-12-21/10-00-00-aaaa1111.fdconv", uploaded: false),
            item("2026-12/2026-12-21/11-00-00-bbbb2222.fdconv/conversation.jsonl", uploaded: false),
            item("2026-12/2026-12-21/12-00-00-cccc3333.fdconv/conversation.jsonl", uploaded: true),
            item("2026-12/2026-12-21/13-00-00-dddd4444.fdconv/conversation.jsonl", uploaded: nil),
            item("notes.txt", uploaded: false),
        ]
        let paths = UbiquitousMetadataPackageScanner.pendingUploadPackagePaths(from: items, conversationsURL: conversations)
        #expect(paths == [
            "2026-12/2026-12-21/10-00-00-aaaa1111.fdconv",
            "2026-12/2026-12-21/11-00-00-bbbb2222.fdconv",
        ])

        let tracker = DataAreaUploadActivityTracker()
        tracker.update(pendingConversationCount: paths.count, forAreaRoot: root)
        #expect(tracker.pendingConversationCount(atRootPath: root.path) == 2)
        tracker.update(pendingConversationCount: 0, forAreaRoot: root)
        #expect(tracker.pendingConversationCount(atRootPath: root.path) == 0)
    }

    @Test
    func newStringsAreLocalizedInAllLanguagesWithoutMiddleDots() throws {
        let bundle = Bundle(for: MainController.self)
        let keys = [
            "Updating conversations %lld/%lld",
            "Uploading 1 conversation",
            "Uploading %lld conversations",
            "Downloading 1 conversation",
            "Downloading %lld conversations",
            "Syncing %lld conversations",
            "iCloud storage is full",
            "Not signed in to iCloud",
            "iCloud Drive is off",
            "Update FlowDown to make changes",
            "Up to date with iCloud.",
            "Reading previous iCloud history",
        ]
        for lang in ["en", "zh-Hans", "zh-Hant", "ja", "ko", "de", "es", "fr"] {
            let path = try #require(bundle.path(forResource: lang, ofType: "lproj"), "Missing \(lang).lproj")
            let langBundle = try #require(Bundle(path: path))
            for key in keys {
                let value = langBundle.localizedString(forKey: key, value: "__MISSING__", table: nil)
                #expect(value != "__MISSING__", "Missing '\(key)' in \(lang)")
                if lang != "en" {
                    #expect(value != key, "Untranslated '\(key)' in \(lang)")
                }
                expectPlain(value)
            }
        }
    }
}
