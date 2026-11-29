//
//  SettingContent+Maintenance.swift
//  FlowDown
//
//  The Conversation, Cache and Reset sections, moved out of Data Control.
//

import AlertController
import ConfigurableKit
import Digger
import Logger
import Storage
import UIKit

extension SettingController.SettingContent {
    class MaintenanceController: StackScrollController {
        init() {
            super.init(nibName: nil, bundle: nil)
            title = String(localized: "Maintenance")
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
                    header: "Conversation",
                ),
            ) { $0.bottom /= 2 }
            stackView.addArrangedSubview(SeparatorView())

            let deleteAllConv = ConfigurableObject(
                icon: "trash",
                title: "Delete All Conversations",
                explain: "Delete all conversations and related data.",
                ephemeralAnnotation: .action { controller in
                    let alert = AlertViewController(
                        title: "Delete All Conversations",
                        message: "Are you sure you want to delete all conversations and related data?",
                    ) { context in
                        context.addAction(title: "Cancel") {
                            context.dispose()
                        }
                        context.addAction(title: "Erase All", attribute: .accent) {
                            context.dispose { ConversationManager.shared.eraseAll()
                                Indicator.present(
                                    title: "Deleted",
                                    referencingView: controller.view,
                                )
                            }
                        }
                    }
                    controller.present(alert, animated: true)
                },
            ).createView()
            stackView.addArrangedSubviewWithMargin(deleteAllConv)
            stackView.addArrangedSubview(SeparatorView())

            stackView.addArrangedSubviewWithMargin(ConversationManager.removeAllEditorObjects.createView())
            stackView.addArrangedSubview(SeparatorView())

            stackView.addArrangedSubviewWithMargin(
                ConfigurableSectionFooterView().with(
                    footer: "These operations cannot be undone.",
                ),
            ) { $0.top /= 2 }
            stackView.addArrangedSubview(SeparatorView())

            stackView.addArrangedSubviewWithMargin(
                ConfigurableSectionHeaderView().with(
                    header: "Cache",
                ),
            ) { $0.bottom /= 2 }
            stackView.addArrangedSubview(SeparatorView())

            let downloadCache = ConfigurableObject(
                icon: "snowflake",
                title: "Clean Cache",
                explain: "Clean image caches, remove partial downloads and more.",
                ephemeralAnnotation: .action { controller in
                    let alert = AlertViewController(
                        title: "Clean Cache",
                        message: "Are you sure you want to clean the cache? This will also delete partial downloads.",
                    ) { context in
                        context.addAction(title: "Cancel") {
                            context.dispose()
                        }
                        context.addAction(title: "Clear", attribute: .accent) {
                            DiggerCache.cleanDownloadFiles()
                            DiggerCache.cleanDownloadTempFiles()
                            LogStore.shared.clear()
                            LogStore.shared.clearLegacyCacheDirectory()
                            Indicator.present(
                                title: "Cleaned",
                                referencingView: controller.view,
                            )
                            context.dispose {}
                        }
                    }
                    controller.present(alert, animated: true)
                },
            ).createView()

            stackView.addArrangedSubviewWithMargin(downloadCache)
            stackView.addArrangedSubview(SeparatorView())

            let removeTempDir = ConfigurableObject(
                icon: "folder.badge.minus",
                title: "Reset Temporary Items",
                explain: "This will remove all contents inside temporary directory.",
                ephemeralAnnotation: .action { controller in
                    let alert = AlertViewController(
                        title: "Reset Temporary Items",
                        message: "Are you sure you want to remove all content inside temporary directory?",
                    ) { context in
                        context.addAction(title: "Cancel") {
                            context.dispose()
                        }
                        context.addAction(title: "Reset", attribute: .accent) {
                            context.dispose {
                                let tempDir = FileManager.default.temporaryDirectory
                                try? FileManager.default.removeItem(at: tempDir)
                                try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
                                Indicator.present(
                                    title: "Done",
                                    referencingView: controller.view,
                                )
                            }
                        }
                    }
                    controller.present(alert, animated: true)
                },
            ).createView()

