import Foundation
import Storage

/// The rows of `MigrationProgressPage`: the first two are about this device, the last one about the previous iCloud data. Those
/// of `DeletionPage` have the same names.
enum MigrationStepKind: Hashable, Sendable {
    case smallFiles
    case conversations
    case legacyCloud
    /// Of `DeletionPage` only.
    case check
    case device
    case previousCloud
    case iCloudData
    case deviceData

    var localizedTitle: String {
        switch self {
        case .smallFiles:
            String(localized: "Models, Templates, and Tools")
        case .conversations:
            String(localized: "Conversations (Migration Page)", defaultValue: "Conversations")
        case .legacyCloud:
            String(localized: "History")
        case .check:
            String(localized: "Check Old Data")
        case .device:
            String(localized: "This Device")
        case .previousCloud:
            String(localized: "Previous iCloud")
        case .iCloudData:
            String(localized: "iCloud Data")
        case .deviceData:
            String(localized: "Data on This Device")
        }
    }
}

/// How far a single row is.
enum MigrationStepStatus: Equatable, Sendable {
    case pending
    case running(detail: String?)
    case completed
    case skippedOffline
    case warning(count: Int)
}

struct MigrationStepItem: Equatable, Sendable {
    let kind: MigrationStepKind
    let status: MigrationStepStatus
    /// Draws a bar below the row while it is running. Only when the total is known.
    var fraction: Double?
    /// What came of it, beside the checkmark or the warning, or in place of "Waiting".
    var result: String?
}

/// The rows about one place, under its name.
struct MigrationStepGroup: Equatable, Sendable {
    enum Place: Hashable, Sendable {
        case device
        case previousCloud

        var localizedTitle: String {
            switch self {
            case .device: String(localized: "This Device")
            case .previousCloud: String(localized: "Previous iCloud")
            }
        }
    }

    let place: Place
    var items: [MigrationStepItem]
    var footer: String?
}

/// "Delete Old Data" on the finished page.
enum OldDataDeletion: Equatable, Sendable {
    case unavailable
    case offered
    /// Everything in it is moved once more, nothing is deleted yet.
    case checking
    case running
    case done

    var isUnderWay: Bool { self == .checking || self == .running }
}

/// Actions offered in the bottom `WelcomeActionBar` of `MigrationProgressPage`.
enum MigrationBarAction: Equatable, Sendable {
    case none
    case continueInBackground
    case getStarted
    case retryFailedItems
    case tryAgain
    case dismissLater
    /// Of `DeletionPage` only: opens the migration page.
    case migrateData
}

/// Button configuration for `MigrationProgressPage`'s bottom `WelcomeActionBar`.
struct MigrationActionBarState: Equatable, Sendable {
    let primaryTitle: String
    let isPrimaryEnabled: Bool
    let primaryAction: MigrationBarAction
    let secondaryTitle: String?
    let secondaryAction: MigrationBarAction
}

extension LegacyDatabaseDamage {
    /// Nil when conversations may be lost that nothing tells of.
    var unreadableCount: Int? { hasUnknownLoss ? nil : unreadableIds.count }

    /// What is said of a database. `unreadable`: how many conversations cannot be read, 0 also when that is not known.
    static func notes(unreadable: Int, isDamaged: Bool = true) -> [String] {
        let lost: String? = switch unreadable {
        case 0: nil
        case 1: String(localized: "1 conversation could not be read.")
        default: String(format: String(localized: "%d conversations could not be read."), unreadable)
        }
        return [lost, isDamaged ? String(localized: "This database is damaged. Some messages may be missing or incomplete.") : nil].compactMap(\.self)
    }
}

/// Pure, deterministic presentation model derived from `MigrationFlowSnapshot` for `MigrationProgressPage`.
struct MigrationProgressViewState: Equatable, Sendable {
    let title: String
    let subtitle: String
    let groups: [MigrationStepGroup]
    let deletion: OldDataDeletion
    let actionBar: MigrationActionBarState

    var steps: [MigrationStepItem] { groups.flatMap(\.items) }

