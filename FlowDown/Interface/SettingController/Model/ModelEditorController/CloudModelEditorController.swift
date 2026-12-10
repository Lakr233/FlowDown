//
//  CloudModelEditorController.swift
//  FlowDown
//
//  Created by 秋星桥 on 1/26/25.
//

import AlertController
import Combine
import ConfigurableKit
import Storage
import UIKit

class CloudModelEditorController: StackScrollController {
    let identifier: CloudModel.ID

    var cancellables: Set<AnyCancellable> = .init()
    private var shouldPresentAuthorizationOnAppear: Bool
    weak var tokenInfoView: ConfigurableInfoView?
    weak var responseFormatInfoView: ConfigurableInfoView?
    let serverModelListLoader = ServerModelListLoader()
    /// Holds the model actions; exports started from it anchor their share sheet here.
    let actionsBarItem = UIBarButtonItem(
        image: UIImage(systemName: "ellipsis"),
        style: .plain,
        target: nil,
        action: nil,
    )

    init(identifier: CloudModel.ID, presentAuthorizationOnAppear: Bool = false) {
        self.identifier = identifier
        shouldPresentAuthorizationOnAppear = presentAuthorizationOnAppear
        super.init(nibName: nil, bundle: nil)
        title = String(localized: "Edit Model")
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError()
    }

    deinit {
        cancellables.forEach { $0.cancel() }
        cancellables.removeAll()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .background
        navigationItem.rightBarButtonItems = buildNavBarItems()

        ModelManager.shared.cloudModels
            .removeDuplicates()
            .ensureMainThread()
            .delay(for: .seconds(0.5), scheduler: DispatchQueue.main)
            .sink { [weak self] values in
                guard let self, isVisible else { return }
                guard values.contains(where: { $0.id == self.identifier }) else {
                    navigationController?.popViewController(animated: true)
                    return
                }
            }
            .store(in: &cancellables)

        // Prefetch so the Model Identifier menu usually has the server list on first open.
        if let model = ModelManager.shared.cloudModel(identifier: identifier) {
            _ = serverModelListLoader.load(.init(model: model))
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if shouldPresentAuthorizationOnAppear {
            shouldPresentAuthorizationOnAppear = false
            if let tokenInfoView {
                presentAuthorizationEditor(for: tokenInfoView)
            }
        }
    }

    override func setupContentViews() {
        super.setupContentViews()
        renderContent()
    }

    @objc func checkTapped() {
        navigationController?.popViewController()
    }
}

private extension CloudModelEditorController {
    func buildNavBarItems() -> [UIBarButtonItem] {
        let confirmItem = UIBarButtonItem(
            image: UIImage(systemName: "checkmark"),
            style: .done,
            target: self,
            action: #selector(checkTapped),
        )
        confirmItem.title = String(localized: "Done")
        let actionsItem = actionsBarItem
        actionsItem.title = String(localized: "More Actions")
        actionsItem.accessibilityLabel = String(localized: "More Actions")
        actionsItem.menu = buildActionsMenu()
        return [confirmItem, actionsItem]
    }
}
