import Combine
import ConfigurableKit
import MLX
import Storage
import UIKit

extension ModelCapabilities {
    static var localModelEditable: [ModelCapabilities] = [.visual, .tool]
}

private let dateFormatter = DateFormatter().with {
    $0.dateStyle = .short
    $0.timeStyle = .short
}

class LocalModelEditorController: SettingPageController {
    let identifier: LocalModel.ID
    var cancellables: Set<AnyCancellable> = []
    let actionsBarItem = UIBarButtonItem.duoItem(
        title: String(localized: "More Actions"),
        symbol: "ellipsis",
        priority: .low,
    )
    lazy var menuHost = MenuHost.makeModelHost(
        viewController: self,
        screen: .modelEditorBar,
        barItemProvider: { [weak self] in self?.actionsBarItem },
        onDidDelete: { [weak self] _, _ in self?.navigationController?.popViewController(animated: true) },
    )
    /// `UIContextMenuInteraction` holds its delegate weakly, so the controller keeps them alive.
    private var contextMenuDelegates: [any UIContextMenuInteractionDelegate] = []

    init(identifier: LocalModel.ID) {
        self.identifier = identifier
        super.init(title: "Edit Model")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.rightBarButtonItems = makeEditorNavBarItems(
            doneSelector: #selector(checkTapped), actionsItem: actionsBarItem,
            menu: menuHost.barButtonMenu(
                subject: { [identifier] in ModelMenuExecutor.subject(forLocalModelID: identifier) },
                facts: { MenuFacts() },
            ),
        )
        observePopWhenRemoved(ModelManager.shared.localModels, contains: { [identifier] in $0.contains { $0.id == identifier } }, storeIn: &cancellables)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !MLX.GPU.isSupported else { return }
        presentSettingAlert(title: "Unsupported", message: "Your device does not support MLX.", allowSimpleDispose: true, onConfirm: { [weak self] in
            self?.navigationController?.popViewController()
        })
    }

    @objc func checkTapped() { navigationController?.popViewController() }

    @MainActor
    @objc func deleteTapped() {
        guard let subject = ModelMenuExecutor.subject(forLocalModelID: identifier) else { return }
        let plan = MenuPlanner.plan(subject: subject, place: menuHost.place, surface: .barButton, facts: MenuFacts())
        if case let .item(deleteItem) = plan.sections.last?.last {
            menuHost.execute(deleteItem, subject: subject)
        }
    }

    override func setupContentViews() {
        super.setupContentViews()
        let model = ModelManager.shared.localModel(identifier: identifier)

        addHeader("Metadata")
        let idView = addInfoRow(icon: "person.crop.square.filled.and.at.rectangle", title: "Identifier", description: "Unique identifier of this model.", value: model?.model_identifier ?? "")
        attachCopyMenu(to: idView, menuID: "localModelMeta:identifier", actionTitle: "Identifier", icon: "person.crop.square.filled.and.at.rectangle") { model?.model_identifier ?? "" }

        let sizeView = addInfoRow(
            icon: "internaldrive", title: "Size", description: "Model size on your local disk.",
            value: ByteCountFormatter.string(fromByteCount: Int64(model?.size ?? 0), countStyle: .file),
        )
        attachContextMenu(to: sizeView, menuID: "localModelMeta:size") { [weak sizeView, identifier] in
            UIMenu(children: [menuAction("Calibrate Size", icon: "internaldrive") {
                let newSize = ModelManager.shared.calibrateLocalModelSize(identifier: identifier)
                sizeView?.configure(value: ByteCountFormatter.string(fromByteCount: Int64(newSize), countStyle: .file))
            }])
        }

        let dateView = addInfoRow(
            icon: "timer", title: "Download Date", description: "The date when the model was downloaded.",
            value: dateFormatter.string(from: model?.downloaded ?? .distantPast),
        )
        attachCopyMenu(to: dateView, menuID: "localModelMeta:downloadDate", actionTitle: "Download Date", icon: "timer") { dateFormatter.string(from: model?.downloaded ?? .distantPast) }
        addFooter("Metadata of a local model cannot be changed.")

        addHeader("Capabilities")
        for cap in ModelCapabilities.localModelEditable {
            addToggleRow(icon: cap.icon, title: cap.title, description: cap.description, isOn: model?.capabilities.contains(cap) ?? false) { [weak self] value in
                guard let self else { return }
                ModelManager.shared.editLocalModel(identifier: identifier) { model in
                    if value { model.capabilities.insert(cap) } else { model.capabilities.remove(cap) }
                }
            }
        }
        addFooter("We cannot determine whether this model includes additional capabilities. However, if supported, features such as visual recognition can be enabled manually here. Please note that if the model does not actually support these capabilities, attempting to enable them may result in errors.", zeroBottom: true, separator: false)
        addFooter("Local models will use different loaders based on the selected capabilities. For visual models, make sure to enable visual capabilities. Selecting the wrong model capability may result in a crash. If you still cannot load, try switching the model.")

        addHeader("Parameters")
        addContextLengthRow(current: { [identifier] in ModelManager.shared.localModel(identifier: identifier)?.context }, menuTitle: "Context Length") { [weak self] item in
            if let self { ModelManager.shared.editLocalModel(identifier: identifier) { $0.context = item } }
        }
        addFooter("We cannot determine the context length supported by the model. Please choose the correct configuration here. Configuring a context length smaller than the capacity can save costs. A context that is too long may be truncated during inference.")
        addIdentifierFooter(image: .modelLocal, identifier: identifier)
    }

    private func attachContextMenu(to view: ConfigurableInfoView, menuID: String, buildMenu: @escaping @MainActor () -> UIMenu?) {
        let delegate = ContextMenuDelegate(identifier: MenuItemID(rawValue: menuID), buildMenu)
        contextMenuDelegates.append(delegate)
        view.valueLabel.addInteraction(UIContextMenuInteraction(delegate: delegate))
    }

    private func attachCopyMenu(to view: ConfigurableInfoView, menuID: String, actionTitle: String, icon: String, text: @escaping () -> String) {
        attachContextMenu(to: view, menuID: menuID) { [weak view] in
            UIMenu(title: "Copy", children: [
                UIAction(title: actionTitle, image: UIImage(systemName: icon)) { _ in
                    UIPasteboard.general.string = text()
                    if let view { Indicator.present(title: "Copied", referencingView: view) }
                },
            ])
        }
    }
}
