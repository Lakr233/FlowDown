import AlertController
import Combine
import ConfigurableKit
import Storage
import UIKit
import UniformTypeIdentifiers

extension SettingController.SettingContent {
    class DataControlController: SettingPageController {
        var documentPickerImportHandler: (([URL]) -> Void)?
        weak var syncToggleRow: ConfigurableToggleActionView?
        weak var syncStatusRow: ConfigurableInfoView?
        weak var unreadableWarningRow: ConfigurableInfoView?
        weak var unreadableWarningContainer: UIView?
        weak var unreadableWarningSeparator: UIView?
        weak var reimportICloudRow: ConfigurableActionView?
        weak var upgradeIssuesRow: ConfigurableInfoView?
        weak var upgradeIssuesContainer: UIView?
        weak var upgradeIssuesSeparator: UIView?
        weak var syncFooterView: ConfigurableSectionFooterView?
        weak var importDatabaseRow: UIView?
        weak var recoverDatabaseRow: UIView?

        @MainActor static var databaseRecoveryProvider: () -> DatabaseRecovery = { .main }

        private var cancellables: Set<AnyCancellable> = []

        init() { super.init(title: "Data Control") }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            if ConversationSessionManager.usesConversationFile() {
                syncToggleRow?.boolValue = SyncEngine.isSyncEnabled
                DataAreaSyncStatusMonitor.shared.refresh()
            }
        }

        override func setupContentViews() {
            super.setupContentViews()
            addSeparator()
            addHeader("iCloud Sync")

            let usesDataArea = ConversationSessionManager.usesConversationFile()
            if usesDataArea {
                setupDataAreaSyncSection()
            } else {
                setupLegacySyncSection()
            }

            addHeader("Database")
            if !usesDataArea {
                importDatabaseRow = addRow(ConfigurableObject(
                    icon: "square.and.arrow.down", title: "Import Database", explain: "Replace all local data with a previous database export.",
                    ephemeralAnnotation: .action { [weak self] controller in
                        controller.presentSettingAlert(
                            title: "Import Database",
                            message: "Importing a database backup will replace all current conversations and cloud model settings. This action cannot be undone.",
                            confirmTitle: "Import", cancelTitle: "Cancel", allowSimpleDispose: true,
                            onConfirm: { [weak self, weak controller] in
                                self?.documentPickerImportHandler = { [weak self, weak controller] urls in
                                    if let url = urls.first, let controller { self?.performDatabaseImport(from: url, controller: controller) }
                                }
                                if let self, let controller { controller.presentFilePicker(types: [UTType.zip], delegate: self, asCopy: true, multiple: false) }
                            },
                        )
                    },
                ).createView())
            }

            var exportAnchor: UIView?
            let exportRow = ConfigurableObject(
                icon: "square.and.arrow.up", title: "Export Database", explain: "Export the database file.",
                ephemeralAnnotation: .action { controller in
                    Indicator.progress(title: "Exporting...", controller: controller) { completion in
                        let url = try sdb.exportZipFile().get()
                        await completion { DisposableExporter(deletableItem: url, title: "Export Database").run(anchor: exportAnchor ?? controller.view) }
                    }
                },
            ).createView()
            exportAnchor = exportRow
            addRow(exportRow)
            addFooter("Exported database contains all conversations data and cloud model configurations, but does not include local model data (weights).")

            if !usesDataArea, !Self.databaseRecoveryProvider().candidates().isEmpty {
                recoverDatabaseRow = addRow(ConfigurableObject(
                    icon: "clock.arrow.circlepath", title: "Try Recovering Database",
                    explain: "Recover a database that FlowDown set aside because it couldn't open it.",
                    ephemeralAnnotation: .page { DatabaseRecoveryController() },
                ).createView())
            }
            addRow(ConfigurableObject(
                icon: "wrench.and.screwdriver", title: "Maintenance", explain: "Clean the cache, delete data, or reset the app.",
                ephemeralAnnotation: .page { MaintenanceController() },
            ).createView())
        }

