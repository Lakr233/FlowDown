import AlertController
import Combine
import ConfigurableKit
import Storage
import UIKit
import UniformTypeIdentifiers

func menuAction(
    _ title: String.LocalizationValue, subtitle: String? = nil, icon: String? = nil,
    attributes: UIMenuElement.Attributes = [], state: UIMenuElement.State = .off,
    handler: @escaping () -> Void,
) -> UIAction {
    UIAction(title: String(localized: title), subtitle: subtitle, image: icon.flatMap(UIImage.init(systemName:)), attributes: attributes, state: state) { _ in handler() }
}

func inlineMenu(_ children: [UIMenuElement]) -> UIMenu {
    UIMenu(title: "", options: [.displayInline], children: children)
}

func inlineMenu(_ title: String.LocalizationValue, icon: String? = nil, _ children: [UIMenuElement]) -> UIMenu {
    UIMenu(title: String(localized: title), image: icon.flatMap(UIImage.init(systemName:)), options: [.displayInline], children: children)
}

extension DisposableExporter {
    func run(anchor barItem: UIBarButtonItem?, fallback: UIView, presenter: UIViewController, mode: RunMode = .file) {
        if let barItem { run(anchor: barItem, presenter: presenter, mode: mode) } else { run(anchor: fallback, mode: mode) }
    }
}

class SettingPageController: StackScrollController {
    init(title: String.LocalizationValue) {
        super.init(nibName: nil, bundle: nil)
        self.title = String(localized: title)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError() }
}

extension SettingPageController {
    func addSeparator() { stackView.addArrangedSubview(SeparatorView()) }
    func addRows(_ objects: [ConfigurableObject]) { objects.forEach { addRow($0.createView()) } }

    func addHeader(_ title: String.LocalizationValue) {
        stackView.addArrangedSubviewWithMargin(ConfigurableSectionHeaderView().with(header: title)) { $0.bottom /= 2 }
        addSeparator()
    }

    func addFooter(_ text: String.LocalizationValue, zeroBottom: Bool = false, separator: Bool = true) {
        stackView.addArrangedSubviewWithMargin(ConfigurableSectionFooterView().with(footer: text)) {
            $0.top /= 2
            if zeroBottom { $0.bottom = 0 }
        }
        if separator { addSeparator() }
    }

    func addRawFooter(_ text: String, separator: Bool = true) {
        stackView.addArrangedSubviewWithMargin(ConfigurableSectionFooterView().with(rawFooter: text))
        if separator { addSeparator() }
    }

    @discardableResult
    func addRow(_ view: UIView, separator: Bool = true, adjustMargin: (inout UIEdgeInsets) -> Void = { _ in }) -> UIView {
        stackView.addArrangedSubviewWithMargin(view, adjustMargin: adjustMargin)
        if separator { addSeparator() }
        return view
    }

    func addIdentifierFooter(image: UIImage?, tintColor: UIColor = .label.withAlphaComponent(0.25), identifier: String) {
        stackView.addArrangedSubviewWithMargin(UIView())
        stackView.addArrangedSubviewWithMargin(UIImageView(image: image).with {
            $0.tintColor = tintColor
            $0.contentMode = .scaleAspectFit
            $0.snp.makeConstraints { $0.width.height.equalTo(24) }
        }) { $0.bottom /= 2 }
        stackView.addArrangedSubviewWithMargin(UILabel().with {
            $0.font = .rounded(ofSize: UIFont.preferredFont(forTextStyle: .footnote).pointSize, weight: .regular)
            $0.textColor = .label.withAlphaComponent(0.25)
            $0.numberOfLines = 0
            $0.text = identifier
            $0.textAlignment = .center
        }) { $0.top /= 2 }
        stackView.addArrangedSubviewWithMargin(UIView())
    }

