//
//  SettingContent+Maintenance.swift
//  FlowDown
//
//  Clean Up, Erase All Data and Reset, moved out of Data Control.
//

import AlertController
import ConfigurableKit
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

            for object in [Self.cleanUp, Self.eraseAllData, Self.reset] {
                stackView.addArrangedSubviewWithMargin(object.createView())
                stackView.addArrangedSubview(SeparatorView())
            }
        }
    }
}

private extension SettingController.SettingContent.MaintenanceController {
    static var cleanUp: ConfigurableObject {
        ConfigurableObject(
            icon: "sparkles",
            title: "Clean Up",
            explain: "Clear the cache, temporary files, and unsent drafts.",
            ephemeralAnnotation: .action { controller in
                let alert = AlertViewController(
                    title: "Clean Up",
                    message: "Your conversations and settings won't be affected.",
                ) { context in
                    context.addAction(title: "Cancel") {
                        context.dispose()
                    }
                    context.addAction(title: "Clean Up", attribute: .accent) {
                        context.dispose {
                            DataMaintenance.cleanUp()
                            Indicator.present(
                                title: "Cleaned",
                                referencingView: controller.view,
                            )
                        }
                    }
                }
                controller.present(alert, animated: true)
            },
        )
    }

    static var eraseAllData: ConfigurableObject {
        ConfigurableObject(
            icon: "trash",
            title: "Erase All Data",
            explain: "Delete all conversations, memories, models, and other data, but keep settings.",
            ephemeralAnnotation: .action { controller in
                let alert = AlertViewController(
                    title: "Erase All Data?",
                    message: "This can't be undone. If iCloud Sync is on, the data is also deleted on your other devices.",
                ) { context in
                    context.addAction(title: "Cancel") {
                        context.dispose()
                    }
                    context.addAction(title: "Erase All", attribute: .accent) {
                        context.dispose {
                            // A failure shows its error; the transaction leaves the data as it was.
                            Indicator.progress(title: "Deleting...", controller: controller) { completion in
                                try await DataMaintenance.eraseAllData()
                                await completion {
                                    Indicator.present(
                                        title: "Deleted",
                                        referencingView: controller.view,
                                    )
                                }
                            }
                        }
                    }
                }
                controller.present(alert, animated: true)
            },
        )
    }

    static var reset: ConfigurableObject {
        ConfigurableObject(
            icon: "arrow.counterclockwise",
            title: "Reset",
            explain: "Delete all data and restore default settings, like a fresh install.",
            ephemeralAnnotation: .action { controller in
                // Deleting the iCloud data needs the sync engine, which runs only while iCloud Sync is on.
                let canDeleteICloudData = SyncEngine.isCloudSyncSupported && SyncEngine.isSyncEnabled
                let alert = AlertViewController(
                    title: "Reset Everything?",
                    message: "All data on this device is deleted and settings return to their defaults. This can't be undone. The app will close afterward.",
                ) { context in
                    let addCancel = {
                        context.addAction(title: "Cancel") {
                            context.dispose()
                        }
                    }
                    // Two buttons sit side by side with Cancel first, three stack with Cancel last.
                    if !canDeleteICloudData { addCancel() }
                    context.addAction(title: "Reset", attribute: .accent) {
                        context.dispose {
                            await DataMaintenance.reset()
                        }
                    }
                    if canDeleteICloudData {
                        context.addAction(title: "Reset and Delete iCloud Data", attribute: .accent) {
                            context.dispose {
                                // A failed deletion shows its error and leaves this device as it is.
                                Indicator.progress(title: "Deleting...", controller: controller) { completion in
                                    try await DataMaintenance.deleteICloudData()
                                    await completion {
                                        await DataMaintenance.reset()
                                    }
                                }
                            }
                        }
                        addCancel()
                    }
                }
                controller.present(alert, animated: true)
            },
        )
    }
}
