import Combine
import ConfigurableKit
import Storage
import UIKit

class CloudModelEditorController: SettingPageController {
    let identifier: CloudModel.ID
    var cancellables: Set<AnyCancellable> = []
    private var shouldPresentAuthorizationOnAppear: Bool
    weak var tokenInfoView: ConfigurableInfoView?
    weak var headerInfoView: ConfigurableInfoView?
    weak var responseFormatInfoView: ConfigurableInfoView?
    let serverModelListLoader = ServerModelListLoader()
    let actionsBarItem = UIBarButtonItem.duoItem(
        title: String(localized: "More Actions"),
        symbol: "ellipsis",
        priority: .low,
    )
    lazy var menuHost = MenuHost.makeModelHost(
        viewController: self,
        screen: .modelEditorBar,
        barItemProvider: { [weak self] in self?.actionsBarItem },
        onDuplicateCloud: { [weak self] _ in self?.duplicateCurrentModel() },
        onDidDelete: { [weak self] _, _ in self?.navigationController?.popViewController(animated: true) },
    )

    init(identifier: CloudModel.ID, presentAuthorizationOnAppear: Bool = false) {
        self.identifier = identifier
        shouldPresentAuthorizationOnAppear = presentAuthorizationOnAppear
        super.init(title: "Edit Model")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.rightBarButtonItems = makeEditorNavBarItems(
            doneSelector: #selector(checkTapped), actionsItem: actionsBarItem,
            menu: menuHost.barButtonMenu(
                subject: { [identifier] in ModelMenuExecutor.subject(forCloudModelID: identifier) },
                facts: { MenuFacts() },
            ),
        )
        observePopWhenRemoved(ModelManager.shared.cloudModels, contains: { [identifier] in $0.contains { $0.id == identifier } }, storeIn: &cancellables)
        ModelManager.shared.secretStateChangedPublisher
            .ensureMainThread()
            .sink { [weak self] _ in self?.refreshSecretIndicators() }
            .store(in: &cancellables)
        // Prefetch so the Model Identifier menu usually has the server list on first open.
        if let model = ModelManager.shared.cloudModel(identifier: identifier) { _ = serverModelListLoader.load(.init(model: model)) }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        refreshSecretIndicators()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard shouldPresentAuthorizationOnAppear else { return }
        shouldPresentAuthorizationOnAppear = false
        if let tokenInfoView { presentAuthorizationEditor(for: tokenInfoView) }
    }

    override func setupContentViews() {
        super.setupContentViews()
        renderContent()
    }

    @objc func checkTapped() { navigationController?.popViewController() }

    private func editModel(updatesSecrets: Bool = false, _ block: @escaping (inout CloudModel) -> Void) {
        ModelManager.shared.editCloudModel(identifier: identifier, updatesSecrets: updatesSecrets, block: block)
    }