    private func configureRow<V: ConfigurableView>(_ view: V, icon: String, title: String.LocalizationValue, description: String.LocalizationValue) -> V {
        view.configure(icon: UIImage(systemName: icon))
        view.configure(title: title)
        view.configure(description: description)
        return view
    }

    /// Only tells something: without a control, the text has the full width.
    func addTextRow(icon: String, title: String.LocalizationValue, description: String.LocalizationValue) {
        let view = configureRow(ConfigurableView(), icon: icon, title: title, description: description)
        view.contentContainer.isHidden = true
        addRow(view)
    }

    func makeInfoRow(icon: String, title: String.LocalizationValue, description: String.LocalizationValue, value: String? = nil, tap: ((ConfigurableInfoView) -> Void)? = nil) -> ConfigurableInfoView {
        configureRow(ConfigurableInfoView(), icon: icon, title: title, description: description).with {
            if let value { $0.configure(value: value) }
            if let tap { $0.setTapBlock(tap) }
        }
    }

    @discardableResult
    func addInfoRow(icon: String, title: String.LocalizationValue, description: String.LocalizationValue, value: String? = nil, menu: ((ConfigurableInfoView) -> [UIMenuElement])? = nil, tap: ((ConfigurableInfoView) -> Void)? = nil) -> ConfigurableInfoView {
        let view = makeInfoRow(icon: icon, title: title, description: description, value: value, tap: tap)
        if let menu { view.use { [weak view] in view.map(menu) ?? [] } }
        addRow(view)
        return view
    }

    @discardableResult
    func addToggleRow(icon: String, title: String.LocalizationValue, description: String.LocalizationValue, isOn: Bool, onChange: @escaping (Bool) -> Void = { _ in }) -> ConfigurableToggleActionView {
        let view = configureRow(ConfigurableToggleActionView(), icon: icon, title: title, description: description).with {
            $0.boolValue = isOn
            $0.actionBlock = onChange
        }
        addRow(view)
        return view
    }

    @discardableResult
    func addActionRow(icon: String, title: String.LocalizationValue, description: String.LocalizationValue, destructive: Bool = false, action: @escaping @MainActor (UIViewController) -> Void) -> ConfigurableActionView {
        let view = configureRow(ConfigurableActionView { controller in await MainActor.run { action(controller) } }, icon: icon, title: title, description: description).with {
            if destructive {
                [$0.titleLabel, $0.descriptionLabel].forEach { $0.textColor = .systemRed }
                [$0.iconView, $0.imageView].forEach { $0.tintColor = .systemRed }
            }
        }
        addRow(view)
        return view
    }

    @discardableResult
    func addContextLengthRow(
        current: @escaping @MainActor () -> ModelContextLength?,
        menuTitle: String.LocalizationValue? = nil,
        onSelect: @escaping (ModelContextLength) -> Void,
    ) -> ConfigurableInfoView {
        addInfoRow(
            icon: "list.bullet", title: "Context",
            description: "The context length for inference refers to the amount of information the model can retain and process at a given time. This context serves as the model’s memory, allowing it to understand and generate responses based on prior input.",
            value: current()?.title ?? String(localized: "Not Configured"),
            menu: { view in
                let active = current()
                let actions = ModelContextLength.allCases.map { item in
                    UIAction(title: item.title, image: UIImage(systemName: item.icon), state: active == item ? .on : .off) { _ in
                        onSelect(item)
                        view.configure(value: item.title)
                    }
                }
                return menuTitle.map { [inlineMenu($0, actions)] } ?? actions
            },
        )
    }

    @discardableResult
    func addContextLengthRow(
        current: ModelContextLength?,
        menuTitle: String.LocalizationValue? = nil,
        onSelect: @escaping (ModelContextLength) -> Void,
    ) -> ConfigurableInfoView {
        var selected = current
        return addContextLengthRow(current: { selected }, menuTitle: menuTitle) { item in
            selected = item
            onSelect(item)
        }
    }