            stackView.addArrangedSubviewWithMargin(removeTempDir)
            stackView.addArrangedSubview(SeparatorView())

            stackView.addArrangedSubviewWithMargin(
                ConfigurableSectionFooterView().with(
                    footer: "Usually, you don't need to clean caches and temporary files. But if you have any issues, try these.",
                ),
            ) { $0.top /= 2 }
            stackView.addArrangedSubview(SeparatorView())

            stackView.addArrangedSubviewWithMargin(
                ConfigurableSectionHeaderView().with(
                    header: "Reset",
                ),
            ) { $0.bottom /= 2 }
            stackView.addArrangedSubview(SeparatorView())

            // Bring back Delete iCloud Data (dangerous)
            if SyncEngine.isCloudSyncSupported {
                let deleteICloud = ConfigurableObject(
                    icon: "icloud.slash",
                    title: "Delete iCloud Data ...",
                    explain: "Delete data stored in iCloud.",
                    ephemeralAnnotation: .action { controller in
                        guard SyncEngine.isSyncEnabled else {
                            let alert = AlertViewController(
                                title: "Error Occurred",
                                message: "iCloud synchronization is not enabled",
                            ) { context in
                                context.addAction(title: "OK", attribute: .accent) {
                                    context.dispose()
                                }
                            }
                            controller.present(alert, animated: true)
                            return
                        }

                        let alert = AlertViewController(
                            title: "Delete iCloud Data",
                            message: "This will remove your synced data from iCloud for this app. Local data on this device will remain.",
                        ) { context in
                            context.addAction(title: "Cancel") {
                                context.dispose()
                            }
                            context.addAction(title: "Delete", attribute: .accent) {
                                context.dispose {
                                    Indicator.progress(title: "Deleting...", controller: controller) { completion in
                                        try await syncEngine.deleteServerData()
                                        await completion {}
                                    }
                                }
                            }
                        }
                        controller.present(alert, animated: true)
                    },
                ).createView()
                stackView.addArrangedSubviewWithMargin(deleteICloud)
                stackView.addArrangedSubview(SeparatorView())
            } else {
                let deleteICloud = ConfigurableObject(
                    icon: "icloud.slash",
                    title: "Delete iCloud Data ...",
                    explain: "Not available on this iOS version.",
                    ephemeralAnnotation: .action { _ in },
                ).createView()
                deleteICloud.isUserInteractionEnabled = false
                stackView.addArrangedSubviewWithMargin(deleteICloud)
                stackView.addArrangedSubview(SeparatorView())
            }

            let resetApp = ConfigurableObject(
                icon: "arrow.counterclockwise",
                title: "Reset App",
                explain: "If you encounter any issues, you can try to reset the app. This will remove all content and reset the entire database.",
                ephemeralAnnotation: .action { controller in
                    let alert = AlertViewController(
                        title: "Reset App",
                        message: "Are you sure you want to remove all content and reset the entire database? App will close after reset.",
                    ) { context in
                        context.addAction(title: "Cancel") {
                            context.dispose()
                        }
                        context.addAction(title: "Reset", attribute: .accent) {
                            context.dispose {
                                // 停掉同步,避免同步继续执行会占用db连接，导致后面无法关闭db
                                try? await syncEngine.stopSyncIfNeeded()
                                SyncEngine.resetCachedState()
                                try? FileManager.default.removeItem(at: FileManager.default.temporaryDirectory)
                                try? FileManager.default.removeItem(at: ModelManager.shared.localModelDir)

                                // 在主线程中释放db链接
                                sdb.reset()
                                terminateApplication()
                            }
                        }
                    }
                    controller.present(alert, animated: true)
                },
            ).createView()

            stackView.addArrangedSubviewWithMargin(resetApp)
            stackView.addArrangedSubview(SeparatorView())

            stackView.addArrangedSubviewWithMargin(
                ConfigurableSectionFooterView().with(
                    footer: "These operations cannot be undone.",
                ),
            ) { $0.top /= 2 }
            stackView.addArrangedSubview(SeparatorView())
        }
    }
}