    func renderContent() {
        let model = ModelManager.shared.cloudModel(identifier: identifier)
        let notConfigured = String(localized: "Not Configured")
        let configured = String(localized: "Configured")

        if let comment = model?.comment, !comment.isEmpty {
            addHeader("Comment")
            addRawFooter(comment)
        }

        addHeader("Metadata")
        let endpoint = model?.endpoint ?? ""
        addInfoRow(icon: "link", title: "Inference Endpoint", description: "This endpoint is used to send inference requests.", value: endpoint.isEmpty ? notConfigured : endpoint, menu: { [weak self] view in
            self?.buildEndpointMenu(for: self?.identifier ?? "", view: view) ?? []
        })
        tokenInfoView = addInfoRow(icon: "key.horizontal", title: "Authorization (Optional)", description: "This token is sent as a Bearer credential in the Authorization header.", value: authorizationDisplayValue(for: model), tap: { [weak self] view in
            guard let self, !presentAddressQuestion() else { return }
            presentAuthorizationEditor(for: view)
        })
        let modelID = model?.model_identifier ?? ""
        addInfoRow(icon: "circle", title: "Model Identifier", description: "The name of the model to be used.", value: modelID.isEmpty ? notConfigured : modelID, menu: { [weak self] view in
            self?.buildModelIdentifierMenu(for: self?.identifier ?? "", view: view) ?? []
        })
        addFooter("The endpoint needs to be written in full path to work. The path is usually /v1/chat/completions.", zeroBottom: true, separator: false)
        addFooter("After setting up, click the model identifier to edit it or retrieve a list from the server.")

        addHeader("Capabilities")
        for capability in ModelCapabilities.allCases {
            addToggleRow(icon: capability.icon, title: capability.title, description: capability.description, isOn: model?.capabilities.contains(capability) ?? false) { [weak self] value in
                self?.editModel { editable in
                    var capabilities = editable.capabilities
                    if value { capabilities.insert(capability) } else { capabilities.remove(capability) }
                    editable.assign(\.capabilities, to: capabilities)
                }
            }
        }
        addFooter("We cannot determine whether this model includes additional capabilities. However, if supported, features such as visual recognition can be enabled manually here. Please note that if the model does not actually support these capabilities, attempting to enable them may result in errors.")

        addHeader("Parameters")
        let name = model?.name ?? ""
        addInfoRow(icon: "tag", title: "Nickname", description: "Custom display name for this model.", value: name.isEmpty ? notConfigured : name, tap: { [weak self] view in
            guard let self, let current = ModelManager.shared.cloudModel(identifier: identifier) else { return }
            view.parentViewController?.presentInputAlert(title: "Edit Model Name", message: "Custom display name for this model.", placeholder: "Nickname (Optional)", text: current.name) { output in
                self.editModel { $0.update(\.name, to: output) }
                view.configure(value: output.isEmpty ? notConfigured : output)
            }
        })
        addContextLengthRow(current: { [identifier] in ModelManager.shared.cloudModel(identifier: identifier)?.context }) { [weak self] item in self?.editModel { $0.update(\.context, to: item) } }
        addFooter("We cannot determine the context length supported by the model. Please choose the correct configuration here. Configuring a context length smaller than the capacity can save costs. A context that is too long may be truncated during inference.")

        addHeader("Networking (Advanced)")
        headerInfoView = addInfoRow(icon: "pencil", title: "Header", description: "This value will be added to the request as additional header.", value: headerDisplayValue(for: model), tap: { [weak self] view in
            guard let self, !presentAddressQuestion(), let current = ModelManager.shared.cloudModel(identifier: identifier) else { return }
            let raw = (try? JSONSerialization.data(withJSONObject: current.headers, options: [.prettyPrinted, .sortedKeys])).flatMap { String(data: $0, encoding: .utf8) } ?? ""
            (view.parentViewController ?? self).presentJsonMapEditor(title: "Edit Header", text: raw) { object, _ in
                self.editModel(updatesSecrets: true) { $0.update(\.headers, to: object) }
                self.refreshSecretIndicators()
            }
        })
        let hasBody = !(model?.bodyFields.isEmpty ?? true) && !Self.isEmptyJsonObject(model?.bodyFields ?? "")
        addInfoRow(icon: "pencil", title: "Body Fields", description: "Configure inference-specific body fields here. The json key-value pairs you enter are merged into every request.", value: hasBody ? configured : notConfigured, tap: { [weak self] view in
            guard let self, let current = ModelManager.shared.cloudModel(identifier: identifier) else { return }
            let raw = current.bodyFields
            let editor = JsonEditorController(text: raw.isEmpty ? "{}" : (Self.prettyPrintedJson(from: raw) ?? raw))
            editor.title = String(localized: "Edit Fields")
            editor.secondaryMenuBuilder = { self.buildExtraBodyEditorMenu(controller: $0) }
            editor.onTextDidChange = { draft in
                let isEmpty = draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || Self.isEmptyJsonObject(draft)
                view.configure(value: isEmpty ? notConfigured : configured)
            }
            editor.collectEditedContent { result in
                guard let data = result.data(using: .utf8), (try? JSONSerialization.jsonObject(with: data)) != nil else { return }
                let normalized = Self.isEmptyJsonObject(result) ? "" : (Self.prettyPrintedJson(from: result) ?? result)
                self.editModel { $0.update(\.bodyFields, to: normalized) }
                view.configure(value: normalized.isEmpty ? notConfigured : configured)
            }
            view.parentViewController?.navigationController?.pushViewController(editor, animated: true)
        })
        responseFormatInfoView = addInfoRow(
            icon: "arrow.triangle.2.circlepath", title: "Content Format",
            description: "Select which format this model should use when performing network requests.",
            value: (model?.response_format ?? .default).localizedTitle,
            menu: { [weak self] view in
                guard let self else { return [] }
                let selected = ModelManager.shared.responseFormat(for: identifier)
                return CloudModel.ResponseFormat.allCases.map { format in
                    UIAction(title: format.localizedTitle, state: format == selected ? .on : .off) { [weak self] _ in
                        guard let self else { return }
                        ModelManager.shared.updateResponseFormat(for: identifier, to: format)
                        view.configure(value: format.localizedTitle)
                    }
                }
            },
        )
        addFooter("Extra headers and body fields can be used to fine-tune model behavior and performance, such as enabling reasoning or setting reasoning budgets. The specific parameters vary across different service providers—please refer to their official documentation.")
        addIdentifierFooter(image: .modelCloud, tintColor: .separator, identifier: identifier)
    }