    func refreshUI() {
        stackView.arrangedSubviews.forEach { $0.removeFromSuperview() }
        setupContentViews()
        for case let separator as SeparatorView in stackView.subviews {
            separator.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([separator.heightAnchor.constraint(equalToConstant: 1), separator.widthAnchor.constraint(equalTo: stackView.widthAnchor)])
        }
    }

    func observePopWhenRemoved<P: Publisher>(_ publisher: P, contains: @escaping (P.Output) -> Bool, storeIn cancellables: inout Set<AnyCancellable>) where P.Failure == Never, P.Output: Equatable {
        publisher.removeDuplicates().ensureMainThread().delay(for: .seconds(0.5), scheduler: DispatchQueue.main)
            .sink { [weak self] value in if let self, isVisible, !contains(value) { navigationController?.popViewController(animated: true) } }
            .store(in: &cancellables)
    }
}

extension UIViewController {
    func presentSettingAlert(
        title: String.LocalizationValue, message: String.LocalizationValue,
        confirmTitle: String.LocalizationValue = "OK", confirmAttribute: ActionContext.Action.Attribute = .accent,
        cancelTitle: String.LocalizationValue? = nil, allowSimpleDispose: Bool = false,
        onCancel: (@MainActor () async -> Void)? = nil, onConfirm: (@MainActor () async -> Void)? = nil,
    ) {
        present(AlertViewController(title: title, message: message) { context in
            if allowSimpleDispose { context.allowSimpleDispose() }
            if let cancelTitle {
                context.addAction(title: cancelTitle) { if let onCancel { context.dispose { await onCancel() } } else { context.dispose() } }
            }
            context.addAction(title: confirmTitle, attribute: confirmAttribute) { if let onConfirm { context.dispose { await onConfirm() } } else { context.dispose() } }
        }, animated: true)
    }

    func presentInputAlert(title: String.LocalizationValue, message: String.LocalizationValue = "", placeholder: String.LocalizationValue, text: String, onConfirm: @escaping @MainActor (String) -> Void) {
        present(AlertInputViewController(title: title, message: message, placeholder: placeholder, text: text, onConfirm: onConfirm), animated: true)
    }

