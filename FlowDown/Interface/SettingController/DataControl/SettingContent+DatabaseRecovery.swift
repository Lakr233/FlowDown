//
//  SettingContent+DatabaseRecovery.swift
//  FlowDown
//
//  Lists the databases set aside because they could not be opened, and recovers the one picked.
//

import AlertController
import ConfigurableKit
import Storage
import UIKit

extension SettingController.SettingContent {
    class DatabaseRecoveryController: StackScrollController {
        init() {
            super.init(nibName: nil, bundle: nil)
            title = String(localized: "Try Recovering Database")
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

            let candidates = DatabaseRecovery.main.candidates()
            for candidate in candidates {
                let date = candidate.date.formatted(date: .abbreviated, time: .shortened)
                let size = ByteCountFormatter.string(fromByteCount: candidate.size, countStyle: .file)
                let view = ConfigurableObject(
                    icon: "cylinder.split.1x2",
                    title: "\(date)",
                    explain: "\(size)",
                    ephemeralAnnotation: .action { [weak self] controller in
                        self?.check(candidate, from: controller)
                    },
                ).createView()
                stackView.addArrangedSubviewWithMargin(view)
                stackView.addArrangedSubview(SeparatorView())
            }

            let footer = ConfigurableSectionFooterView()
            if candidates.isEmpty {
                footer.with(footer: "No database to recover.")
            } else {
                footer.with(
                    footer: "When FlowDown can't open its database, it sets the database aside and starts with an empty one. Recovering a database replaces the current data, which is kept aside on this device, not deleted.",
                )
            }
            stackView.addArrangedSubviewWithMargin(footer) { $0.top /= 2 }
            stackView.addArrangedSubview(SeparatorView())
        }

        /// Opens the database read-only first; nothing changes unless it can be opened and the user confirms.
        private func check(_ candidate: DatabaseRecovery.Candidate, from controller: UIViewController) {
            Indicator.progress(title: "Checking...", controller: controller) { completion in
                let result = Result { try DatabaseRecovery.main.probe(candidate) }
                await completion { [weak self] in
                    switch result {
                    case .success:
                        self?.presentConfirmation(for: candidate, from: controller)
                    case .failure:
                        self?.presentCheckFailure(from: controller)
                    }
                }
            }
        }

        private func presentCheckFailure(from controller: UIViewController) {
            let alert = AlertViewController(
                title: "Unable to Open This Database",
                message: "This database is damaged or isn't a FlowDown database. Nothing was changed.",
            ) { context in
                context.allowSimpleDispose()
                context.addAction(title: "OK", attribute: .accent) {
                    context.dispose()
                }
            }
            controller.present(alert, animated: true)
        }

        private func presentConfirmation(for candidate: DatabaseRecovery.Candidate, from controller: UIViewController) {
            let alert = AlertViewController(
                title: "Recover This Database?",
                message: "It replaces the current data, which is kept aside on this device, not deleted. The app will close afterward. Open it again to finish.",
            ) { context in
                context.addAction(title: "Cancel") {
                    context.dispose()
                }
                context.addAction(title: "Recover", attribute: .accent) {
                    context.dispose {
                        Indicator.progress(title: "Recovering...", controller: controller) { _ in
                            await DataMaintenance.recoverDatabase(from: candidate)
                        }
                    }
                }
            }
            controller.present(alert, animated: true)
        }
    }
}
