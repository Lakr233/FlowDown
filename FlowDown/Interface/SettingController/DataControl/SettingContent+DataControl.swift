//
//  SettingContent+DataControl.swift
//  FlowDown
//
//  Created by 秋星桥 on 1/24/25.
//

import AlertController
import Combine
import ConfigurableKit
import Storage
import UIKit
import UniformTypeIdentifiers

extension SettingController.SettingContent {
    class DataControlController: StackScrollController {
        var documentPickerImportHandler: (([URL]) -> Void)?

        init() {
            super.init(nibName: nil, bundle: nil)
            title = String(localized: "Data Control")
        }

        @available(*, unavailable)
        required init?(coder _: NSCoder) {
            fatalError()
        }

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .background
        }

        override func setupContentViews() {
            super.setupContentViews()
            stackView.addArrangedSubview(SeparatorView())

            stackView.addArrangedSubviewWithMargin(
                ConfigurableSectionHeaderView().with(
                    header: "iCloud Sync",
                ),
            ) { $0.bottom /= 2 }
            stackView.addArrangedSubview(SeparatorView())

            if SyncEngine.isCloudSyncSupported {
                let syncToggle = ConfigurableToggleActionView()
                syncToggle.configure(icon: UIImage(systemName: "icloud"))
                syncToggle.configure(title: "Enable iCloud Sync")
                syncToggle.configure(
                    description: "Enable iCloud sync to keep data consistent across your devices. Turning off does not delete existing data.",
                )
                syncToggle.boolValue = SyncEngine.isSyncEnabled
                syncToggle.actionBlock = { [weak self] value in
                    guard let self else { return }
                    if value {
                        SyncEngine.setSyncEnabled(true)
                        // After re‑enabling, force reload full state before continuing
                        Task {
                            try? await syncEngine.stopSyncIfNeeded()
                            try? await syncEngine.reloadDataForcefully()
                        }
                    } else {
                        presentSyncDisableAlert { confirmed in
                            if confirmed {
                                SyncEngine.setSyncEnabled(false)
                                Task { await self.pauseSync() }
                                syncToggle.boolValue = false
                            } else {
                                syncToggle.boolValue = true
                            }
                        }
                    }
                }
                stackView.addArrangedSubviewWithMargin(syncToggle)
                stackView.addArrangedSubview(SeparatorView())

                stackView.addArrangedSubviewWithMargin(
                    ConfigurableSectionFooterView().with(
                        footer: "When sync is off, no new changes are shared. Existing data remains intact. Re‑enable sync to fetch the latest state before resuming.",
                    ),
                ) { $0.top /= 2 }
                stackView.addArrangedSubview(SeparatorView())
            } else {
                let unavailableLabel = ConfigurableObject(
                    icon: "icloud.slash",
                    title: "iCloud Sync",
                    explain: "Not available on this iOS version.",
                    ephemeralAnnotation: .action { _ in },
                ).createView()
                unavailableLabel.isUserInteractionEnabled = false
                stackView.addArrangedSubviewWithMargin(unavailableLabel)
                stackView.addArrangedSubview(SeparatorView())
            }

            stackView.addArrangedSubviewWithMargin(
                ConfigurableSectionHeaderView().with(
                    header: "Database",
                ),
            ) { $0.bottom /= 2 }
            stackView.addArrangedSubview(SeparatorView())

            let importDatabase = ConfigurableObject(
                icon: "square.and.arrow.down",
                title: "Import Database",
                explain: "Replace all local data with a previous database export.",
                ephemeralAnnotation: .action { [weak self] controller in
                    self?.presentImportConfirmation(from: controller)
                },
            ).createView()
            stackView.addArrangedSubviewWithMargin(importDatabase)
            stackView.addArrangedSubview(SeparatorView())

            var exportDatabaseReader: UIView?
            let exportDatabase = ConfigurableObject(
                icon: "square.and.arrow.up",
                title: "Export Database",
                explain: "Export the database file.",
                ephemeralAnnotation: .action { controller in
                    Indicator.progress(
                        title: "Exporting...",
                        controller: controller,
                    ) { progressCompletion in
                        let result = sdb.exportZipFile()
                        let url = try result.get()
                        await progressCompletion {
                            DisposableExporter(deletableItem: url, title: "Export Database")
                                .run(anchor: exportDatabaseReader ?? controller.view)
                        }
                    }
                },
            ).createView()

            exportDatabaseReader = exportDatabase
            stackView.addArrangedSubviewWithMargin(exportDatabase)
            stackView.addArrangedSubview(SeparatorView())

            stackView.addArrangedSubviewWithMargin(
                ConfigurableSectionFooterView().with(
                    footer: "Exported database contains all conversations data and cloud model configurations, but does not include local model data (weights).",
                ),
            ) { $0.top /= 2 }
            stackView.addArrangedSubview(SeparatorView())

            // Only when an open set a database aside.
            if !DatabaseRecovery.main.candidates().isEmpty {
                let recoverDatabase = ConfigurableObject(
                    icon: "clock.arrow.circlepath",
                    title: "Try Recovering Database",
                    explain: "Recover a database that FlowDown set aside because it couldn't open it.",
                    ephemeralAnnotation: .action { [weak self] _ in
                        guard let self else { return }
                        let controller = SettingController.SettingContent.DatabaseRecoveryController()
                        navigationController?.pushViewController(controller, animated: true)
                    },
                ).createView()
                stackView.addArrangedSubviewWithMargin(recoverDatabase)
                stackView.addArrangedSubview(SeparatorView())
            }

            let maintenance = ConfigurableObject(
                icon: "wrench.and.screwdriver",
                title: "Maintenance",
                explain: "Clean the cache, delete data, or reset the app.",
                ephemeralAnnotation: .action { [weak self] _ in
                    guard let self else { return }
                    let controller = SettingController.SettingContent.MaintenanceController()
                    navigationController?.pushViewController(controller, animated: true)
                },
            ).createView()
            stackView.addArrangedSubviewWithMargin(maintenance)
            stackView.addArrangedSubview(SeparatorView())
        }