    func presentFilePicker(types: [UTType], delegate: UIDocumentPickerDelegate, asCopy: Bool = false, multiple: Bool = true, title: String.LocalizationValue? = nil) {
        present(UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: asCopy).with {
            $0.delegate = delegate
            $0.allowsMultipleSelection = multiple
            if let title {
                $0.title = String(localized: title)
                $0.modalPresentationStyle = .formSheet
            }
        }, animated: true)
    }

    func presentJsonMapEditor(title: String.LocalizationValue, text: String, onSave: @escaping @MainActor ([String: String], _ wasEdited: Bool) -> Void) {
        let editor = JsonStringMapEditorController(text: text.isEmpty ? "{}" : text)
        editor.title = String(localized: title)
        editor.collectEditedContent { [weak editor] in
            if let object = try? JSONDecoder().decode([String: String].self, from: Data($0.utf8)) { onSave(object, editor?.wasEdited == true) }
        }
        navigationController?.pushViewController(editor, animated: true)
    }

    func presentBatchImport(
        urls: [URL], progressTitle: String.LocalizationValue,
        partialFailureMessage: @escaping @Sendable (Int, Int) -> String.LocalizationValue,
        successTitle: @escaping @Sendable (Int) -> String.LocalizationValue,
        importItem: @escaping @Sendable (Data) async throws -> Void,
    ) {
        guard !urls.isEmpty else { return }
        Indicator.progress(title: progressTitle, controller: self) { completion in
            var success = 0
            var failure: [Error] = []
            for url in urls {
                do {
                    _ = url.startAccessingSecurityScopedResource()
                    defer { url.stopAccessingSecurityScopedResource() }
                    try await importItem(Data(contentsOf: url))
                    success += 1
                } catch { failure.append(error) }
            }
            if success == 0, let firstError = failure.first { throw firstError }
            await completion {
                if !failure.isEmpty { self.presentSettingAlert(title: "Import Failed", message: partialFailureMessage(success, failure.count), allowSimpleDispose: true) }
                else { Indicator.present(title: successTitle(success), preset: .done, referencingView: self.view) }
            }
        }
    }

    @discardableResult
    func attachSearchController(
        placeholder: String.LocalizationValue, delegate: (UISearchControllerDelegate & UISearchBarDelegate)? = nil,
        resultsUpdater: UISearchResultsUpdating? = nil, stacked: Bool = true,
    ) -> UISearchController {
        let search = UISearchController(searchResultsController: nil).with {
            $0.delegate = delegate
            $0.searchResultsUpdater = resultsUpdater
            $0.obscuresBackgroundDuringPresentation = false
            $0.searchBar.placeholder = String(localized: placeholder)
            $0.searchBar.autocapitalizationType = .none
            $0.searchBar.autocorrectionType = .no
            $0.searchBar.delegate = delegate
        }
        navigationItem.searchController = search
        navigationItem.hidesSearchBarWhenScrolling = false
        if stacked {
            navigationItem.preferredSearchBarPlacement = .stacked
            search.hidesNavigationBarDuringPresentation = false
        }
        return search
    }

    func deferredMenu(title: String = "", _ builder: @escaping @MainActor () -> [UIMenuElement]) -> UIMenu {
        UIMenu(title: title, children: [UIDeferredMenuElement.uncached { $0(builder()) }])
    }

    func makeEditorNavBarItems(doneSelector: Selector, actionsItem: UIBarButtonItem, menu: UIMenu) -> [UIBarButtonItem] {
        let doneItem = UIBarButtonItem.duoDoneItem(target: self, action: doneSelector)
        actionsItem.title = String(localized: "More Actions")
        actionsItem.accessibilityLabel = String(localized: "More Actions")
        actionsItem.applyDuoPriority(.low)
        MenuHost.attachMenu(menu, to: actionsItem)
        return [doneItem, actionsItem]
    }
}

final class ConfigurablePageCell: UITableViewCell {
    let content = ConfigurablePageView { fatalError() }

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear
        selectionStyle = .none
        clipsToBounds = true
        let wrapper = AutoLayoutMarginView(content)
        contentView.addSubview(wrapper)
        wrapper.snp.makeConstraints { $0.edges.equalToSuperview() }
        content.configure(icon: .modelLocal)
        content.isUserInteractionEnabled = false
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError() }

    func configure(icon: UIImage = .modelLocal, title: String, description: String) {
        content.configure(icon: icon)
        content.configure(title: title)
        content.configure(description: description)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        preservesSuperviewLayoutMargins = false
        separatorInset = .zero
        layoutMargins = .zero
    }
}

final class ContextMenuDelegate: NSObject, UIContextMenuInteractionDelegate {
    private let identifier: MenuItemID
    private let buildMenu: @MainActor () -> UIMenu?

    init(identifier: MenuItemID = MenuItemID(rawValue: "contextMenu:row"), _ buildMenu: @escaping @MainActor () -> UIMenu?) {
        self.identifier = identifier
        self.buildMenu = buildMenu
    }

    func contextMenuInteraction(_: UIContextMenuInteraction, configurationForMenuAtLocation _: CGPoint) -> UIContextMenuConfiguration? {
        MenuHost.makeContextMenuConfiguration(identifier: identifier) { [weak self] in
            self?.buildMenu()
        }
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, previewForHighlightingMenuWithConfiguration _: UIContextMenuConfiguration) -> UITargetedPreview? {
        MenuPreview.targetedPreview(for: interaction.view)
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, previewForDismissingMenuWithConfiguration _: UIContextMenuConfiguration) -> UITargetedPreview? {
        MenuPreview.targetedPreview(for: interaction.view)
    }
}