    private func authorizationDisplayValue(for model: CloudModel?) -> String {
        if let missing = ModelManager.shared.missingSecretMessage(forCloudModel: identifier) {
            return missing
        }
        return (model?.token.isEmpty ?? true) ? String(localized: "Not Configured") : String(localized: "Configured")
    }

    private func headerDisplayValue(for model: CloudModel?) -> String {
        let isEmpty = model?.headers.isEmpty ?? true
        if isEmpty, let missing = ModelManager.shared.missingSecretMessage(forCloudModel: identifier) {
            return missing
        }
        return isEmpty ? String(localized: "Not Configured") : String(localized: "Configured")
    }

    /// Reads Keychain live (Ato question 1 item 1) so secrets arriving late from iCloud Keychain clear missing-key status automatically.
    func refreshSecretIndicators() {
        let model = ModelManager.shared.cloudModel(identifier: identifier)
        tokenInfoView?.configure(value: authorizationDisplayValue(for: model))
        headerInfoView?.configure(value: headerDisplayValue(for: model))
    }

    /// Asks before the credentials go to an address that was changed outside the app. Until then the editors would show no
    /// credentials, and saving there would replace the ones that are kept.
    private func presentAddressQuestion() -> Bool {
        guard let mismatch = ModelManager.shared.endpointOriginMismatch(for: identifier),
              let model = ModelManager.shared.cloudModel(identifier: identifier)
        else { return false }
        let before = mismatch.expectedOrigin
        let message: String.LocalizationValue
        switch mismatch.address {
        case .endpoint:
            let now = mismatch.actualOrigin ?? model.endpoint
            message = "The inference endpoint of this model was changed outside FlowDown.\n\nBefore: \(before)\nNow: \(now)\n\nYour authorization token is sent there only if you allow it."
        case .modelList:
            let now = mismatch.actualOrigin ?? model.model_list_endpoint
            message = "The address this model gets its model list from was changed outside FlowDown.\n\nBefore: \(before)\nNow: \(now)\n\nYour authorization token is sent there only if you allow it."
        }
        presentSettingAlert(title: "Send the Token to the New Address?", message: message, confirmTitle: "Allow", cancelTitle: "Cancel", onConfirm: { [weak self] in
            guard let self else { return }
            do {
                try ModelManager.shared.confirmEndpointOriginChange(mismatch, for: identifier)
            } catch {
                Logger.model.errorFile("[SmallFiles] failed to bind the new address of model \(identifier): \(error.logCode)")
                presentSettingAlert(title: "Error", message: "Your choice could not be saved. Please try again.")
                return
            }
            refreshSecretIndicators()
            guard !presentAddressQuestion(), let updated = ModelManager.shared.cloudModel(identifier: identifier) else { return }
            _ = serverModelListLoader.load(.init(model: updated))
        })
        return true
    }

