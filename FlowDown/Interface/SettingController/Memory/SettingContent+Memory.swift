//
//  SettingContent+Memory.swift
//  FlowDown
//
//  Created by Alan Ye on 8/14/25.
//

import AlertController
import Combine
import ConfigurableKit
import Foundation
import Storage
import UIKit

extension SettingController.SettingContent {
    class MemoryController: StackScrollController {
        init() {
            super.init(nibName: nil, bundle: nil)
            title = String(localized: "Memory Management")
        }

        @available(*, unavailable)
        required init?(coder _: NSCoder) {
            fatalError()
        }

        /// Holds Export and Clear All; the export's share sheet anchors here.
        private let actionsBarItem = UIBarButtonItem(
            image: UIImage(systemName: "ellipsis.circle"),
            style: .plain,
            target: nil,
            action: nil,
        )

        /// The stored memories, listed under the settings.
        private let memoryListView = MemoryListView()

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .background

            actionsBarItem.title = String(localized: "More Actions")
            actionsBarItem.accessibilityLabel = String(localized: "More Actions")
            actionsBarItem.menu = UIMenu(children: [
                UIAction(
                    title: String(localized: "Export Memories"),
                    image: UIImage(systemName: "square.and.arrow.up"),
                ) { [weak self] _ in
                    guard let self else { return }
                    Task { await self.exportMemories(from: self) }
                },
                UIAction(
                    title: String(localized: "Clear All Memories"),
                    image: UIImage(systemName: "trash"),
                    attributes: .destructive,
                ) { [weak self] _ in
                    guard let self else { return }
                    Task { await self.clearAllMemories(from: self) }
                },
            ])
            let addMemoryBarItem = UIBarButtonItem(
                systemItem: .add,
                primaryAction: UIAction { [weak self] _ in
                    self?.memoryListView.addMemory()
                },
            )
            navigationItem.rightBarButtonItems = [actionsBarItem, addMemoryBarItem]

            memoryListView.presenter = self
            memoryListView.reload()
        }

        override func setupContentViews() {
            super.setupContentViews()
            stackView.addArrangedSubview(SeparatorView())

            stackView.addArrangedSubviewWithMargin(MemorySetting.configurableObject.createView())
            stackView.addArrangedSubview(SeparatorView())

            // Proactive Memory Section
            stackView.addArrangedSubviewWithMargin(
                ConfigurableSectionHeaderView().with(
                    header: "Proactive Memory",
                ),
            ) { $0.bottom /= 2 }
            stackView.addArrangedSubview(SeparatorView())

            // Proactive memory is off while Memory is off, so the row is
            // dimmed and can't be used then. The chosen scope stays stored
            // and applies again once Memory is back on.
            let proactiveView = MemoryProactiveProvisionSetting.configurableObject.createView()
            proactiveView.subscribeToAvailability(
                MemorySetting.publisher(),
                initialValue: MemorySetting.isEnabled,
            )
            stackView.addArrangedSubviewWithMargin(proactiveView)
            stackView.addArrangedSubview(SeparatorView())

            // Memory List Section
            stackView.addArrangedSubviewWithMargin(
                ConfigurableSectionHeaderView().with(
                    header: "Memory List",
                ),
            ) { $0.bottom /= 2 }
            stackView.addArrangedSubview(memoryListView)
            stackView.addArrangedSubview(SeparatorView())
        }

        @MainActor
        private func exportMemories(from controller: UIViewController) async {
            do {
                let memories = try await MemoryStore.shared.getAllMemoriesAsync()

                guard !memories.isEmpty else {
                    let alert = AlertViewController(
                        title: "No Memories",
                        message: "There are no memories to export.",
                    ) { context in
                        context.allowSimpleDispose()
                        context.addAction(title: "OK", attribute: .accent) {
                            context.dispose()
                        }
                    }
                    controller.present(alert, animated: true)
                    return
                }

                let memoryData = memories.map { memory -> [String: Any] in
                    [
                        "id": memory.id,
                        "content": memory.content,
                        "timestamp": ISO8601DateFormatter().string(from: memory.creation),
                        "conversationId": memory.conversationId as Any,
                    ]
                }

                let jsonData = try JSONSerialization.data(withJSONObject: memoryData, options: .prettyPrinted)

                let tempDir = FileManager.default.temporaryDirectory
                let fileName = "memories_\(ISO8601DateFormatter().string(from: Date())).json"
                let fileURL = tempDir.appendingPathComponent(fileName)

                try jsonData.write(to: fileURL)

                DisposableExporter(deletableItem: fileURL, title: "Export Memories")
                    .run(anchor: actionsBarItem, presenter: controller)
            } catch {
                let alert = AlertViewController(
                    title: "Export Failed",
                    message: "Failed to export memories: \(error.localizedDescription)",
                ) { context in
                    context.allowSimpleDispose()
                    context.addAction(title: "OK", attribute: .accent) {
                        context.dispose()
                    }
                }
                controller.present(alert, animated: true)
            }
        }

        @MainActor
        private func clearAllMemories(from controller: UIViewController) async {
            let alert = AlertViewController(
                title: "Clear All Memories",
                message: "Are you sure you want to delete all stored memories? This action cannot be undone.",
            ) { context in
                context.addAction(title: "Cancel") {
                    context.dispose()
                }
                context.addAction(title: "Clear All", attribute: .accent) {
                    context.dispose {
                        do {
                            try await MemoryStore.shared.deleteAllMemoriesAsync()
                            await MainActor.run {
                                self.memoryListView.reload()
                                Indicator.present(
                                    title: "Memories Cleared",
                                    referencingView: controller.view,
                                )
                            }
                        } catch {
                            await MainActor.run {
                                let errorAlert = AlertViewController(
                                    title: "Error",
                                    message: "Failed to clear memories: \(error.localizedDescription)",
                                ) { context in
                                    context.allowSimpleDispose()
                                    context.addAction(title: "OK", attribute: .accent) {
                                        context.dispose()
                                    }
                                }
                                controller.present(errorAlert, animated: true)
                            }
                        }
                    }
                }
            }
            controller.present(alert, animated: true)
        }
    }
}