    /// The keys "Update Paused", "All Set" and the like are from before the page said that the data moves; the catalog has what is
    /// shown, also in English.
    static func make(from snapshot: MigrationFlowSnapshot, deletion: OldDataDeletion = .unavailable) -> MigrationProgressViewState {
        var snapshot = snapshot
        // Nothing starts there.
        if snapshot.isAreaReadOnly, snapshot.progress.phase == .idle { snapshot.progress.phase = .stopped }
        let phase = snapshot.progress.phase
        let totalFailed = max(snapshot.totalFailedCount, snapshot.progress.failedCount)
        let isPaused = isPaused(snapshot, totalFailed: totalFailed)
        let damageNotes = snapshot.oldDatabaseDamage.map { LegacyDatabaseDamage.notes(unreadable: $0.unreadableCount ?? 0) }

        let title: String
        var subtitle: String
        switch phase {
        case .idle, .smallFiles, .pullingLegacyCloud, .conversations:
            title = String(localized: "Moving Your Data")
            subtitle = String(localized: "Data from the earlier version of FlowDown is being converted to the new format. The original data is not changed.")
        case .completed:
            if isPaused {
                title = String(localized: "Update Paused")
                subtitle = if snapshot.legacyCloudPullDeferred {
                    String(localized: "Check your internet connection and iCloud settings, then try again.")
                } else if snapshot.isWaitingForDownload, totalFailed == 0 {
                    String(localized: "Some conversations are still downloading from iCloud. The update continues automatically once they are here.")
                } else {
                    String(localized: "The update paused before finishing. You can try again now.")
                }
            } else if totalFailed == 1 {
                title = String(localized: "All Set")
                subtitle = String(localized: "Your original data is untouched. 1 item could not be updated and remains readable.")
            } else if totalFailed > 1 {
                title = String(localized: "All Set")
                subtitle = String(localized: "Your original data is untouched. \(totalFailed) items could not be updated and remain readable.")
            } else if let damageNotes {
                title = String(localized: "All Set")
                subtitle = damageNotes.joined(separator: "\n")
            } else {
                title = String(localized: "All Moved")
                subtitle = snapshot.showsLegacyCloudStep && snapshot.isHistoryLeftOut
                    ? String(localized: "The data on this device has been moved. Previous iCloud history has not been read. It will be read automatically after you sign in to iCloud and turn on iCloud Sync.")
                    : String(localized: "Everything from the earlier version is now in this version.")
            }
        case .stopped:
            title = String(localized: "Update Paused")
            subtitle = String(localized: "The update paused before finishing. You can try again now.")
        }

        var groups = [deviceGroup(snapshot)]
        if let damageNotes {
            if phase == .completed, !isPaused {
                if totalFailed > 0 { subtitle = ([subtitle] + damageNotes).joined(separator: "\n") }
            } else if [.completed, .stopped].contains(phase), isDeviceDone(snapshot) {
                // The page may not be opened again after this.
                groups[0].footer = (damageNotes + [groups[0].footer].compactMap(\.self)).joined(separator: "\n")
            }
        }
        if snapshot.showsLegacyCloudStep { groups.append(previousCloudGroup(snapshot)) }
        return MigrationProgressViewState(
            title: title,
            subtitle: subtitle,
            groups: groups,
            // It has to be asked for in Settings while something in the old data is nowhere else.
            deletion: phase == .completed && totalFailed == 0 && !isPaused && damageNotes == nil ? deletion : .unavailable,
            actionBar: actionBar(snapshot, totalFailed: totalFailed, isPaused: isPaused, isDeleting: deletion.isUnderWay),
        )
    }

    /// The run is over, but not the migration: the finishing button would end what is still to come.
    private static func isPaused(_ snapshot: MigrationFlowSnapshot, totalFailed: Int) -> Bool {
        snapshot.isUnfinished || snapshot.showsLegacyCloudStep && snapshot.legacyCloudPullDeferred && totalFailed == 0
    }

    private static func isDeviceDone(_ snapshot: MigrationFlowSnapshot) -> Bool {
        snapshot.conversationsCompleted || snapshot.isDeviceGoneThrough || snapshot.progress.phase == .completed
    }

    // The numbers go up all the time: without grouping separators, like the counts with a bar.

