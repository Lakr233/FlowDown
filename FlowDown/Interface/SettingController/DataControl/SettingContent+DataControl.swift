import AlertController
import Combine
import ConfigurableKit
import Storage
import UIKit

extension DataAreaSwitchOutcome {
    /// What is said after the iCloud Sync switch was used and something is missing in the list since. What waits for a
    /// download when sync is turned on is in the list, as downloading, and gets no notice. What could not be read or stored
    /// goes first: what is said of it is true of what is not downloaded, too.
    var notice: (title: String.LocalizationValue, message: String.LocalizationValue)? {
        guard case let .switched(area, report) = self else { return nil }
        if area.kind == .iCloud {
            guard !report.failedItems.isEmpty else { return nil }
            return (
                "Some Items Could Not Be Moved to iCloud",
                "They are still on this device, but won't appear for now. FlowDown will try again automatically."
            )
        }
        if !report.failedItems.isEmpty {
            return ("Some Items Could Not Be Copied", "They are still in iCloud. Turn iCloud Sync back on to see them.")
        }
        guard !report.waitingForDownload.isEmpty else { return nil }
        return (
            "Some Items Could Not Be Copied",
            "Some items in iCloud have not finished downloading and were not copied to this device. Turn iCloud Sync back on while online to access them."
        )
    }
}

extension SettingController.SettingContent {
    class DataControlController: SettingPageController {
        weak var syncToggleRow: ConfigurableToggleActionView?
        weak var unreadableWarningRow: ConfigurableInfoView?
        weak var unreadableWarningContainer: UIView?
        weak var unreadableWarningSeparator: UIView?
        weak var upgradeIssuesRow: ConfigurableInfoView?
        weak var upgradeIssuesContainer: UIView?
        weak var upgradeIssuesSeparator: UIView?
        weak var syncFooterView: ConfigurableSectionFooterView?
        weak var updateOtherDevicesContainer: UIView?

        private var cancellables: Set<AnyCancellable> = []
        private var footerOpensSystemSettings = false
        init() { super.init(title: "Data Control") }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            syncToggleRow?.boolValue = DataAreaSwitchCoordinator.shared.showsSyncOn
            DataAreaSyncStatusMonitor.shared.refresh()
            // The old data may have been deleted in Maintenance.
            applyUpdateOtherDevices(DataAreaMigrationCoordinator.shared.uiSnapshot.value)
        }

        override func setupContentViews() {
            super.setupContentViews()
            addSeparator()
            addHeader("iCloud Sync")
            setupDataAreaSyncSection()
            addRow(ConfigurableObject(
                icon: "wrench.and.screwdriver", title: "Maintenance", explain: "Clean the cache, delete data, or reset the app.",
                ephemeralAnnotation: .page { MaintenanceController() },
            ).createView())
        }

        func setSync(_ enabled: Bool) {
            guard !showsRunningDeletion() else { return }
            Indicator.progress(title: "Updating iCloud Sync...", controller: self) { [weak self] completion in
                do {
                    let outcome = try await DataAreaSwitchCoordinator.shared.setSyncEnabled(enabled)
                    await completion { [weak self] in
                        self?.syncToggleRow?.boolValue = SyncSettings.isSyncEnabled
                        guard let notice = outcome.notice else { return }
                        self?.presentSettingAlert(title: notice.title, message: notice.message, allowSimpleDispose: true)
                    }
                } catch {
                    await MainActor.run { [weak self] in self?.syncToggleRow?.boolValue = SyncSettings.isSyncEnabled }
                    throw error
                }
            }
        }

        /// The switch goes back to where it was.
        private func showsRunningDeletion() -> Bool {
            guard MigrationFlow.showsRunningDeletion(from: self) else { return false }
            syncToggleRow?.boolValue = DataAreaSwitchCoordinator.shared.showsSyncOn
            return true
        }