@MainActor
enum ModelActions {
    static func verifyLocal(identifier: LocalModel.ID, from controller: UIViewController) {
        if let model = ModelManager.shared.localModel(identifier: identifier) { verify(from: controller) { ModelManager.shared.testLocalModel(model, completion: $0) } }
    }

    static func verifyCloud(identifier: CloudModel.ID, from controller: UIViewController) {
        if let model = ModelManager.shared.cloudModel(identifier: identifier) { verify(from: controller) { ModelManager.shared.testCloudModel(model, completion: $0) } }
    }

    private static func verify(from controller: UIViewController, run: @escaping (@escaping (Result<Void, Error>) -> Void) -> Void) {
        Indicator.progress(title: "Verifying Model", controller: controller) { completion in
            let result = await withCheckedContinuation { cont in run { cont.resume(returning: $0) } }
            try result.get()
            await completion { Indicator.present(title: "Model Verified", referencingView: controller.view) }
        }
    }

    static func exportLocal(identifier: LocalModel.ID, from controller: UIViewController, barItem: UIBarButtonItem? = nil) {
        guard let model = ModelManager.shared.localModel(identifier: identifier) else { return }
        Indicator.progress(title: "Exporting Model", controller: controller) { updateProgress, completion in
            let progress = Progress(totalUnitCount: 0)
            let report: @Sendable (Progress, NSKeyValueObservedChange<Int64>) -> Void = { p, _ in
                let percent = p.totalUnitCount > 0 ? Int((p.fractionCompleted * 100).rounded()) : 0
                Task { @MainActor in updateProgress("\(percent)%") }
            }
            let obs1 = progress.observe(\.completedUnitCount, options: [.initial, .new], changeHandler: report)
            let obs2 = progress.observe(\.totalUnitCount, options: [.new], changeHandler: report)
            defer {
                obs1.invalidate()
                obs2.invalidate()
            }
            let url: URL? = await withCheckedContinuation { cont in
                ModelManager.shared.pack(model: model, progress: progress) { url, _ in cont.resume(returning: url) }
            }
            guard let url else { throw NSError() }
            await completion {
                // A local model package (the MLX weights) is not copied into Exports (`PublicFolder`).
                DisposableExporter(deletableItem: url, title: "Export Model", keepsPublicCopy: false)
                    .run(anchor: barItem, fallback: controller.navigationController?.view ?? controller.view, presenter: controller)
            }
        }
    }

    static func exportCloud(identifier: CloudModel.ID, from controller: UIViewController, barItem: UIBarButtonItem? = nil) {
        guard let model = ModelManager.shared.cloudModel(identifier: identifier) else { return }
        do {
            let suffix = barItem != nil ? model.auxiliaryIdentifier : ""
            DisposableExporter(
                data: try ModelManager.shared.exportCloudModelData(identifier: identifier),
                name: "Export-\(model.modelDisplayName.sanitizedFileName)\(suffix)",
                pathExtension: ModelManager.flowdownModelConfigurationExtension,
                title: "Export Model",
                keepsPublicCopy: false,
            ).run(anchor: barItem, fallback: controller.view, presenter: controller)
        } catch { Logger.model.errorFile("failed to export model: \(error.logCode)") }
    }

    @discardableResult
    static func duplicateCloud(identifier: CloudModel.ID, insertCopy: Bool = false) -> CloudModel? {
        let newID = UUID().uuidString
        ModelManager.shared.editCloudModel(identifier: identifier) {
            $0.update(\.objectId, to: newID)
            $0.update(\.model_identifier, to: "")
            $0.update(\.creation, to: $0.modified)
        }
        guard let model = ModelManager.shared.cloudModel(identifier: newID) else { return nil }
        if insertCopy { ModelManager.shared.insertCloudModel(model) }
        return model
    }
}

extension ModelContextServer {
    var exportBaseName: String {
        if let url = URL(string: endpoint), let host = url.host { return host }
        return name.isEmpty ? "MCPServer" : name
    }
}
