import Foundation
import Storage

/// Step identifiers shown in the `.insetGrouped` checklist on `MigrationProgressPage`.
enum MigrationStepKind: Hashable, Sendable {
    case smallFiles
    case legacyCloud
    case conversations

    var localizedTitle: String {
        switch self {
        case .smallFiles:
            String(localized: "Models, Templates, and Tools")
        case .legacyCloud:
            String(localized: "Previous iCloud History")
        case .conversations:
            String(localized: "Conversations")
        }
    }
}

/// Real trailing status indicator for a single step row (zero decorative leading icons, zero middle dots).
enum MigrationStepStatus: Equatable, Sendable {
    case pending
    case running(detail: String?)
    case completed
    case skippedOffline
    case warning(count: Int)
}

/// One row in `MigrationProgressPage`'s `.insetGrouped` checklist.
struct MigrationStepItem: Equatable, Sendable {
    let kind: MigrationStepKind
    let title: String
    let status: MigrationStepStatus
}

/// Progress indicator display mode for the top header of `MigrationProgressPage`.
enum MigrationProgressIndicator: Equatable, Sendable {
    case hidden
    case indeterminate
    case determinate(fraction: Double, countText: String?)
}

/// Actions offered in the bottom `WelcomeActionBar` of `MigrationProgressPage`.
enum MigrationBarAction: Equatable, Sendable {
    case none
    case continueInBackground
    case getStarted
    case retryFailedItems
    case tryAgain
    case dismissLater
}

/// Button configuration for `MigrationProgressPage`'s bottom `WelcomeActionBar`.
struct MigrationActionBarState: Equatable, Sendable {
    let primaryTitle: String
    let isPrimaryEnabled: Bool
    let primaryAction: MigrationBarAction
    let secondaryTitle: String?
    let secondaryAction: MigrationBarAction
}

/// Pure, deterministic presentation model derived from `MigrationFlowSnapshot` for `MigrationProgressPage`.
struct MigrationProgressViewState: Equatable, Sendable {
    let title: String
    let subtitle: String
    let indicator: MigrationProgressIndicator
    let steps: [MigrationStepItem]
    let actionBar: MigrationActionBarState