    private static func deviceGroup(_ snapshot: MigrationFlowSnapshot) -> MigrationStepGroup {
        let phase = snapshot.progress.phase
        let smallFilesStatus: MigrationStepStatus = if phase == .smallFiles, !snapshot.isMovingPulledHistory {
            .running(detail: nil)
        } else if snapshot.smallFilesCompleted || snapshot.isDeviceGoneThrough || [.pullingLegacyCloud, .conversations, .completed].contains(phase) {
            snapshot.smallFileFailedCount > 0 || snapshot.oldDatabaseDamage?.isUnreadable == true
                ? .warning(count: snapshot.smallFileFailedCount) : .completed
        } else if phase == .stopped, snapshot.smallFileFailedCount > 0 {
            .warning(count: snapshot.smallFileFailedCount)
        } else {
            .pending
        }

        let lost = snapshot.oldDatabaseDamage?.unreadableCount ?? 0
        var conversations: MigrationStepItem
        if phase == .conversations, !snapshot.isMovingPulledHistory {
            conversations = counted(.conversations, snapshot.progress)
        } else if isDeviceDone(snapshot), snapshot.conversationFailedCount + lost > 0 {
            conversations = failed(.conversations, snapshot.conversationFailedCount + lost, of: snapshot.deviceConversationTotal.map { $0 + lost })
        } else if isDeviceDone(snapshot) {
            conversations = MigrationStepItem(kind: .conversations, status: snapshot.oldDatabaseDamage == nil ? .completed : .warning(count: 0))
            conversations.result = snapshot.deviceConversationCount.flatMap { count in
                count <= 0
                    ? snapshot.oldDatabaseDamage == nil ? String(localized: "Nothing to move") : nil
                    : String(format: String(localized: "Conversation Count (Migration Page)", defaultValue: "%lld"), count)
            }
        } else if phase == .stopped, snapshot.conversationFailedCount > 0 {
            conversations = MigrationStepItem(kind: .conversations, status: .warning(count: snapshot.conversationFailedCount))
        } else {
            conversations = MigrationStepItem(kind: .conversations, status: .pending)
        }

        let deleted = phase == .completed ? snapshot.deletedConversationCount : 0
        let footer: String? = if deleted <= 0 {
            nil
        } else if deleted == 1 {
            String(localized: "1 more was deleted on this or another device and was not moved again.")
        } else {
            String(format: String(localized: "%lld more were deleted on this or another device and were not moved again."), deleted)
        }
        return MigrationStepGroup(
            place: .device,
            items: [MigrationStepItem(kind: .smallFiles, status: smallFilesStatus), conversations],
            footer: footer,
        )
    }

    private static func previousCloudGroup(_ snapshot: MigrationFlowSnapshot) -> MigrationStepGroup {
        let phase = snapshot.progress.phase
        let isMoving = snapshot.isMovingPulledHistory && (phase == .smallFiles || phase == .conversations)
        var item: MigrationStepItem
        if phase == .pullingLegacyCloud {
            item = MigrationStepItem(kind: .legacyCloud, status: .running(detail: itemsRead(snapshot.progress.completed)))
        } else if isMoving {
            item = phase == .conversations
                ? counted(.legacyCloud, snapshot.progress)
                : MigrationStepItem(kind: .legacyCloud, status: .running(detail: nil))
        } else if phase == .idle {
            item = MigrationStepItem(kind: .legacyCloud, status: .pending)
        } else if snapshot.legacyCloudPullDeferred {
            item = MigrationStepItem(kind: .legacyCloud, status: .skippedOffline)
        } else if snapshot.legacyCloudPullCompleted || phase == .completed, snapshot.addedConversationFailedCount > 0 {
            item = failed(.legacyCloud, snapshot.addedConversationFailedCount, of: snapshot.addedConversationTotal)
        } else if snapshot.isHistoryLeftOut {
            item = MigrationStepItem(kind: .legacyCloud, status: .pending, result: String(localized: "Not read"))
        } else if snapshot.legacyCloudPullCompleted || phase == .completed {
            item = MigrationStepItem(kind: .legacyCloud, status: .completed)
            item.result = snapshot.addedConversationCount.map { count in
                if count <= 0 { return String(localized: "Nothing new") }
                return count == 1
                    ? String(localized: "1 conversation added")
                    : String(format: String(localized: "%lld conversations added"), count)
            }
        } else {
            item = MigrationStepItem(kind: .legacyCloud, status: .pending)
        }
        // It says that the conversations of this device are ready.
        let explains = isDeviceDone(snapshot) && (phase == .pullingLegacyCloud || isMoving)
        return MigrationStepGroup(
            place: .previousCloud,
            items: [item],
            footer: explains
                ? String(localized: "Older conversations from your other devices are being added. How long this takes depends on your connection and how much history there is. Conversations on this device are ready, so you don't have to wait here.")
                : nil,
        )
    }