        private func setupLegacySyncSection() {
            if SyncEngine.isCloudSyncSupported {
                let syncToggle = addToggleRow(
                    icon: "icloud", title: "Enable iCloud Sync",
                    description: "Enable iCloud sync to keep data consistent across your devices. Turning off does not delete existing data.",
                    isOn: SyncEngine.isSyncEnabled,
                )
                syncToggleRow = syncToggle
                syncToggle.actionBlock = { [weak self, weak syncToggle] value in
                    guard let self else { return }
                    if value {
                        SyncEngine.setSyncEnabled(true)
                        Task {
                            try? await syncEngine.stopSyncIfNeeded()
                            try? await syncEngine.reloadDataForcefully()
                        }
                    } else {
                        presentSettingAlert(
                            title: "Disable iCloud Sync",
                            message: "Turning off sync only pauses future updates. Existing data stays in place. Re‑enable later to fetch and resume syncing.",
                            confirmTitle: "Disable", cancelTitle: "Keep Enabled",
                            onCancel: { syncToggle?.boolValue = true },
                            onConfirm: {
                                SyncEngine.setSyncEnabled(false)
                                Task { try? await syncEngine.stopSyncIfNeeded() }
                                syncToggle?.boolValue = false
                            },
                        )
                    }
                }
                addFooter("When sync is off, no new changes are shared. Existing data remains intact. Re‑enable sync to fetch the latest state before resuming.")
            } else {
                let unavailable = ConfigurableObject(icon: "icloud.slash", title: "iCloud Sync", explain: "Not available on this iOS version.", ephemeralAnnotation: .action { _ in }).createView()
                unavailable.isUserInteractionEnabled = false
                addRow(unavailable)
            }
        }

        private func setupDataAreaSyncSection() {
            DataAreaSyncStatusMonitor.shared.start()

            let syncToggle = addToggleRow(
                icon: "icloud",
                title: "Enable iCloud Sync",
                description: "Keep your conversations, models, and templates up to date across your devices with iCloud.",
                isOn: SyncEngine.isSyncEnabled,
            )
            syncToggleRow = syncToggle
            syncToggle.actionBlock = { [weak self, weak syncToggle] value in
                guard let self else { return }
                if value {
                    Indicator.progress(title: "Updating iCloud Sync...", controller: self) { completion in
                        do {
                            _ = try await DataAreaSwitchCoordinator.shared.setSyncEnabled(true)
                            await completion { [weak syncToggle] in
                                syncToggle?.boolValue = SyncEngine.isSyncEnabled
                            }
                        } catch {
                            await MainActor.run { syncToggle?.boolValue = SyncEngine.isSyncEnabled }
                            throw error
                        }
                    }
                } else {
                    presentSettingAlert(
                        title: "Disable iCloud Sync",
                        message: "Your data will be kept on this device. Existing iCloud data will not be deleted.",
                        confirmTitle: "Disable", cancelTitle: "Keep Enabled",
                        onCancel: { syncToggle?.boolValue = true },
                        onConfirm: { [weak self, weak syncToggle] in
                            guard let self else { return }
                            Indicator.progress(title: "Updating iCloud Sync...", controller: self) { completion in
                                do {
                                    let outcome = try await DataAreaSwitchCoordinator.shared.setSyncEnabled(false)
                                    await completion { [weak self, weak syncToggle] in
                                        syncToggle?.boolValue = SyncEngine.isSyncEnabled
                                        if case let .switched(_, report) = outcome, !report.waitingForDownload.isEmpty {
                                            self?.presentSettingAlert(
                                                title: "Some Items Could Not Be Copied",
                                                message: "Some items in iCloud have not finished downloading and were not copied to this device. Turn iCloud Sync back on while online to access them.",
                                                allowSimpleDispose: true,
                                            )
                                        }
                                    }
                                } catch {
                                    await MainActor.run { syncToggle?.boolValue = SyncEngine.isSyncEnabled }
                                    throw error
                                }
                            }
                        },
                    )
                }
            }

            let statusRow = addInfoRow(
                icon: "icloud",
                title: "Sync Status",
                description: "Stored only on this device.",
                value: DataAreaSyncStatusMonitor.shared.status.value.localizedValue,
            )
            syncStatusRow = statusRow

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

            let reimportRow = addActionRow(
                icon: "icloud.and.arrow.down",
                title: "Re-import from Previous iCloud",
                description: "Bring in any remaining conversations, models, and templates from an earlier version of FlowDown.",
            ) { [weak self] controller in
                self?.performPreviousICloudReimport(from: controller)
            }
            reimportICloudRow = reimportRow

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

            let footer = ConfigurableSectionFooterView().with(
                footer: "To keep your iCloud data end-to-end encrypted, turn on Advanced Data Protection for iCloud in system Settings. Turning off sync keeps your data on this device and does not delete iCloud data.",
            )
            stackView.addArrangedSubviewWithMargin(footer) { $0.top /= 2 }
            addSeparator()
            syncFooterView = footer

            applySyncStatus(DataAreaSyncStatusMonitor.shared.status.value)
            applyUnreadableSummary(DataAreaSyncStatusMonitor.shared.unreadableSummary.value)
            applyUpgradeIssues(DataAreaMigrationCoordinator.shared.failedItems.value)

            DataAreaSyncStatusMonitor.shared.status
                .receive(on: DispatchQueue.main)
                .sink { [weak self] status in self?.applySyncStatus(status) }
                .store(in: &cancellables)

            DataAreaSyncStatusMonitor.shared.unreadableSummary
                .receive(on: DispatchQueue.main)
                .sink { [weak self] summary in self?.applyUnreadableSummary(summary) }
                .store(in: &cancellables)

            DataAreaMigrationCoordinator.shared.failedItems
                .receive(on: DispatchQueue.main)
                .sink { [weak self] items in self?.applyUpgradeIssues(items) }
                .store(in: &cancellables)
        }