    func presentAuthorizationEditor(for view: ConfigurableInfoView) {
        guard let currentModel = ModelManager.shared.cloudModel(identifier: identifier) else { return }
        let oldToken = currentModel.token
        let wasMissingSecret = ModelManager.shared.isMissingSecret(forCloudModel: currentModel.id)
        (view.parentViewController ?? self).presentInputAlert(
            title: "Edit Authorization (Optional)",
            message: "This token is sent as a Bearer credential in the Authorization header. Leave it blank if the endpoint does not require authentication.",
            placeholder: "Bearer token", text: currentModel.token,
        ) { [weak self] newToken in
            // An empty field that stays empty says nothing: the key may not be on this device yet.
            guard let self, !newToken.isEmpty || !oldToken.isEmpty else { return }
            ModelManager.shared.editCloudModel(identifier: currentModel.id, updatesSecrets: true) { $0.update(\.token, to: newToken) }
            refreshSecretIndicators()
            if let updated = ModelManager.shared.cloudModel(identifier: currentModel.id) { _ = serverModelListLoader.load(.init(model: updated)) }
            guard !wasMissingSecret else { return }
            let affected = ModelManager.shared.cloudModels.value.filter {
                $0.id != currentModel.id && $0.endpoint == currentModel.endpoint
                    && !ModelManager.shared.isMissingSecret(forCloudModel: $0.id)
                    && ModelManager.shared.cloudModel(identifier: $0.id)?.token == oldToken
            }
            guard !affected.isEmpty else { return }
            (view.parentViewController ?? self).presentSettingAlert(
                title: "Update All Models",
                message: "Would you like to apply the new Authorization token to all models with the same inference endpoint and current token?",
                confirmTitle: "Update All", cancelTitle: "Cancel",
                onConfirm: {
                    for item in affected {
                        ModelManager.shared.editCloudModel(identifier: item.id, updatesSecrets: true) { $0.update(\.token, to: newToken) }
                    }
                },
            )
        }
    }

    @MainActor
    func duplicateCurrentModel() {
        guard let nav = navigationController, let newModel = ModelActions.duplicateCloud(identifier: identifier) else { return }
        nav.popViewController(animated: true) { nav.pushViewController(CloudModelEditorController(identifier: newModel.id), animated: true) }
    }

    @MainActor
    @objc func deleteModel() {
        guard let subject = ModelMenuExecutor.subject(forCloudModelID: identifier) else { return }
        let plan = MenuPlanner.plan(subject: subject, place: menuHost.place, surface: .barButton, facts: MenuFacts())
        if case let .item(deleteItem) = plan.sections.last?.last {
            menuHost.execute(deleteItem, subject: subject)
        }
    }

    private func editAndCopyActions(copyText: String, onEdit: @escaping @MainActor () -> Void) -> [UIMenuElement] {
        var elements: [UIMenuElement] = [menuAction("Edit", icon: "character.cursor.ibeam", handler: onEdit)]
        if !copyText.isEmpty { elements.append(menuAction("Copy", icon: "doc.on.doc") { UIPasteboard.general.string = copyText }) }
        return elements
    }