    /// Of the old iCloud history. Nil before the first one.
    static func itemsRead(_ count: Int) -> String? {
        guard count > 0 else { return nil }
        return count == 1 ? String(localized: "1 item read") : String(format: String(localized: "%lld items read"), count)
    }

    /// "309 / 312", or only how many failed when nobody knows of how many.
    private static func failed(_ kind: MigrationStepKind, _ count: Int, of total: Int?) -> MigrationStepItem {
        var item = MigrationStepItem(kind: kind, status: .warning(count: count))
        if let total, total >= count { item.result = "\(total - count) / \(total)" }
        return item
    }

    private static func counted(_ kind: MigrationStepKind, _ progress: MigrationProgress) -> MigrationStepItem {
        guard progress.total > 0 else { return MigrationStepItem(kind: kind, status: .running(detail: nil)) }
        let completed = min(max(0, progress.completed), progress.total)
        return MigrationStepItem(
            kind: kind,
            status: .running(detail: "\(completed) / \(progress.total)"),
            fraction: progress.fractionCompleted,
        )
    }

    private static func actionBar(
        _ snapshot: MigrationFlowSnapshot, totalFailed: Int, isPaused: Bool, isDeleting: Bool,
    ) -> MigrationActionBarState {
        let finish = snapshot.isFirstUpgrade ? String(localized: "Get Started") : String(localized: "Done")
        switch snapshot.progress.phase {
        case .idle, .smallFiles:
            // Before that the conversation list is not there yet.
            guard snapshot.smallFilesCompleted || snapshot.isDeviceGoneThrough && snapshot.isMovingPulledHistory else {
                return MigrationActionBarState(
                    primaryTitle: String(localized: "Updating…"),
                    isPrimaryEnabled: false,
                    primaryAction: .none,
                    secondaryTitle: nil,
                    secondaryAction: .none,
                )
            }
            fallthrough
        case .pullingLegacyCloud, .conversations:
            return MigrationActionBarState(
                primaryTitle: String(localized: "Continue in Background"),
                isPrimaryEnabled: true,
                primaryAction: .continueInBackground,
                secondaryTitle: nil,
                secondaryAction: .none,
            )
        case .completed:
            if isPaused {
                return MigrationActionBarState(
                    primaryTitle: String(localized: "Try Again"),
                    isPrimaryEnabled: true,
                    primaryAction: .tryAgain,
                    secondaryTitle: String(localized: "Later"),
                    secondaryAction: .dismissLater,
                )
            } else if totalFailed > 0 {
                return MigrationActionBarState(
                    primaryTitle: String(localized: "Retry Unupdated Items"),
                    isPrimaryEnabled: true,
                    primaryAction: .retryFailedItems,
                    secondaryTitle: finish,
                    secondaryAction: .getStarted,
                )
            }
            // It goes on without the page, like a migration.
            return MigrationActionBarState(
                primaryTitle: isDeleting ? String(localized: "Continue in Background") : finish,
                isPrimaryEnabled: true,
                primaryAction: isDeleting ? .continueInBackground : .getStarted,
                secondaryTitle: nil,
                secondaryAction: .none,
            )
        case .stopped:
            return MigrationActionBarState(
                primaryTitle: String(localized: "Try Again"),
                isPrimaryEnabled: true,
                primaryAction: .tryAgain,
                secondaryTitle: String(localized: "Later"),
                secondaryAction: .dismissLater,
            )
        }
    }
}