        private func applySyncStatus(_ status: DataAreaSyncStatus) {
            guard let statusRow = syncStatusRow else { return }
            statusRow.configure(icon: UIImage(systemName: status.iconName))
            statusRow.iconView.tintColor = status.isWarning ? .systemOrange : .accent
            statusRow.configure(value: status.localizedValue, isDestructive: status.isWarning)
            statusRow.descriptionLabel.text = status.localizedDescription
            if status.opensSystemSettingsOnTap {
                statusRow.setTapBlock { _ in UIApplication.shared.openSettings() }
            } else {
                statusRow.setTapBlock { _ in }
            }
            syncToggleRow?.switchView.isEnabled = (status != .switching)
            if status != .switching {
                syncToggleRow?.boolValue = SyncEngine.isSyncEnabled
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

        private func performPreviousICloudReimport(from controller: UIViewController) {
            Indicator.progress(title: "Importing...", controller: controller) { completion in
                let outcome = try await DataAreaMigrationCoordinator.shared.reimportFromPreviousICloud()
                await completion {
                    if outcome.deferred {
                        controller.presentSettingAlert(
                            title: "Could Not Connect to iCloud",
                            message: "Check your internet connection and iCloud settings, then try again.",
                            allowSimpleDispose: true,
                        )
                    } else {
                        Indicator.present(title: "Import Finished", preset: .done, referencingView: controller.view)
                    }
                }
            }
        }

        private func performDatabaseImport(from url: URL, controller: UIViewController) {
            Indicator.progress(title: "Importing...", controller: controller) { completion in
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                try? await syncEngine.stopSyncIfNeeded()
                let result = await withCheckedContinuation { cont in sdb.importDatabase(from: url) { cont.resume(returning: $0) } }
                try result.get()
                await completion { [weak self] in
                    controller.presentSettingAlert(
                        title: "Import Complete", message: "FlowDown will restart to apply the imported database.", allowSimpleDispose: true,
                        onConfirm: {
                            SyncEngine.resetCachedState()
                            terminateApplication()
                        },
                    )
                    self?.documentPickerImportHandler = nil
                }
            }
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
        init() { super.init(title: "Maintenance") }

        static func canDeleteICloudDataOnReset() -> Bool {
            if ConversationSessionManager.usesConversationFile() {
                return SyncEngine.isSyncEnabled || FDConvDataArea.activeArea?.kind == .iCloud
            }
            return SyncEngine.isCloudSyncSupported && SyncEngine.isSyncEnabled
        }

        override func setupContentViews() {
            super.setupContentViews()
            addSeparator()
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
                ConfigurableObject(icon: "trash", title: "Erase All Data", explain: "Delete all conversations, models, and other data, but keep settings.", ephemeralAnnotation: .action { controller in
                    controller.presentSettingAlert(
                        title: "Erase All Data?", message: "This can't be undone. If iCloud Sync is on, the data is also deleted on your other devices.",
                        confirmTitle: "Erase All", cancelTitle: "Cancel",
                        onConfirm: {
                            Indicator.progress(title: "Deleting...", controller: controller) { completion in
                                try await DataMaintenance.eraseAllData()
                                await completion { Indicator.present(title: "Deleted", referencingView: controller.view) }
                            }
                        },
                    )
                }),
                ConfigurableObject(icon: "arrow.counterclockwise", title: "Reset", explain: "Delete all data and restore default settings, like a fresh install.", ephemeralAnnotation: .action { controller in
                    let canDeleteICloudData = Self.canDeleteICloudDataOnReset()
                    let alert = AlertViewController(
                        title: "Reset Everything?",
                        message: "All data on this device is deleted and settings return to their defaults. This can't be undone. The app will close afterward.",
                    ) { context in
                        let addCancel = { context.addAction(title: "Cancel") { context.dispose() } }
                        // Two buttons sit side by side with Cancel first; three stack with Cancel last.
                        if !canDeleteICloudData { addCancel() }
                        context.addAction(title: "Reset", attribute: .accent) { context.dispose { await DataMaintenance.reset() } }
                        if canDeleteICloudData {
                            context.addAction(title: "Reset and Delete iCloud Data", attribute: .accent) {
                                context.dispose {
                                    Indicator.progress(title: "Deleting...", controller: controller) { completion in
                                        try await DataMaintenance.deleteICloudData(willReset: true)
                                        await completion { await DataMaintenance.reset() }
                                    }
                                }
                            }
                            addCancel()
                        }
                    }
                    controller.present(alert, animated: true)
                }),
            ])
        }
    }

