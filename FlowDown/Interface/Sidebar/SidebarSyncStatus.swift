import Foundation
import Storage

/// Everything the sidebar status row needs to decide what to show, as plain values (no managers, no UI).
struct SidebarSyncStatusInput: Equatable {
    /// A sync problem the person can act on.
    enum Issue: Equatable {
        case storageFull
        case notSignedIn
        case iCloudDriveOff
        case readOnlyNewerFormat
    }

    /// "Erase All Data".
    var erase: DataEraser.Progress?
    var migration: MigrationProgress = .init()
    var uploadingConversations: Int = 0
    var downloadingConversations: Int = 0
    /// Size of the current transfer batch when known (see `SidebarSyncTransferBaseline`), for the progress bar.
    var transferTotal: Int?
    var issue: Issue?

    /// Maps the monitor's live status onto the issues the row reports; healthy and idle states map to `nil`.
    static func issue(for status: DataAreaSyncStatus) -> Issue? {
        switch status {
        case .storageFull: .storageFull
        case .notSignedIn: .notSignedIn
        case .iCloudDriveDisabled: .iCloudDriveOff
        case .readOnlyNewerFormat: .readOnlyNewerFormat
        case .syncOff, .switching, .downloading, .uploading, .synced: nil
        }
    }
}

/// What the sidebar status row shows: one line of text and, when a total is known, a thin progress bar.
struct SidebarSyncStatusDisplay: Equatable {
    enum TapAction: Equatable {
        /// Opens the page of "Erase All Data".
        case showDeletion
        /// Opens the migration progress page (the old top banner's tap).
        case showMigrationProgress
        /// Opens Settings > Data.
        case openDataSettings
    }

    var text: String
    /// Fraction in `0 ... 1`; `nil` hides the bar.
    var progress: Double?
    var isWarning: Bool
    var tapAction: TapAction
}

/// Pure decision for the sidebar status row. `nil` means the row is hidden (nothing is happening).
///
/// Priority: "Erase All Data", migration (previous iCloud history, then conversations), then a sync problem, then uploads/downloads.
enum SidebarSyncStatusModel {
    static func display(for input: SidebarSyncStatusInput) -> SidebarSyncStatusDisplay? {
        if let display = input.erase.flatMap(eraseDisplay) { return display }
        let migration = input.migration
        if migration.phase == .pullingLegacyCloud {
            // Reading the previous (5.x) iCloud history; its conversations are migrated right after, with a count.
            return SidebarSyncStatusDisplay(
                text: String(localized: "Reading previous iCloud history"),
                progress: nil,
                isWarning: false,
                tapAction: .showMigrationProgress,
            )
        }
        if migration.phase == .conversations, migration.total > 0 {
            let total = migration.total
            let completed = min(max(0, migration.completed), total)
            return SidebarSyncStatusDisplay(
                text: String(localized: "Updating conversations \(completed)/\(total)"),
                progress: migration.fractionCompleted,
                isWarning: false,
                tapAction: .showMigrationProgress,
            )
        }

        if let issue = input.issue {
            return SidebarSyncStatusDisplay(
                text: issueText(issue),
                progress: nil,
                isWarning: true,
                tapAction: .openDataSettings,
            )
        }

        guard let text = transferText(
            uploading: input.uploadingConversations,
            downloading: input.downloadingConversations,
        ) else { return nil }
        let pending = max(0, input.uploadingConversations) + max(0, input.downloadingConversations)
        var progress: Double?
        if let total = input.transferTotal, total > 0 {
            progress = min(max(Double(total - pending) / Double(total), 0), 1)
        }
        return SidebarSyncStatusDisplay(
            text: text,
            progress: progress,
            isWarning: false,
            tapAction: .openDataSettings,
        )
    }

    private static func eraseDisplay(_ erase: DataEraser.Progress) -> SidebarSyncStatusDisplay? {
        let text: String
        var progress: Double?
        var isWarning = false
        switch erase.step {
        case .conversations where erase.total > 0:
            text = String(localized: "Deleting \(erase.erased)/\(erase.total) conversations")
            progress = Double(erase.erased) / Double(erase.total)
        case .models, .conversations:
            text = String(localized: "Deleting Your Data")
        case .failed:
            text = String(localized: "Deletion Not Finished")
            isWarning = true
        case .finished:
            return nil
        }
        return SidebarSyncStatusDisplay(text: text, progress: progress, isWarning: isWarning, tapAction: .showDeletion)
    }

    /// "Uploading 3 conversations", "Downloading 12 conversations", or "Syncing 15 conversations" when both
    /// directions are active; `nil` when nothing is moving. Shared with the Settings > Data sync footer.
    static func transferText(uploading: Int, downloading: Int) -> String? {
        let up = max(0, uploading)
        let down = max(0, downloading)
        switch (up > 0, down > 0) {
        case (true, true):
            return String(localized: "Syncing \(up + down) conversations")
        case (true, false):
            return up == 1
                ? String(localized: "Uploading 1 conversation")
                : String(localized: "Uploading \(up) conversations")
        case (false, true):
            return down == 1
                ? String(localized: "Downloading 1 conversation")
                : String(localized: "Downloading \(down) conversations")
        case (false, false):
            return nil
        }
    }

    static func issueText(_ issue: SidebarSyncStatusInput.Issue) -> String {
        switch issue {
        case .storageFull: String(localized: "iCloud storage is full")
        case .notSignedIn: String(localized: "Not signed in to iCloud")
        case .iCloudDriveOff: String(localized: "iCloud Drive is off")
        case .readOnlyNewerFormat: String(localized: "Update FlowDown to make changes")
        }
    }
}

/// Remembers how many conversations the current transfer batch started with, so the row can show progress
/// like the Files app ("Syncing 448 items"). Resets when nothing is pending.
struct SidebarSyncTransferBaseline: Equatable {
    private(set) var total = 0

    /// Records the latest pending count and returns the batch total to draw a bar against, or `nil` when there
    /// is no meaningful total (nothing pending, or a single item).
    mutating func record(pending: Int) -> Int? {
        guard pending > 0 else {
            total = 0
            return nil
        }
        total = max(total, pending)
        return total > 1 ? total : nil
    }
}
