import CloudKit
import Combine
import Foundation
import os
import Storage
import UIKit

/// User-facing live iCloud Sync status for FlowDown 6.0 (step 3, commit 6; mapping section 2 shared rules;
/// Ato 5711 item 3; Ato 5795 reminders 4-5).
enum DataAreaSyncStatus: Equatable, Sendable {
    case syncOff
    case switching
    case notSignedIn
    case iCloudDriveDisabled
    case readOnlyNewerFormat(version: Int?)
    case storageFull
    case downloading(count: Int)
    /// Items on this device that still have to go into iCloud.
    case uploading(count: Int)
    case synced

    var iconName: String {
        switch self {
        case .syncOff: "iphone"
        case .switching: "arrow.triangle.2.circlepath.icloud"
        case .notSignedIn: "icloud.slash"
        case .iCloudDriveDisabled: "exclamationmark.icloud"
        case .readOnlyNewerFormat: "lock.icloud"
        case .storageFull: "exclamationmark.icloud"
        case .downloading: "icloud.and.arrow.down"
        case .uploading: "icloud.and.arrow.up"
        case .synced: "checkmark.icloud"
        }
    }

    /// The case, in the log.
    var logName: String {
        switch self {
        case .syncOff: "syncOff"
        case .switching: "switching"
        case .notSignedIn: "notSignedIn"
        case .iCloudDriveDisabled: "iCloudDriveDisabled"
        case .readOnlyNewerFormat: "readOnlyNewerFormat"
        case .storageFull: "storageFull"
        case .downloading: "downloading"
        case .uploading: "uploading"
        case .synced: "synced"
        }
    }

    var isWarning: Bool {
        switch self {
        case .notSignedIn, .iCloudDriveDisabled, .readOnlyNewerFormat, .storageFull:
            true
        case .syncOff, .switching, .downloading, .uploading, .synced:
            false
        }
    }

    var opensSystemSettingsOnTap: Bool {
        switch self {
        case .notSignedIn, .iCloudDriveDisabled:
            true
        default:
            false
        }
    }

    var localizedValue: String {
        switch self {
        case .syncOff: String(localized: "Off")
        case .switching: String(localized: "Updating...")
        case .notSignedIn: String(localized: "Not Signed In")
        case .iCloudDriveDisabled: String(localized: "iCloud Drive Off")
        case .readOnlyNewerFormat: String(localized: "Read Only")
        case .storageFull: String(localized: "Storage Full")
        case .downloading: String(localized: "Downloading")
        case .uploading: String(localized: "Updating...")
        case .synced: String(localized: "On")
        }
    }

    var localizedDescription: String {
        switch self {
        case .syncOff:
            String(localized: "Stored only on this device.")
        case .switching:
            String(localized: "Updating iCloud Sync...")
        case .notSignedIn:
            String(localized: "Not signed in to iCloud. Data is stored only on this device.")
        case .iCloudDriveDisabled:
            String(localized: "Turn on iCloud Drive in system Settings to sync your data.")
        case .readOnlyNewerFormat:
            String(localized: "Your data was created by a newer version of FlowDown. Update the app to make changes.")
        case .storageFull:
            String(localized: "iCloud storage is full. New changes stay on this device.")
        case .downloading:
            String(localized: "Downloading from iCloud...")
        case let .uploading(count):
            String(localized: "\(SidebarSyncStatusModel.transferText(uploading: count, downloading: 0) ?? "").")
        case .synced:
            String(localized: "Up to date with iCloud.")
        }
    }
}

/// Conversations currently moving between this device and iCloud on the active iCloud data area.
///
/// Display only (sidebar status row and the Settings > Data sync footer). Uploads come from `NSMetadataQuery`
/// (`NSMetadataUbiquitousItemIsUploadedKey`, via `DataAreaUploadActivityTracker`); downloads are the listed
/// conversations whose package is not downloaded yet (`ConversationManager.downloadingConversationCount`).
struct DataAreaSyncTransfer: Equatable, Sendable {
    var uploadingConversations: Int
    var downloadingConversations: Int

    static let idle = DataAreaSyncTransfer(uploadingConversations: 0, downloadingConversations: 0)

    init(uploadingConversations: Int, downloadingConversations: Int) {
        self.uploadingConversations = max(0, uploadingConversations)
        self.downloadingConversations = max(0, downloadingConversations)
    }