#if DEBUG
    /// Debug-only deterministic preview fixtures used for simulator visual verification.
    enum MigrationFlowPreviewScenario: String {
        static let environmentKey = "FLOWDOWN_MIGRATION_PREVIEW"

        case intro
        case progress
        /// Reads the previous iCloud history; `counting` with the number going up.
        case reading, counting
        case writing
        case complete
        case nothingNew = "nothing-new"
        case notRead = "not-read"
        case deletedByYou = "deleted-by-you"
        case checking, deleting
        case partialFailure = "partial-failure"
        case paused
        case offlineComplete = "offline-complete"
        case offlineReimport = "offline-reimport"
        case backgroundBanner = "background-banner"

        static var current: MigrationFlowPreviewScenario? {
            guard let raw = ProcessInfo.processInfo.environment[environmentKey] else { return nil }
            return MigrationFlowPreviewScenario(rawValue: raw)
        }

        var snapshot: MigrationFlowSnapshot {
            switch self {
            case .intro:
                MigrationFlowSnapshot(
                    progress: MigrationProgress(phase: .idle, completed: 0, total: 0, failedCount: 0),
                    showsLegacyCloudStep: false,
                )
            case .progress, .backgroundBanner:
                MigrationFlowSnapshot(
                    progress: MigrationProgress(phase: .conversations, completed: 128, total: 312),
                    smallFilesCompleted: true,
                    showsLegacyCloudStep: true,
                )
            case .reading, .counting:
                Self.reading(self == .reading ? 3335 : 0)
            case .writing:
                MigrationFlowSnapshot(
                    progress: MigrationProgress(phase: .conversations, completed: 12, total: 46),
                    smallFilesCompleted: true,
                    conversationsCompleted: true,
                    showsLegacyCloudStep: true,
                    legacyCloudPullCompleted: true,
                    deviceConversationCount: 312,
                    isMovingPulledHistory: true,
                )
            case .complete, .checking, .deleting:
                Self.finished(device: 312, added: 46)
            case .nothingNew:
                Self.finished(device: 0, added: 0)
            case .notRead:
                MigrationFlowSnapshot(
                    progress: MigrationProgress(phase: .completed, completed: 312, total: 312),
                    smallFilesCompleted: true,
                    conversationsCompleted: true,
                    showsLegacyCloudStep: true,
                    isHistoryLeftOut: true,
                    deviceConversationCount: 312,
                )
            case .deletedByYou:
                Self.finished(device: 309, added: 46, deleted: 3)
            case .partialFailure:
                MigrationFlowSnapshot(
                    progress: MigrationProgress(phase: .completed, completed: 40, total: 42, failedCount: 2),
                    smallFilesCompleted: true,
                    conversationsCompleted: true,
                    showsLegacyCloudStep: true,
                    legacyCloudPullDeferred: false,
                    legacyCloudPullCompleted: true,
                    updatedConversationCount: 40,
                    smallFileFailedCount: 0,
                    conversationFailedCount: 2,
                    totalFailedCount: 2,
                    deviceConversationTotal: 42,
                )
            case .paused:
                MigrationFlowSnapshot(
                    progress: MigrationProgress(phase: .stopped, completed: 18, total: 42, failedCount: 0),
                    smallFilesCompleted: true,
                    conversationsCompleted: false,
                    showsLegacyCloudStep: false,
                    updatedConversationCount: 18,
                )
            case .offlineComplete:
                MigrationFlowSnapshot(
                    progress: MigrationProgress(phase: .completed, completed: 15, total: 15, failedCount: 0),
                    smallFilesCompleted: true,
                    conversationsCompleted: true,
                    showsLegacyCloudStep: true,
                    legacyCloudPullDeferred: true,
                    legacyCloudPullCompleted: false,
                    updatedConversationCount: 15,
                    isUnfinished: true,
                    deviceConversationCount: 15,
                    isFirstUpgrade: true,
                )
            case .offlineReimport:
                MigrationFlowSnapshot(
                    progress: MigrationProgress(phase: .completed),
                    smallFilesCompleted: true,
                    conversationsCompleted: true,
                    showsLegacyCloudStep: true,
                    legacyCloudPullDeferred: true,
                    isReimportMode: true,
                    deviceConversationCount: 312,
                )
            }
        }

        static func reading(_ count: Int) -> MigrationFlowSnapshot {
            MigrationFlowSnapshot(
                progress: MigrationProgress(phase: .pullingLegacyCloud, completed: count),
                smallFilesCompleted: true,
                conversationsCompleted: true,
                showsLegacyCloudStep: true,
                deviceConversationCount: 312,
            )
        }

        private static func finished(device: Int, added: Int, deleted: Int = 0) -> MigrationFlowSnapshot {
            MigrationFlowSnapshot(
                progress: MigrationProgress(phase: .completed, completed: device, total: device),
                smallFilesCompleted: true,
                conversationsCompleted: true,
                showsLegacyCloudStep: true,
                legacyCloudPullCompleted: true,
                deviceConversationCount: device,
                addedConversationCount: added,
                deletedConversationCount: deleted,
            )
        }

        /// "Delete Old Data" in this state, which never touches anything.
        var deletion: OldDataDeletion {
            switch self {
            case .complete, .nothingNew, .deletedByYou: .offered
            case .checking: .checking
            case .deleting: .running
            default: .unavailable
            }
        }
    }
#endif