        private func presentSyncDisableAlert(confirmHandler: @escaping (Bool) -> Void) {
            let alert = AlertViewController(
                title: "Disable iCloud Sync",
                message: "Turning off sync only pauses future updates. Existing data stays in place. Re‑enable later to fetch and resume syncing.",
            ) { context in
                context.addAction(title: "Keep Enabled") {
                    context.dispose { confirmHandler(false) }
                }
                context.addAction(title: "Disable", attribute: .accent) {
                    context.dispose { confirmHandler(true) }
                }
            }
            present(alert, animated: true)
        }

        private func resumeSyncIfNeeded() {
            Task {
                try? await syncEngine.resumeSyncIfNeeded()
            }
        }

        private func pauseSync() async {
            try? await syncEngine.stopSyncIfNeeded()
        }

        private func presentImportConfirmation(from controller: UIViewController) {
            let alert = AlertViewController(
                title: "Import Database",
                message: "Importing a database backup will replace all current conversations and cloud model settings. This action cannot be undone.",
            ) { [weak self] context in
                context.allowSimpleDispose()
                context.addAction(title: "Cancel") {
                    context.dispose()
                }
                context.addAction(title: "Import", attribute: .accent) {
                    context.dispose { self?.presentImportPicker(from: controller) }
                }
            }
            controller.present(alert, animated: true)
        }

        private func presentImportPicker(from controller: UIViewController) {
            let picker = UIDocumentPickerViewController(forOpeningContentTypes: [UTType.zip], asCopy: true)
            picker.allowsMultipleSelection = false
            picker.delegate = self
            documentPickerImportHandler = { [weak self, weak controller] urls in
                guard let url = urls.first, let controller else { return }
                self?.performDatabaseImport(from: url, controller: controller)
            }
            controller.present(picker, animated: true)
        }

        private func performDatabaseImport(from url: URL, controller: UIViewController) {
            Indicator.progress(
                title: "Importing...",
                controller: controller,
            ) { progressCompletion in
                let securityScoped = url.startAccessingSecurityScopedResource()
                defer { if securityScoped { url.stopAccessingSecurityScopedResource() } }

                // 停止同步
                try? await syncEngine.stopSyncIfNeeded()

                let result = await withCheckedContinuation { continuation in
                    sdb.importDatabase(from: url) { result in
                        continuation.resume(returning: result)
                    }
                }

                try result.get()
                await progressCompletion { [weak self] in
                    let alert = AlertViewController(
                        title: "Import Complete",
                        message: "FlowDown will restart to apply the imported database.",
                    ) { context in
                        context.allowSimpleDispose()
                        context.addAction(title: "OK", attribute: .accent) {
                            SyncEngine.resetCachedState()
                            context.dispose { terminateApplication() }
                        }
                    }
                    controller.present(alert, animated: true)
                    self?.documentPickerImportHandler = nil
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

    func documentPickerWasCancelled(_: UIDocumentPickerViewController) {
        documentPickerImportHandler = nil
    }
}