    var pendingCount: Int { uploadingConversations + downloadingConversations }
    var isIdle: Bool { pendingCount == 0 }
}

/// Counts of unreadable files across all four 6.0 file categories (mapping 2.4 item 6; Ato 5795 reminder 4).
struct DataAreaUnreadableSummary: Equatable, Sendable {
    var conversations: Int
    var models: Int
    var mcpServers: Int
    var templates: Int

    static let empty = DataAreaUnreadableSummary(conversations: 0, models: 0, mcpServers: 0, templates: 0)

    var totalCount: Int { conversations + models + mcpServers + templates }
    var isEmpty: Bool { totalCount == 0 }

    /// Plain localized summary with zero middle-dot joiners (` · `).
    var localizedDescription: String {
        var lines: [String] = []
        if conversations == 1 {
            lines.append(String(localized: "1 conversation could not be read."))
        } else if conversations > 1 {
            lines.append(String(format: String(localized: "%d conversations could not be read."), conversations))
        }
        if models == 1 {
            lines.append(String(localized: "1 model configuration could not be read."))
        } else if models > 1 {
            lines.append(String(format: String(localized: "%d model configurations could not be read."), models))
        }
        if mcpServers == 1 {
            lines.append(String(localized: "1 MCP server configuration could not be read."))
        } else if mcpServers > 1 {
            lines.append(String(format: String(localized: "%d MCP server configurations could not be read."), mcpServers))
        }
        if templates == 1 {
            lines.append(String(localized: "1 template could not be read."))
        } else if templates > 1 {
            lines.append(String(format: String(localized: "%d templates could not be read."), templates))
        }
        return lines.joined(separator: "\n")
    }
}

/// Live `@MainActor` status monitor for FlowDown 6.0 iCloud Sync (step 3, commit 6).
///
/// Never blocks the main thread: environment lookups and `CKContainer.accountStatus()` probing run off-main in
/// background tasks, and updates publish via Combine subjects (`status` and `unreadableSummary`).
@MainActor
final class DataAreaSyncStatusMonitor {
    static let shared = DataAreaSyncStatusMonitor()

    let status = CurrentValueSubject<DataAreaSyncStatus, Never>(.syncOff)
    let unreadableSummary = CurrentValueSubject<DataAreaUnreadableSummary, Never>(.empty)
    /// Conversation upload/download counts for the active iCloud data area (`.idle` otherwise).
    let transfer = CurrentValueSubject<DataAreaSyncTransfer, Never>(.idle)

    /// Injectable probes for deterministic unit testing without live iCloud or CloudKit entitlements.
    var syncEnabledProvider: @Sendable () -> Bool = { SyncSettings.isSyncEnabled }
    var activeAreaProvider: @Sendable () -> (any DataArea)? = {
        SmallFilesCoordinator.shared.activeArea ?? FDConvDataArea.activeArea
    }
    var environmentProvider: @Sendable (Bool) -> DataAreaEnvironment = { syncEnabled in
        FDConvDataArea.currentEnvironment(syncEnabled: syncEnabled)
    }
    var accountStatusProbe: (@Sendable () async -> CKAccountStatus?)?
    var quotaTracker: DataAreaStorageQuotaTracker = .shared
    var downloadingCountProvider: (@MainActor () -> Int)?
    var uploadingConversationCountProvider: (@MainActor (any DataArea) -> Int)?
    var downloadingConversationCountProvider: (@MainActor () -> Int)?
    var unreadableSummaryProvider: (@MainActor () -> DataAreaUnreadableSummary)?
    var autoSwitchHandler: @Sendable () async -> Void = {
        await DataAreaSwitchCoordinator.shared.handleAccountIdentityChange()
    }

    private var isStarted = false
    private var isSwitching = false
    private var refreshGeneration = 0
    private var lastForegroundRefreshAt: Date?
    /// What the log said last: `didBecomeActive` also follows an alert or Control Center.
    private var isLoggedActive = false
    private var autoSwitchTask: Task<Void, Never>?
    private var cancellables: Set<AnyCancellable> = []

    private init() {}