    static func make(from snapshot: MigrationFlowSnapshot) -> MigrationProgressViewState {
        let phase = snapshot.progress.phase
        let total = max(0, snapshot.progress.total)
        let completed = min(max(0, snapshot.progress.completed), total)
        let totalFailed = max(snapshot.totalFailedCount, snapshot.progress.failedCount)
        let isPaused = snapshot.isUnfinished || snapshot.isReimportMode && snapshot.legacyCloudPullDeferred && totalFailed == 0

        let title: String
        let subtitle: String
        let indicator: MigrationProgressIndicator

        switch phase {
        case .idle, .smallFiles:
            title = String(localized: "Updating Data")
            subtitle = String(localized: "Updating models, templates, and tools.")
            if phase == .smallFiles, total > 0 {
                indicator = .determinate(fraction: snapshot.progress.fractionCompleted, countText: "\(completed) / \(total)")
            } else {
                indicator = .indeterminate
            }
        case .pullingLegacyCloud:
            title = String(localized: "Updating Data")
            subtitle = String(localized: "Reading history from previous iCloud sync.")
            indicator = .indeterminate
        case .conversations:
            title = String(localized: "Updating Data")
            subtitle = String(localized: "Updating your conversations. You can wait here or continue in the background.")
            if total > 0 {
                indicator = .determinate(fraction: snapshot.progress.fractionCompleted, countText: "\(completed) / \(total)")
            } else {
                indicator = .indeterminate
            }
        case .completed:
            if isPaused {
                title = String(localized: "Update Paused")
                subtitle = snapshot.legacyCloudPullDeferred
                    ? String(localized: "Check your internet connection and iCloud settings, then try again.")
                    : String(localized: "The update paused before finishing. You can try again now.")
                indicator = .hidden
            } else {
                title = String(localized: "All Set")
                if totalFailed == 1 {
                    subtitle = String(localized: "Your original data is untouched. 1 item could not be updated and remains readable.")
                } else if totalFailed > 1 {
                    subtitle = String(localized: "Your original data is untouched. \(totalFailed) items could not be updated and remain readable.")
                } else if snapshot.updatedConversationCount == 1 {
                    subtitle = String(localized: "Updated 1 conversation. All your data is ready.")
                } else if snapshot.updatedConversationCount > 1 {
                    subtitle = String(localized: "Updated \(snapshot.updatedConversationCount) conversations. All your data is ready.")
                } else {
                    subtitle = String(localized: "All your data is ready.")
                }
                indicator = .determinate(fraction: 1.0, countText: nil)
            }
        case .stopped:
            title = String(localized: "Update Paused")
            subtitle = String(localized: "The update paused before finishing. You can try again now.")
            if total > 0 {
                indicator = .determinate(fraction: snapshot.progress.fractionCompleted, countText: "\(completed) / \(total)")
            } else {
                indicator = .hidden
            }
        }

        var steps: [MigrationStepItem] = []

        // Step 1: Models, Templates, and Tools
        let smallFilesStatus: MigrationStepStatus = if phase == .smallFiles {
            .running(detail: nil)
        } else if snapshot.smallFilesCompleted || phase == .pullingLegacyCloud || phase == .conversations || phase == .completed {
            snapshot.smallFileFailedCount > 0 ? .warning(count: snapshot.smallFileFailedCount) : .completed
        } else if phase == .stopped, snapshot.smallFileFailedCount > 0 {
            .warning(count: snapshot.smallFileFailedCount)
        } else {
            .pending
        }
        steps.append(MigrationStepItem(kind: .smallFiles, title: MigrationStepKind.smallFiles.localizedTitle, status: smallFilesStatus))

        // Step 2: Previous iCloud History (shown only when legacy cloud pull is relevant)
        if snapshot.showsLegacyCloudStep {
            let cloudStatus: MigrationStepStatus = if phase == .pullingLegacyCloud {
                .running(detail: nil)
            } else if snapshot.legacyCloudPullDeferred {
                .skippedOffline
            } else if snapshot.legacyCloudPullCompleted || phase == .completed {
                .completed
            } else if phase == .conversations {
                .completed
            } else {
                .pending
            }
            steps.append(MigrationStepItem(kind: .legacyCloud, title: MigrationStepKind.legacyCloud.localizedTitle, status: cloudStatus))
        }

        // Step 3: Conversations. Steps run in order (models, templates, and tools -> previous iCloud history ->
        // conversations): while the earlier steps are still running, conversations stay pending even when an earlier
        // run already migrated the local ones, because the pull may bring more conversations and deletions to migrate.
        let conversationsStatus: MigrationStepStatus = if phase == .conversations {
            .running(detail: total > 0 ? "\(completed) / \(total)" : nil)
        } else if phase == .pullingLegacyCloud || phase == .smallFiles {
            .pending
        } else if snapshot.conversationsCompleted || phase == .completed {
            snapshot.conversationFailedCount > 0 ? .warning(count: snapshot.conversationFailedCount) : .completed
        } else if phase == .stopped, snapshot.conversationFailedCount > 0 {
            .warning(count: snapshot.conversationFailedCount)
        } else {
            .pending
        }
        steps.append(MigrationStepItem(kind: .conversations, title: MigrationStepKind.conversations.localizedTitle, status: conversationsStatus))

        // Action bar state
        let actionBar: MigrationActionBarState
        switch phase {
        case .idle, .smallFiles:
            actionBar = MigrationActionBarState(
                primaryTitle: String(localized: "Updating…"),
                isPrimaryEnabled: false,
                primaryAction: .none,
                secondaryTitle: nil,
                secondaryAction: .none,
            )
        case .pullingLegacyCloud, .conversations:
            actionBar = MigrationActionBarState(
                primaryTitle: String(localized: "Updating…"),
                isPrimaryEnabled: false,
                primaryAction: .none,
                secondaryTitle: String(localized: "Continue in Background"),
                secondaryAction: .continueInBackground,
            )
        case .completed:
            if isPaused {
                actionBar = MigrationActionBarState(
                    primaryTitle: String(localized: "Try Again"),
                    isPrimaryEnabled: true,
                    primaryAction: .tryAgain,
                    secondaryTitle: String(localized: "Later"),
                    secondaryAction: .dismissLater,
                )
            } else if totalFailed > 0 {
                actionBar = MigrationActionBarState(
                    primaryTitle: String(localized: "Retry Unupdated Items"),
                    isPrimaryEnabled: true,
                    primaryAction: .retryFailedItems,
                    secondaryTitle: String(localized: "Get Started"),
                    secondaryAction: .getStarted,
                )
            } else {
                actionBar = MigrationActionBarState(
                    primaryTitle: String(localized: "Get Started"),
                    isPrimaryEnabled: true,
                    primaryAction: .getStarted,
                    secondaryTitle: nil,
                    secondaryAction: .none,
                )
            }
        case .stopped:
            actionBar = MigrationActionBarState(
                primaryTitle: String(localized: "Try Again"),
                isPrimaryEnabled: true,
                primaryAction: .tryAgain,
                secondaryTitle: snapshot.smallFilesCompleted ? String(localized: "Later") : nil,
                secondaryAction: snapshot.smallFilesCompleted ? .dismissLater : .none,
            )
        }

        return MigrationProgressViewState(
            title: title,
            subtitle: subtitle,
            indicator: indicator,
            steps: steps,
            actionBar: actionBar,
        )
    }
}

#if DEBUG
    /// Debug-only deterministic preview fixtures used for simulator visual verification.
    enum MigrationFlowPreviewScenario: String {
        static let environmentKey = "FLOWDOWN_MIGRATION_PREVIEW"

        case intro
        case progress
        case complete
        case partialFailure = "partial-failure"
        case paused
        case offlineComplete = "offline-complete"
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
                    progress: MigrationProgress(phase: .conversations, completed: 128, total: 300, failedCount: 0),
                    smallFilesCompleted: true,
                    conversationsCompleted: false,
                    showsLegacyCloudStep: true,
                    legacyCloudPullDeferred: false,
                    legacyCloudPullCompleted: true,
                    updatedConversationCount: 128,
                )
            case .complete:
                MigrationFlowSnapshot(
                    progress: MigrationProgress(phase: .completed, completed: 42, total: 42, failedCount: 0),
                    smallFilesCompleted: true,
                    conversationsCompleted: true,
                    showsLegacyCloudStep: true,
                    legacyCloudPullDeferred: false,
                    legacyCloudPullCompleted: true,
                    updatedConversationCount: 42,
                )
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
                )
            }
        }
    }
#endif