        private func setupDataAreaSyncSection() {
            DataAreaSyncStatusMonitor.shared.start()

            let syncToggle = addToggleRow(
                icon: "icloud",
                title: "Enable iCloud Sync",
                description: "Keep your conversations, models, and templates up to date across your devices with iCloud.",
                isOn: DataAreaSwitchCoordinator.shared.showsSyncOn,
            )
            syncToggleRow = syncToggle
            syncToggle.actionBlock = { [weak self, weak syncToggle] value in
                guard let self, !showsRunningDeletion() else { return }
                if value {
                    setSync(true)
                } else {
                    presentSettingAlert(
                        title: "Disable iCloud Sync",
                        message: "Your data will be kept on this device. Existing iCloud data will not be deleted.",
                        confirmTitle: "Disable", cancelTitle: "Keep Enabled",
                        onCancel: { syncToggle?.boolValue = true },
                        onConfirm: { [weak self] in self?.setSync(false) },
                    )
                }
            }

            let warningRow = makeInfoRow(
                icon: "exclamationmark.triangle",
                title: "Unreadable Files",
                description: "",
            )
            warningRow.iconView.tintColor = .systemOrange
            let warningContainer = stackView.addArrangedSubviewWithMargin(warningRow)
            let warningSeparator = SeparatorView()
            stackView.addArrangedSubview(warningSeparator)
            unreadableWarningRow = warningRow
            unreadableWarningContainer = warningContainer
            unreadableWarningSeparator = warningSeparator

            let issuesRow = makeInfoRow(
                icon: "exclamationmark.triangle",
                title: "Items Not Updated",
                description: "Some items from an earlier version could not be updated. Tap to review or try again.",
            ) { [weak self] _ in
                self?.navigationController?.pushViewController(UpgradeIssuesController(), animated: true)
            }
            issuesRow.iconView.tintColor = .systemOrange
            let issuesContainer = stackView.addArrangedSubviewWithMargin(issuesRow)
            let issuesSeparator = SeparatorView()
            stackView.addArrangedSubview(issuesSeparator)
            upgradeIssuesRow = issuesRow
            upgradeIssuesContainer = issuesContainer
            upgradeIssuesSeparator = issuesSeparator

            let footer = ConfigurableSectionFooterView()
            footer.isUserInteractionEnabled = true
            footer.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(handleSyncFooterTap)))
            stackView.addArrangedSubviewWithMargin(footer) { $0.top /= 2 }
            let updateOtherDevices = ConfigurableSectionFooterView().with(
                rawFooter: String(localized: "Update FlowDown on your other devices too. New content on devices running earlier versions appears here only after they're updated."),
            )
            updateOtherDevicesContainer = stackView.addArrangedSubviewWithMargin(updateOtherDevices) { $0.top /= 2 }
            addSeparator()
            syncFooterView = footer

            let monitor = DataAreaSyncStatusMonitor.shared
            let migration = DataAreaMigrationCoordinator.shared
            applySyncStatus(
                monitor.status.value, transfer: monitor.transfer.value, migration: migration.progress.value, snapshot: migration.uiSnapshot.value,
            )
            applyUnreadableSummary(monitor.unreadableSummary.value)
            applyUpgradeIssues(migration.failedItems.value)
            applyUpdateOtherDevices(migration.uiSnapshot.value)

            Publishers.CombineLatest4(monitor.status, monitor.transfer, migration.progress, migration.uiSnapshot)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] status, transfer, progress, snapshot in
                    self?.applySyncStatus(status, transfer: transfer, migration: progress, snapshot: snapshot)
                }
                .store(in: &cancellables)

            DataAreaSyncStatusMonitor.shared.unreadableSummary
                .receive(on: DispatchQueue.main)
                .sink { [weak self] summary in self?.applyUnreadableSummary(summary) }
                .store(in: &cancellables)

            DataAreaMigrationCoordinator.shared.failedItems
                .receive(on: DispatchQueue.main)
                .sink { [weak self] items in self?.applyUpgradeIssues(items) }
                .store(in: &cancellables)

            migration.uiSnapshot
                .receive(on: DispatchQueue.main)
                .sink { [weak self] snapshot in self?.applyUpdateOtherDevices(snapshot) }
                .store(in: &cancellables)
        }

        private func applySyncStatus(
            _ status: DataAreaSyncStatus, transfer: DataAreaSyncTransfer, migration: MigrationProgress, snapshot: MigrationFlowSnapshot,
        ) {
            var footerState = (migration: migration, status: status, transfer: transfer)
            var isHistoryUnread = DataSyncFooterModel.isHistoryUnread(snapshot, hasOldData: LegacyDataCleanup.hasLegacyData(
                hasLegacyDatabase: AppEnvironment.current.legacyDatabase.hasLegacyDatabase,
                state: DataAreaMigrationCoordinator.shared.currentState,
            ))
            #if DEBUG
                if let preview = DataControlPreview.syncFooter { (footerState, isHistoryUnread) = (preview, false) }
            #endif
            let text = DataSyncFooterModel.footerText(
                migration: footerState.migration,
                status: footerState.status,
                transfer: footerState.transfer,
                isHistoryUnread: isHistoryUnread,
            )
            if syncFooterView?.titleLabel.text != text {
                syncFooterView?.with(rawFooter: text)
            }
            footerOpensSystemSettings = footerState.status.opensSystemSettingsOnTap
            syncToggleRow?.switchView.isEnabled = (status != .switching)
            if status != .switching {
                syncToggleRow?.boolValue = DataAreaSwitchCoordinator.shared.showsSyncOn
            }
        }

        private func applyUnreadableSummary(_ summary: DataAreaUnreadableSummary) {
            unreadableWarningContainer?.isHidden = summary.isEmpty
            unreadableWarningSeparator?.isHidden = summary.isEmpty
            guard !summary.isEmpty, let row = unreadableWarningRow else { return }
            row.iconView.tintColor = .systemOrange
            row.configure(value: "\(summary.totalCount)", isDestructive: true)
            row.descriptionLabel.text = summary.localizedDescription
        }

        private func applyUpgradeIssues(_ items: [MigrationFailureRecord]) {
            let isEmpty = items.isEmpty
            upgradeIssuesContainer?.isHidden = isEmpty
            upgradeIssuesSeparator?.isHidden = isEmpty
            guard !isEmpty, let row = upgradeIssuesRow else { return }
            row.iconView.tintColor = .systemOrange
            row.configure(value: "\(items.count)", isDestructive: true)
        }

        /// Shown as long as "Delete Old Data" is offered in Maintenance.
        private func applyUpdateOtherDevices(_ snapshot: MigrationFlowSnapshot) {
            var isShown = LegacyDataCleanup.canDelete(
                snapshot, persisted: .live, hasLegacyDatabase: AppEnvironment.current.legacyDatabase.hasLegacyDatabase,
            )
            #if DEBUG
                if let preview = DataControlPreview.legacyRows { isShown = preview.showDelete }
            #endif
            updateOtherDevicesContainer?.isHidden = !isShown
        }

        @objc private func handleSyncFooterTap() {
            guard footerOpensSystemSettings else { return }
            UIApplication.shared.openSettings()
        }

    }

    class UpgradeIssuesController: SettingPageController {
        private var cancellables: Set<AnyCancellable> = []
        private(set) var itemRows: [ConfigurableInfoView] = []
        weak var retryRow: ConfigurableActionView?

        init() { super.init(title: "Items Not Updated") }

        override func setupContentViews() {
            super.setupContentViews()
            rebuildContent(for: DataAreaMigrationCoordinator.shared.failedItems.value)
            DataAreaMigrationCoordinator.shared.failedItems
                .receive(on: DispatchQueue.main)
                .sink { [weak self] items in self?.rebuildContent(for: items) }
                .store(in: &cancellables)
        }

        private func rebuildContent(for items: [MigrationFailureRecord]) {
            for view in stackView.arrangedSubviews {
                stackView.removeArrangedSubview(view)
                view.removeFromSuperview()
            }
            itemRows.removeAll()
            retryRow = nil
            addSeparator()

            guard !items.isEmpty else {
                addFooter("All items have been updated.")
                return
            }

            let retry = addActionRow(
                icon: "arrow.clockwise",
                title: "Try Again",
                description: "Retry updating all listed items.",
            ) { [weak self] controller in
                self?.performRetry(from: controller)
            }
            retryRow = retry

            for item in items {
                let row = ConfigurableInfoView()
                row.configure(icon: UIImage(systemName: Self.iconName(for: item.kind)))
                row.iconView.tintColor = .systemOrange
                let trimmedTitle = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
                row.titleLabel.text = trimmedTitle.isEmpty ? String(localized: "Untitled") : trimmedTitle
                row.descriptionLabel.text = Self.categoryName(for: item.kind)
                addRow(row)
                itemRows.append(row)
            }

            addFooter("These items could not be updated automatically. Their original content is still kept safely on this device.")
        }

        private func performRetry(from controller: UIViewController) {
            Indicator.progress(title: "Updating...", controller: controller) { completion in
                _ = try await DataAreaMigrationCoordinator.shared.retryFailedItems()
                await completion {}
            }
        }

        private static func iconName(for kind: MigrationItemKind) -> String {
            switch kind {
            case .conversation: "bubble.left.and.bubble.right"
            case .model: "cloud"
            case .mcp: "server.rack"
            case .template: "doc.text"
            }
        }

        private static func categoryName(for kind: MigrationItemKind) -> String {
            switch kind {
            case .conversation: String(localized: "Conversation")
            case .model: String(localized: "Cloud Model")
            case .mcp: String(localized: "MCP Server")
            case .template: String(localized: "Template")
            }
        }
    }

    class MaintenanceController: SettingPageController {
        weak var legacyDataHeaderContainer: UIView?
        weak var legacyDataHeaderSeparator: UIView?
        weak var reimportICloudRow: ConfigurableActionView?
        weak var reimportICloudContainer: UIView?
        weak var reimportICloudSeparator: UIView?
        weak var deleteLegacyDataRow: ConfigurableActionView?
        weak var eraseAllDataRow: ConfigurableActionView?
        weak var deleteLegacyDataContainer: UIView?
        weak var deleteLegacyDataSeparator: UIView?

        private var cancellables: Set<AnyCancellable> = []
        /// Set when the last "Delete Old Data" attempt failed; the row then asks to try again.
        private(set) var legacyDeletionFailed = false
        private static var isPreparingLegacyDeletion = false
        /// Injected by tests (and the DEBUG preview) to delete old data without touching real files or CloudKit.
        var legacyCleanupDependencies: LegacyDataCleanup.Dependencies?
        var hasLegacyDatabaseProvider: () -> Bool = { AppEnvironment.current.legacyDatabase.hasLegacyDatabase }
        /// Persisted migration state used to decide whether the upgrade fully finished; injected by tests.
        var persistedMigrationProvider: @Sendable () -> LegacyDataCleanup.PersistedMigration = { .live }

        init() { super.init(title: "Maintenance") }

        static func canDeleteICloudDataOnReset() -> Bool {
            SyncSettings.isSyncEnabled || FDConvDataArea.activeArea?.kind == .iCloud
        }

        override func setupContentViews() {
            super.setupContentViews()
            addSeparator()
            setupLegacyDataRows()
            addHeader("Clean Up and Reset")
            addRows([
                ConfigurableObject(icon: "sparkles", title: "Clean Up", explain: "Clear the cache, temporary files, and unsent drafts.", ephemeralAnnotation: .action { controller in
                    controller.presentSettingAlert(
                        title: "Clean Up", message: "Your conversations and settings won't be affected.", confirmTitle: "Clean Up", cancelTitle: "Cancel",
                        onConfirm: {
                            DataMaintenance.cleanUp()
                            Indicator.present(title: "Cleaned", referencingView: controller.view)
                        },
                    )
                }),
            ])
            let eraseRow = addActionRow(
                icon: "trash", title: "Erase All Data", description: "Delete all conversations, models, and other data, but keep settings.",
            ) { controller in
                guard !MigrationFlow.showsRunningDeletion(from: controller) else { return }
                controller.presentSettingAlert(
                    title: "Erase All Data?", message: "This can't be undone. If iCloud Sync is on, the data is also deleted on your other devices.",
                    confirmTitle: "Erase All", cancelTitle: "Cancel",
                    onConfirm: {
                        guard !MigrationFlow.showsRunningDeletion(from: controller) else { return }
                        DataEraser.shared.start()
                        MigrationFlow.present(from: controller, entry: .deletion(.everything))
                    },
                )
            }
            eraseAllDataRow = eraseRow
            // Its page may have been closed while it goes on.
            DataEraser.shared.progress
                .map { $0?.isRunning == true }
                .removeDuplicates()
                .sink { [weak eraseRow] isRunning in
                    eraseRow?.configure(description: isRunning ? "Deleting…" : "Delete all conversations, models, and other data, but keep settings.")
                }
                .store(in: &cancellables)
            addRows([
                ConfigurableObject(icon: "arrow.counterclockwise", title: "Reset", explain: "Delete all data and restore default settings, like a fresh install.", ephemeralAnnotation: .action { controller in
                    guard !MigrationFlow.showsRunningDeletion(from: controller) else { return }
                    let canDeleteICloudData = Self.canDeleteICloudDataOnReset()
                    let alert = AlertViewController(
                        title: "Reset Everything?",
                        message: "All data on this device is deleted and settings return to their defaults. This can't be undone. The app will close afterward.",
                    ) { context in
                        let addCancel = { context.addAction(title: "Cancel") { context.dispose() } }
                        // Two buttons sit side by side with Cancel first; three stack with Cancel last.
                        if !canDeleteICloudData { addCancel() }
                        context.addAction(title: "Reset", attribute: .accent) {
                            context.dispose {
                                guard !MigrationFlow.showsRunningDeletion(from: controller) else { return }
                                await DataMaintenance.reset()
                            }
                        }
                        if canDeleteICloudData {
                            context.addAction(title: "Reset and Delete iCloud Data", attribute: .accent) {
                                context.dispose {
                                    guard !MigrationFlow.showsRunningDeletion(from: controller) else { return }
                                    ICloudResetRun.shared.start()
                                    MigrationFlow.present(from: controller, entry: .deletion(.reset))
                                }
                            }
                            addCancel()
                        }
                    }
                    controller.present(alert, animated: true)
                }),
            ])
        }

        // MARK: Old Data (FlowDown 5.x)

        /// The "Old Data" section ("Migrate Data" and "Delete Old Data") sits at the top of Maintenance; migration
        /// normally runs on its own, so they are not on the main Data page. The whole section, header included, is
        /// hidden when neither row is shown.
        private func setupLegacyDataRows() {
            legacyDataHeaderContainer = stackView.addArrangedSubviewWithMargin(
                ConfigurableSectionHeaderView().with(header: "Old Data"),
            ) { $0.bottom /= 2 }
            addSeparator()
            legacyDataHeaderSeparator = stackView.arrangedSubviews.last

            let reimportRow = addActionRow(
                icon: "icloud.and.arrow.down",
                title: "Migrate Data",
                description: "Move conversations, models, and templates from an earlier version of FlowDown to this version.",
            ) { [weak self] controller in
                self?.performPreviousICloudReimport(from: controller)
            }
            reimportICloudRow = reimportRow
            reimportICloudContainer = reimportRow.superview
            reimportICloudSeparator = stackView.arrangedSubviews.last

            let deleteRow = addActionRow(
                icon: "trash",
                title: "Delete Old Data",
                description: "Remove the data an earlier version of FlowDown kept on this device and in iCloud.",
            ) { [weak self] _ in
                guard let self, !MigrationFlow.showsRunningDeletion(from: self) else { return }
                Self.presentDeleteLegacyDataConfirmation(from: self) { [weak self] in
                    guard let self, !MigrationFlow.showsRunningDeletion(from: self) else { return }
                    OldDataDeletionRun.shared.start(onOwnPage: true) { try await self.performLegacyDataDeletion() }
                    MigrationFlow.present(from: self, entry: .deletion(.oldData))
                }
            }
            deleteLegacyDataRow = deleteRow
            deleteLegacyDataContainer = deleteRow.superview
            deleteLegacyDataSeparator = stackView.arrangedSubviews.last

            let migration = DataAreaMigrationCoordinator.shared
            applyLegacyDataRows(migration.uiSnapshot.value)
            migration.uiSnapshot
                .receive(on: DispatchQueue.main)
                .sink { [weak self] snapshot in self?.applyLegacyDataRows(snapshot) }
                .store(in: &cancellables)
            // The migration page may have been closed while it deletes.
            OldDataDeletionRun.shared.phase
                .combineLatest(OldDataDeletionRun.shared.progress.map(\.step).removeDuplicates())
                .dropFirst()
                .sink { [weak self] _ in self?.applyLegacyDataRows(migration.uiSnapshot.value) }
                .store(in: &cancellables)
        }

        private func performPreviousICloudReimport(from controller: UIViewController) {
            guard !MigrationFlow.showsRunningDeletion(from: controller) else { return }
            MigrationFlow.present(from: controller, entry: .reimport)
        }

        /// Shows "Migrate Data" until old data has been deleted, and "Delete Old Data" only once the upgrade has
        /// fully finished with nothing failed. While it is deleted, the row it began with opens the page about that: "Migrate Data"
        /// for the migration page, also until that was ended.
        func applyLegacyDataRows(_ snapshot: MigrationFlowSnapshot) {
            let deleted = LegacyDataCleanup.isDeleted(defaults: currentCleanupDependencies.defaults)
            var showMigrate = !deleted || OldDataDeletionRun.shared.isOnPage
            let persisted = persistedMigrationProvider()
            var showDelete = LegacyDataCleanup.canDelete(
                snapshot, persisted: persisted, hasLegacyDatabase: hasLegacyDatabaseProvider(),
                defaults: currentCleanupDependencies.defaults,
            )
            if OldDataDeletionRun.shared.isRunning { showDelete = OldDataDeletionRun.shared.hasOwnPage }
            #if DEBUG
                if legacyCleanupDependencies == nil, let preview = DataControlPreview.legacyRows {
                    showMigrate = preview.showMigrate
                    showDelete = preview.showDelete
                }
            #endif
            reimportICloudContainer?.isHidden = !showMigrate
            reimportICloudSeparator?.isHidden = !showMigrate
            deleteLegacyDataContainer?.isHidden = !showDelete
            deleteLegacyDataSeparator?.isHidden = !showDelete
            legacyDataHeaderContainer?.isHidden = !(showMigrate || showDelete)
            legacyDataHeaderSeparator?.isHidden = !(showMigrate || showDelete)
            deleteLegacyDataRow?.configure(
                description: OldDataDeletionRun.shared.isChecking ? "Checking…"
                    : OldDataDeletionRun.shared.isRunning ? "Deleting…"
                    : legacyDeletionFailed || OldDataDeletionRun.shared.hasFailed ? "Not all old data has been deleted. Tap to try again."
                    : "Remove the data an earlier version of FlowDown kept on this device and in iCloud.",
            )
        }

        private var currentCleanupDependencies: LegacyDataCleanup.Dependencies {
            if let legacyCleanupDependencies { return legacyCleanupDependencies }
            #if DEBUG
                if DataControlPreview.legacyRows != nil { return DataControlPreview.cleanupDependencies }
            #endif
            return .live
        }

        /// Also for the finished migration page.
        static func presentDeleteLegacyDataConfirmation(from presenter: UIViewController, onConfirm: @escaping @MainActor () -> Void) {
            guard !isPreparingLegacyDeletion else { return }
            isPreparingLegacyDeletion = true
            Task { [weak presenter] in
                let message = await LegacyDataCleanup.confirmationMessage()
                isPreparingLegacyDeletion = false
                guard let presenter else { return }
                let alert = UIAlertController(title: String(localized: "Delete Old Data?"), message: message, preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
                alert.addAction(UIAlertAction(title: String(localized: "Delete"), style: .destructive) { _ in onConfirm() })
                presenter.presentOnTop(alert)
            }
        }

        /// Runs after the person confirms. Re-checks eligibility, deletes, and refreshes the rows; on failure the
        /// "Delete Old Data" row stays and asks to try again.
        @MainActor
        func performLegacyDataDeletion() async throws {
            OldDataDeletionRun.shared.forgetResult()
            let dependencies = currentCleanupDependencies
            var skipsEligibilityCheck = false
            #if DEBUG
                skipsEligibilityCheck = legacyCleanupDependencies == nil && DataControlPreview.legacyRows != nil
            #endif
            do {
                try await Self.deleteLegacyData(
                    using: dependencies, persisted: persistedMigrationProvider, skipsEligibilityCheck: skipsEligibilityCheck,
                )
                legacyDeletionFailed = false
                applyLegacyDataRows(DataAreaMigrationCoordinator.shared.uiSnapshot.value)
            } catch {
                legacyDeletionFailed = true
                applyLegacyDataRows(DataAreaMigrationCoordinator.shared.uiSnapshot.value)
                throw error
            }
        }

        /// Deletes the old data after the person confirmed, once everything in it is moved. Also for the finished migration page.
        static func deleteLegacyData(
            using dependencies: LegacyDataCleanup.Dependencies = .live,
            persisted persistedProvider: @escaping @Sendable () -> LegacyDataCleanup.PersistedMigration = { .live },
            skipsEligibilityCheck skipCheck: Bool = false,
        ) async throws {
            // The app is used meanwhile, and its list follows.
            try await DataAreaSwitchCoordinator.shared.runSerializedOperation(keepsArea: true) {
                DataAreaSwitchCoordinator.shared.leaveAreaInUse()
                // Re-check under the data-area gate so a migration or re-import started meanwhile blocks deletion.
                // A pending previous-iCloud-history catch-up also blocks it.
                let (snapshot, persisted) = await MainActor.run {
                    (DataAreaMigrationCoordinator.shared.uiSnapshot.value, persistedProvider())
                }
                guard skipCheck || LegacyDataCleanup.isMigrationFullyCompleted(snapshot, persisted: persisted) else {
                    throw LegacyDataCleanupError.migrationNotFinished
                }
                // Another one's old data was not checked.
                let account = FDConvDataArea.accountToken
                // Deletes the only copy of what 5.x wrote since, unless that is moved first.
                if !skipCheck {
                    do {
                        try await DataAreaMigrationCoordinator.shared.moveOldDataBeforeDeletion { count in
                            DispatchQueue.main.async { OldDataDeletionRun.shared.progress.value.itemsRead = count }
                        }
                    } catch {
                        Logger.app.errorFile("[LegacyDataCleanup] the old data stays: \(error)")
                        if let file = error as? UnreadableConversationFile {
                            throw LegacyDataCleanupError.unreadableFile(name: (file.name as NSString).deletingPathExtension)
                        }
                        throw error as? LegacyDataCleanupError ?? .notChecked
                    }
                }
                try await LegacyDataCleanup.deleteLegacyData(
                    using: dependencies, isSameAccount: { DataAreaAccountIdentity.tokensEqual(account, FDConvDataArea.accountToken) },
                ) { step in
                    await MainActor.run { OldDataDeletionRun.shared.progress.value.step = step }
                }
            }
        }
    }
}