    /// Installs notification and manager observers idempotently and kicks off an off-main refresh.
    func start() {
        guard !isStarted else { return }
        isStarted = true
        let center = NotificationCenter.default

        // Upload counts change as `NSMetadataQuery` reports progress; only the transfer counts need refreshing.
        center.publisher(for: DataAreaUploadActivityTracker.didChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateTransfer() }
            .store(in: &cancellables)

        for name in [
            DataAreaStorageQuotaTracker.didChangeNotification,
            DataAreaSetup.rootDidChange,
            DataAreaSetup.readOnly,
        ] {
            center.publisher(for: name)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.refresh() }
                .store(in: &cancellables)
        }

        // `didBecomeActive` frequently fires milliseconds after `willEnterForeground`; skip duplicate probes.
        center.publisher(for: UIApplication.didBecomeActiveNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.handleDidBecomeActive() }
            .store(in: &cancellables)

        // Returning to foreground after toggling iCloud Drive in System Settings may not emit
        // `.NSUbiquityIdentityDidChange`: run a serialized check (no-op if unchanged) plus a full refresh
        // (Ato 5807 High 3).
        center.publisher(for: UIApplication.willEnterForegroundNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.handleWillEnterForeground() }
            .store(in: &cancellables)

        // For the log, as what other devices wrote arrives late in the background. At once: the app may be suspended right after.
        center.publisher(for: UIApplication.didEnterBackgroundNotification)
            .sink { [weak self] _ in self?.noteActive(false) }
            .store(in: &cancellables)
        status.map(\.logName).removeDuplicates().dropFirst()
            .sink { SyncLog.info("status shown: \($0)") }
            .store(in: &cancellables)

        // Manager list updates use a debounced lightweight refresh (unreadable counts + `.synced` <-> `.downloading`
        // when already active on iCloud) so routine chat/model edits never spawn ubiquity or CKAccountStatus probes
        // (Ato 5807 Medium 1).
        Publishers.Merge5(
            ConversationManager.shared.conversations.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            ModelManager.shared.cloudModels.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            MCPService.shared.servers.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            ChatTemplateManager.shared.$templates.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            SubscriptionAccountStore.shared.accounts.dropFirst().map { _ in () }.eraseToAnyPublisher(),
        )
        .debounce(for: .milliseconds(100), scheduler: DispatchQueue.main)
        .sink { [weak self] _ in self?.refreshCountsOnly() }
        .store(in: &cancellables)