    func buildEndpointMenu(for modelId: CloudModel.ID, view: ConfigurableInfoView) -> [UIMenuElement] {
        guard let model = ModelManager.shared.cloudModel(identifier: modelId) else { return [] }
        var elements = editAndCopyActions(copyText: model.endpoint) { [weak self, weak view] in
            guard let self, let infoView = view, let model = ModelManager.shared.cloudModel(identifier: modelId) else { return }
            infoView.parentViewController?.presentInputAlert(
                title: "Edit Endpoint", message: "This endpoint is used to send inference requests.",
                placeholder: "\("https://")", text: model.endpoint.isEmpty ? "https://" : model.endpoint,
            ) { [weak self, weak infoView] output in
                if let self, let infoView { applyEndpoint(output, toModel: model.id, view: infoView) }
            }
        }
        let existing = Set(ModelManager.shared.cloudModels.value.compactMap { $0.endpoint.isEmpty ? nil : $0.endpoint }).sorted()
        if !existing.isEmpty {
            elements.append(inlineMenu("Select from Existing", icon: "list.bullet", existing.map { endpoint in
                UIAction(title: endpoint) { [weak self, weak view] _ in
                    if let self, let infoView = view { applyEndpoint(endpoint, toModel: modelId, view: infoView) }
                }
            }))
        }
        return elements
    }

