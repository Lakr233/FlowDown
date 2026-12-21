import AlertController
import Combine
import ConfigurableKit
import Storage
import UIKit

extension SettingController.SettingContent {
    class DataControlController: SettingPageController {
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

        private var cancellables: Set<AnyCancellable> = []

        init() { super.init(title: "Data Control") }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            syncToggleRow?.boolValue = SyncSettings.isSyncEnabled
            DataAreaSyncStatusMonitor.shared.refresh()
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

        private func setupDataAreaSyncSection() {
            DataAreaSyncStatusMonitor.shared.start()

            let syncToggle = addToggleRow(
                icon: "icloud",
                title: "Enable iCloud Sync",
                description: "Keep your conversations, models, and templates up to date across your devices with iCloud.",
                isOn: SyncSettings.isSyncEnabled,
            )
            syncToggleRow = syncToggle
            syncToggle.actionBlock = { [weak self, weak syncToggle] value in
                guard let self else { return }
                if value {
                    Indicator.progress(title: "Updating iCloud Sync...", controller: self) { completion in
                        do {
                            _ = try await DataAreaSwitchCoordinator.shared.setSyncEnabled(true)
                            await completion { [weak syncToggle] in
                                syncToggle?.boolValue = SyncSettings.isSyncEnabled
                            }
                        } catch {
                            await MainActor.run { syncToggle?.boolValue = SyncSettings.isSyncEnabled }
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
                                        syncToggle?.boolValue = SyncSettings.isSyncEnabled
                                        if case let .switched(_, report) = outcome, !report.waitingForDownload.isEmpty {
                                            self?.presentSettingAlert(
                                                title: "Some Items Could Not Be Copied",
                                                message: "Some items in iCloud have not finished downloading and were not copied to this device. Turn iCloud Sync back on while online to access them.",
                                                allowSimpleDispose: true,
                                            )
                                        }
                                    }
                                } catch {
                                    await MainActor.run { syncToggle?.boolValue = SyncSettings.isSyncEnabled }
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

            applySyncStatus(DataAreaSyncStatusMonitor.shared.status.value, transfer: DataAreaSyncStatusMonitor.shared.transfer.value)
            applyUnreadableSummary(DataAreaSyncStatusMonitor.shared.unreadableSummary.value)
            applyUpgradeIssues(DataAreaMigrationCoordinator.shared.failedItems.value)

            Publishers.CombineLatest(DataAreaSyncStatusMonitor.shared.status, DataAreaSyncStatusMonitor.shared.transfer)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] status, transfer in self?.applySyncStatus(status, transfer: transfer) }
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

        private func applySyncStatus(_ status: DataAreaSyncStatus, transfer: DataAreaSyncTransfer) {
            guard let statusRow = syncStatusRow else { return }
            let presentation = status.settingsPresentation(transfer: transfer)
            statusRow.configure(icon: UIImage(systemName: status.iconName))
            statusRow.iconView.tintColor = status.isWarning ? .systemOrange : .accent
            statusRow.configure(value: presentation.value, isDestructive: status.isWarning)
            statusRow.descriptionLabel.text = presentation.description
            if status.opensSystemSettingsOnTap {
                statusRow.setTapBlock { _ in UIApplication.shared.openSettings() }
            } else {
                statusRow.setTapBlock { _ in }
            }
            syncToggleRow?.switchView.isEnabled = (status != .switching)
            if status != .switching {
                syncToggleRow?.boolValue = SyncSettings.isSyncEnabled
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
            MigrationFlow.present(from: controller, entry: .reimport)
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
            SyncSettings.isSyncEnabled || FDConvDataArea.activeArea?.kind == .iCloud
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
}