        refresh()
    }

    func setSwitching(_ switching: Bool, triggerRefresh: Bool = true) {
        isSwitching = switching
        updateTransfer()
        if switching {
            refreshGeneration += 1
            if status.value != .switching {
                status.send(.switching)
            }
        } else if triggerRefresh {
            refresh()
        }
    }

    /// Lightweight main-actor refresh triggered by manager list updates: updates unreadable counts and (ONLY when
    /// already active on an iCloud data area) toggles `.synced` <-> `.downloading(count:)` without spawning
    /// `Task.detached` container lookups or `CKContainer.accountStatus()` probes (Ato 5807 Medium 1).
    func refreshCountsOnly() {
        updateUnreadableSummary()
        let downloadingConversations = downloadingConversationCountProvider?()
            ?? ConversationManager.shared.downloadingConversationCount
        updateTransfer(precomputedDownloadingConversations: downloadingConversations)
        guard !isSwitching, syncEnabledProvider() else { return }
        guard let activeArea = activeAreaProvider(), activeArea.kind == .iCloud else {
            return
        }
        if case .readOnly = activeArea.access { return }
        if quotaTracker.isStorageFull(for: activeArea) { return }
        let downloadingCount = currentDownloadingCount(precomputedDownloadingConversations: downloadingConversations)
        let waitingCount = DataAreaSwitchCoordinator.shared.waitingMoveCount(for: activeArea)
        let next: DataAreaSyncStatus = downloadingCount > 0
            ? .downloading(count: downloadingCount) : waitingCount > 0 ? .uploading(count: waitingCount) : .synced
        if status.value != next {
            status.send(next)
        }
        if waitingCount > 0 { DataAreaSwitchCoordinator.shared.continueMoveAfterDownloads() }
    }

    /// Triggers an asynchronous refresh without blocking the main thread.
    func refresh() {
        updateUnreadableSummary()
        updateTransfer()
        if isSwitching {
            if status.value != .switching { status.send(.switching) }
            return
        }
        refreshGeneration += 1
        let gen = refreshGeneration
        Task { [weak self] in
            guard let self else { return }
            let computed = await computeStatus()
            guard refreshGeneration == gen, !isSwitching else { return }
            if status.value != computed {
                status.send(computed)
            }
        }
    }

    /// Computes and publishes the latest status and unreadable counts, awaiting off-main probes.
    @discardableResult
    func refreshNow() async -> DataAreaSyncStatus {
        updateUnreadableSummary()
        updateTransfer()
        if isSwitching {
            if status.value != .switching { status.send(.switching) }
            return .switching
        }
        refreshGeneration += 1
        let gen = refreshGeneration
        let computed = await computeStatus()
        if refreshGeneration == gen, !isSwitching, status.value != computed {
            status.send(computed)
        }
        return status.value
    }

    /// Restores production providers and default state (tests).
    func resetForTesting() {
        isStarted = false
        cancellables.removeAll()
        autoSwitchTask?.cancel()
        autoSwitchTask = nil
        isSwitching = false
        refreshGeneration += 1
        lastForegroundRefreshAt = nil
        isLoggedActive = false
        syncEnabledProvider = { SyncSettings.isSyncEnabled }
        activeAreaProvider = { SmallFilesCoordinator.shared.activeArea ?? FDConvDataArea.activeArea }
        environmentProvider = { syncEnabled in FDConvDataArea.currentEnvironment(syncEnabled: syncEnabled) }
        accountStatusProbe = nil
        quotaTracker = .shared
        downloadingCountProvider = nil
        uploadingConversationCountProvider = nil
        downloadingConversationCountProvider = nil
        unreadableSummaryProvider = nil
        autoSwitchHandler = { await DataAreaSwitchCoordinator.shared.handleAccountIdentityChange() }
        status.send(.syncOff)
        unreadableSummary.send(.empty)
        transfer.send(.idle)
    }

    // MARK: Internals

    private func currentUnreadableSummary() -> DataAreaUnreadableSummary {
        if let custom = unreadableSummaryProvider {
            return custom()
        }
        return DataAreaUnreadableSummary(
            conversations: ConversationManager.shared.unreadableConversationCount,
            models: ModelManager.shared.unreadableCloudModelCount,
            mcpServers: MCPService.shared.unreadableMCPServerCount,
            templates: ChatTemplateManager.shared.unreadableTemplateCount,
        )
    }

    private func currentDownloadingCount(precomputedDownloadingConversations: Int? = nil) -> Int {
        if let custom = downloadingCountProvider {
            return custom()
        }
        let convDownloading = precomputedDownloadingConversations ?? ConversationManager.shared.downloadingConversationCount
        return convDownloading
            + ModelManager.shared.cloudDataArea.downloadingFiles.count
            + MCPService.shared.mcpDataArea.downloadingFiles.count
            + ChatTemplateManager.shared.templateDataArea.downloadingFiles.count
            + SubscriptionAccountStore.shared.downloadingFiles.count
    }

    /// Conversation transfer counts for the active iCloud data area; `.idle` when sync is off, switching,
    /// read-only, or on a local area. Reads cached counts only (no file access, no new polling).
    func currentTransfer(precomputedDownloadingConversations: Int? = nil) -> DataAreaSyncTransfer {
        guard !isSwitching, syncEnabledProvider(),
              let activeArea = activeAreaProvider(), activeArea.kind == .iCloud
        else { return .idle }
        if case .readOnly = activeArea.access { return .idle }
        let uploading = uploadingConversationCountProvider?(activeArea)
            ?? DataAreaUploadActivityTracker.shared.pendingConversationCount(for: activeArea)
        let downloading = precomputedDownloadingConversations
            ?? downloadingConversationCountProvider?()
            ?? ConversationManager.shared.downloadingConversationCount
        let waiting = DataAreaSwitchCoordinator.shared.waitingMoveCount(for: activeArea)
        return DataAreaSyncTransfer(uploadingConversations: uploading + waiting, downloadingConversations: downloading)
    }

    func updateTransfer(precomputedDownloadingConversations: Int? = nil) {
        let latest = currentTransfer(precomputedDownloadingConversations: precomputedDownloadingConversations)
        if transfer.value != latest {
            transfer.send(latest)
        }
    }

    private func updateUnreadableSummary() {
        let latest = currentUnreadableSummary()
        if unreadableSummary.value != latest {
            unreadableSummary.send(latest)
        }
    }

    private func noteActive(_ isActive: Bool) {
        guard isLoggedActive != isActive else { return }
        isLoggedActive = isActive
        SyncLog.info(isActive ? "app active" : "app background")
    }

    private func handleWillEnterForeground() {
        noteActive(true)
        lastForegroundRefreshAt = Date()
        triggerAutoSwitchIfNeeded()
        refresh()
    }

    private func handleDidBecomeActive() {
        noteActive(true)
        if let last = lastForegroundRefreshAt, Date().timeIntervalSince(last) < 1.0 {
            return
        }
        lastForegroundRefreshAt = Date()
        DataAreaSwitchCoordinator.shared.continueFailedMove()
        refresh()
    }

    private func triggerAutoSwitchIfNeeded() {
        guard autoSwitchTask == nil else { return }
        let handler = autoSwitchHandler
        autoSwitchTask = Task { @MainActor [weak self] in
            await handler()
            self?.autoSwitchTask = nil
        }
    }

    private func computeStatus() async -> DataAreaSyncStatus {
        let syncEnabled = syncEnabledProvider()
        let activeArea = activeAreaProvider()
        let tracker = quotaTracker
        let downloadingCount = currentDownloadingCount()
        let envProvider = environmentProvider

        if let activeArea, case let .readOnly(version) = activeArea.access {
            return .readOnlyNewerFormat(version: version)
        }
        guard syncEnabled else {
            return .syncOff
        }

        if let activeArea, activeArea.kind == .iCloud {
            if tracker.isStorageFull(for: activeArea) {
                return .storageFull
            }
            if downloadingCount > 0 {
                return .downloading(count: downloadingCount)
            }
            let waitingCount = DataAreaSwitchCoordinator.shared.waitingMoveCount(for: activeArea)
            return waitingCount > 0 ? .uploading(count: waitingCount) : .synced
        }

        // Sync is enabled, but active area is local (or not yet switched to iCloud): check iCloud Drive vs account
        // availability strictly off-main (Ato 5711 item 3).
        let environment: DataAreaEnvironment = await Task.detached(priority: .userInitiated) {
            envProvider(true)
        }.value

        if environment.ubiquityContainer != nil, environment.ubiquityIdentityToken != nil {
            // Never report `.synced` while still on a local (or unopened) area: kick off the serialized
            // Local -> iCloud merge & switch and report `.switching` until `activeArea` is `.iCloud`
            // (Ato 5807 High 3).
            triggerAutoSwitchIfNeeded()
            return .switching
        }

        if environment.ubiquityIdentityToken != nil {
            return .iCloudDriveDisabled
        }

        // Token is nil (which can happen either when signed out OR when iCloud Drive is turned off in System Settings):
        // probe `CKContainer.accountStatus()` off-main with a 2-second timeout to distinguish the two!
        return await accountStatus() == .available ? .iCloudDriveDisabled : .notSignedIn
    }

    /// Nil when it cannot be told now.
    func accountStatus() async -> CKAccountStatus? {
        if let accountStatusProbe { return await accountStatusProbe() }
        return await Self.defaultAccountStatusProbe(timeout: .seconds(2))
    }

    /// Probes `CKContainer.accountStatus()` off-main with a hard timeout; returns `nil` under unit-test hosts unless
    /// a test injects `accountStatusProbe`.
    static func defaultAccountStatusProbe(timeout: Duration = .seconds(2)) async -> CKAccountStatus? {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else {
            return nil
        }
        return await withCheckedContinuation { continuation in
            let pending = OSAllocatedUnfairLock<CheckedContinuation<CKAccountStatus?, Never>?>(initialState: continuation)
            let resume: @Sendable (CKAccountStatus?) -> Void = { status in
                pending.withLock { value in
                    defer { value = nil }
                    return value
                }?.resume(returning: status)
            }
            Task.detached(priority: .userInitiated) {
                resume(try? await CKContainer(identifier: CloudKitConfig.containerIdentifier).accountStatus())
            }
            Task.detached(priority: .userInitiated) {
                try? await Task.sleep(for: timeout)
                resume(nil)
            }
        }
    }
}