    func applyEndpoint(_ endpoint: String, toModel modelId: CloudModel.ID, view: ConfigurableInfoView) {
        let trimmed = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        ModelManager.shared.editCloudModel(identifier: modelId) { $0.update(\.endpoint, to: trimmed) }
        view.configure(value: trimmed.isEmpty ? String(localized: "Not Configured") : trimmed)
        guard !trimmed.isEmpty else { return }

        guard let inferred = CloudModel.ResponseFormat.inferredFormat(fromEndpoint: trimmed) else {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                (presentedViewController ?? self).presentSettingAlert(
                    title: "Unable to Match Request Format",
                    message: "This data has been saved, but we could not match a request format for this endpoint. This is usually a mistake. In most cases your request should end with /v1/chat/completions.",
                )
            }
            return
        }
        if ModelManager.shared.responseFormat(for: modelId) != inferred { ModelManager.shared.updateResponseFormat(for: modelId, to: inferred) }
        responseFormatInfoView?.configure(value: inferred.localizedTitle)
        if let model = ModelManager.shared.cloudModel(identifier: modelId),
           Set(CloudModel.ResponseFormat.allCases.map(\.defaultModelListEndpoint)).contains(model.model_list_endpoint)
        {
            ModelManager.shared.editCloudModel(identifier: modelId) { $0.update(\.model_list_endpoint, to: inferred.defaultModelListEndpoint) }
        }
    }

    func buildModelIdentifierMenu(for modelId: CloudModel.ID, view: ConfigurableInfoView) -> [UIMenuElement] {
        guard let model = ModelManager.shared.cloudModel(identifier: modelId) else { return [] }
        var elements = editAndCopyActions(copyText: model.model_identifier) { [weak view] in
            guard let view, let model = ModelManager.shared.cloudModel(identifier: modelId) else { return }
            view.parentViewController?.presentInputAlert(
                title: "Edit Model Identifier", message: "The name of the model to be used.",
                placeholder: "Model Identifier", text: model.model_identifier,
            ) { output in
                ModelManager.shared.editCloudModel(identifier: model.id) { $0.update(\.model_identifier, to: output) }
                view.configure(value: output.isEmpty ? String(localized: "Not Configured") : output)
            }
        }
        // Built synchronously from cache: async deferred completions crash Catalyst once the menu closes (#221, #243).
        let state = serverModelListLoader.load(.init(model: model))
        elements.append(buildServerSelectionElement(state: state, selectedModelID: model.model_identifier) { [weak view] selection in
            ModelManager.shared.editCloudModel(identifier: modelId) { $0.update(\.model_identifier, to: selection) }
            view?.configure(value: selection)
        })
        return elements
    }

    func buildServerSelectionElement(
        state: ServerModelListLoader.State,
        selectedModelID: String = "",
        selectionHandler: @escaping (String) -> Void,
    ) -> UIMenuElement {
        let serverTitle = String(localized: "Select from Server")
        let serverImage = UIImage(systemName: "icloud.and.arrow.down")
        switch state {
        case .loading:
            return UIMenu(title: serverTitle, image: serverImage, children: [menuAction("Loading...", attributes: .disabled) {}])
        case let .loaded(list) where list.isEmpty:
            return UIMenu(title: serverTitle, image: serverImage, children: [menuAction("(None)", attributes: .disabled) {}])
        case let .loaded(list):
            let grouped = groupedServerModels(from: list)
            // Enforce max submenu depth <= 1:
            // <= 12 models OR <= 1 scope -> 1-level "Select from Server" submenu with inline scope sections;
            // > 12 models AND multiple scopes -> top-level inline "Select from Server" section with 1-level scope submenus.
            if list.count <= 12 || grouped.count <= 1 {
                let inlineSections = grouped.map { group in
                    UIMenu(
                        title: group.scope.isEmpty ? String(localized: "Ungrouped") : group.scope,
                        image: UIImage(systemName: "folder"),
                        options: [.displayInline],
                        children: group.items.map { item in
                            UIAction(
                                title: item.displayName,
                                state: item.fullID == selectedModelID ? .on : .off,
                            ) { _ in selectionHandler(item.fullID) }
                        },
                    )
                }
                return UIMenu(title: serverTitle, image: serverImage, children: inlineSections)
            }
            let scopeSubmenus = grouped.map { group in
                UIMenu(
                    title: group.scope.isEmpty ? String(localized: "Ungrouped") : group.scope,
                    image: UIImage(systemName: "folder"),
                    children: group.items.map { item in
                        UIAction(
                            title: item.displayName,
                            state: item.fullID == selectedModelID ? .on : .off,
                        ) { _ in selectionHandler(item.fullID) }
                    },
                )
            }
            return UIMenu(title: serverTitle, image: serverImage, options: [.displayInline], children: scopeSubmenus)
        }
    }

    private func groupedServerModels(from list: [String]) -> [(scope: String, items: [(displayName: String, fullID: String)])] {
        var sections: [String: [(displayName: String, fullID: String)]] = [:]
        for item in list {
            if let slash = item.firstIndex(of: "/") {
                let scope = String(item[..<slash])
                let remainder = String(item[item.index(after: slash)...])
                sections[scope, default: []].append((remainder.isEmpty ? item : remainder, item))
            } else {
                sections["", default: []].append((item, item))
            }
        }
        return sections.keys.sorted().compactMap { key in
            guard let items = sections[key], !items.isEmpty else { return nil }
            return (scope: key, items: items)
        }
    }

    /// Synchronous cache for the "Select from Server" menu so no deferred menu completion waits on network (#221, #243).
    @MainActor
    final class ServerModelListLoader {
        struct Request: Hashable {
            var modelID: CloudModel.ID
            var endpoint: String
            var modelListEndpoint: String
            var token: String
            var headers: [String: String]
        }

        enum State: Equatable {
            case loading
            case loaded([String])
        }

        typealias Fetch = @MainActor (CloudModel.ID, @escaping @MainActor ([String]) -> Void) -> Void

        private let fetch: Fetch
        private var request: Request?
        private var state: State = .loading
        private var isFetching = false
        private var generation = 0

        init(fetch: @escaping Fetch = ServerModelListLoader.fetchFromServer) { self.fetch = fetch }

        func load(_ request: Request) -> State {
            if request != self.request {
                self.request = request
                state = .loading
                isFetching = false
            }
            if !isFetching {
                isFetching = true
                generation += 1
                let currentGeneration = generation
                fetch(request.modelID) { [weak self] list in
                    guard let self, self.generation == currentGeneration else { return }
                    isFetching = false
                    state = .loaded(list)
                }
            }
            return state
        }

        nonisolated static func fetchFromServer(_ identifier: CloudModel.ID, completion: @escaping @MainActor ([String]) -> Void) {
            ModelManager.shared.fetchModelList(identifier: identifier) { list in
                MainActor.assumeIsolated { completion(list) }
            }
        }
    }
}

extension CloudModelEditorController.ServerModelListLoader.Request {
    init(model: CloudModel) {
        self.init(modelID: model.id, endpoint: model.endpoint, modelListEndpoint: model.model_list_endpoint, token: model.token, headers: model.headers)
    }
}