    class DatabaseRecoveryController: SettingPageController {
        init() { super.init(title: "Try Recovering Database") }

        override func setupContentViews() {
            super.setupContentViews()
            addSeparator()
            let candidates = DatabaseRecovery.main.candidates()
            for candidate in candidates {
                let date = candidate.date.formatted(date: .abbreviated, time: .shortened)
                let size = ByteCountFormatter.string(fromByteCount: candidate.size, countStyle: .file)
                addRow(ConfigurableObject(
                    icon: "cylinder.split.1x2", title: "\(date)", explain: "\(size)",
                    ephemeralAnnotation: .action { [weak self] controller in self?.check(candidate, from: controller) },
                ).createView())
            }
            addFooter(candidates.isEmpty
                ? "No database to recover."
                : "When FlowDown can't open its database, it sets the database aside and starts with an empty one. Recovering a database replaces the current data, which is kept aside on this device, not deleted.")
        }

        private func check(_ candidate: DatabaseRecovery.Candidate, from controller: UIViewController) {
            Indicator.progress(title: "Checking...", controller: controller) { completion in
                let result = Result { try DatabaseRecovery.main.probe(candidate) }
                await completion {
                    switch result {
                    case .success:
                        controller.presentSettingAlert(
                            title: "Recover This Database?",
                            message: "It replaces the current data, which is kept aside on this device, not deleted. The app will close afterward. Open it again to finish.",
                            confirmTitle: "Recover", cancelTitle: "Cancel",
                            onConfirm: { Indicator.progress(title: "Recovering...", controller: controller) { _ in await DataMaintenance.recoverDatabase(from: candidate) } },
                        )
                    case .failure:
                        controller.presentSettingAlert(
                            title: "Unable to Open This Database",
                            message: "This database is damaged or isn't a FlowDown database. Nothing was changed.",
                            allowSimpleDispose: true,
                        )
                    }
                }
            }
        }
    }
}

extension SettingController.SettingContent.DataControlController: UIDocumentPickerDelegate {
    func documentPicker(_: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        documentPickerImportHandler?(urls)
        documentPickerImportHandler = nil
    }

    func documentPickerWasCancelled(_: UIDocumentPickerViewController) { documentPickerImportHandler = nil }
}
