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
    let actionsBarItem = UIBarButtonItem(image: UIImage(systemName: "ellipsis"), style: .plain, target: nil, action: nil)

    init(identifier: CloudModel.ID, presentAuthorizationOnAppear: Bool = false) {
        self.identifier = identifier
        shouldPresentAuthorizationOnAppear = presentAuthorizationOnAppear
        super.init(title: "Edit Model")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.rightBarButtonItems = makeEditorNavBarItems(
            doneSelector: #selector(checkTapped), actionsItem: actionsBarItem,
            menu: deferredMenu { [weak self] in self?.makeActionMenuElements() ?? [] },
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
            self?.presentAuthorizationEditor(for: view)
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
        addContextLengthRow(current: model?.context) { [weak self] item in self?.editModel { $0.update(\.context, to: item) } }
        addFooter("We cannot determine the context length supported by the model. Please choose the correct configuration here. Configuring a context length smaller than the capacity can save costs. A context that is too long may be truncated during inference.")

        addHeader("Networking (Advanced)")
        headerInfoView = addInfoRow(icon: "pencil", title: "Header", description: "This value will be added to the request as additional header.", value: headerDisplayValue(for: model), tap: { [weak self] view in
            guard let self, let current = ModelManager.shared.cloudModel(identifier: identifier) else { return }
            let raw = (try? JSONSerialization.data(withJSONObject: current.headers, options: [.prettyPrinted, .sortedKeys])).flatMap { String(data: $0, encoding: .utf8) } ?? ""
            (view.parentViewController ?? self).presentJsonMapEditor(title: "Edit Header", text: raw) { object in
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

    func presentAuthorizationEditor(for view: ConfigurableInfoView) {
        guard let currentModel = ModelManager.shared.cloudModel(identifier: identifier) else { return }
        let oldToken = currentModel.token
        let wasMissingSecret = ModelManager.shared.isMissingSecret(forCloudModel: currentModel.id)
        (view.parentViewController ?? self).presentInputAlert(
            title: "Edit Authorization (Optional)",
            message: "This token is sent as a Bearer credential in the Authorization header. Leave it blank if the endpoint does not require authentication.",
            placeholder: "Bearer token", text: currentModel.token,
        ) { [weak self] newToken in
            guard let self else { return }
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

    func makeActionMenuElements() -> [UIMenuElement] {
        SettingController.SettingContent.ModelController.makeActionMenuElements(for: identifier, controller: self, actionType: .cloud(
            verify: { [weak self] in if let self { ModelActions.verifyCloud(identifier: identifier, from: self) } },
            evaluate: { [weak self] in EvaluationController.begin(controller: self, model: self?.identifier) },
            export: { [weak self] in if let self { ModelActions.exportCloud(identifier: identifier, from: self, barItem: actionsBarItem) } },
            duplicate: { [weak self] in self?.duplicateCurrentModel() },
            delete: { [weak self] in self?.deleteModel() },
        ))
    }

    @MainActor
    func duplicateCurrentModel() {
        guard let nav = navigationController, let newModel = ModelActions.duplicateCloud(identifier: identifier) else { return }
        nav.popViewController(animated: true) { nav.pushViewController(CloudModelEditorController(identifier: newModel.id), animated: true) }
    }

    @MainActor
    @objc func deleteModel() {
        presentDeleteConfirmation(title: "Delete Model", message: "Are you sure you want to delete this model? This action cannot be undone.") { [weak self] in
            guard let self else { return }
            ModelManager.shared.removeCloudModel(identifier: identifier)
            navigationController?.popViewController(animated: true)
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
        var elements = editAndCopyActions(copyText: model.model_identifier) {
            guard let model = ModelManager.shared.cloudModel(identifier: modelId) else { return }
            view.parentViewController?.presentInputAlert(
                title: "Edit Model Identifier", message: "The name of the model to be used.",
                placeholder: "Model Identifier", text: model.model_identifier,
            ) { output in
                ModelManager.shared.editCloudModel(identifier: model.id) { $0.update(\.model_identifier, to: output) }
                view.configure(value: output.isEmpty ? String(localized: "Not Configured") : output)
            }
        }
        // Built synchronously from cache: async deferred completions crash Catalyst once the menu closes (#221, #243).
        let serverChildren: [UIMenuElement] = switch serverModelListLoader.load(.init(model: model)) {
        case .loading: [menuAction("Loading...", attributes: .disabled) {}]
        case let .loaded(list) where list.isEmpty: [menuAction("(None)", attributes: .disabled) {}]
        case let .loaded(list):
            buildModelSelectionMenu(from: list) { [weak view] selection in
                ModelManager.shared.editCloudModel(identifier: modelId) { $0.update(\.model_identifier, to: selection) }
                view?.configure(value: selection)
            }
        }
        elements.append(UIMenu(title: String(localized: "Select from Server"), image: UIImage(systemName: "icloud.and.arrow.down"), children: serverChildren))
        return elements
    }

    func buildModelSelectionMenu(from list: [String], selectionHandler: @escaping (String) -> Void) -> [UIMenuElement] {
        var sections: [String: [(String, String)]] = [:]
        for item in list {
            let scope = item.contains("/") ? (item.components(separatedBy: "/").first ?? "") : ""
            sections[scope, default: []].append((scope.isEmpty ? item : item.replacingOccurrences(of: scope + "/", with: ""), item))
        }
        let options: UIMenu.Options = list.count < 10 ? [.displayInline] : []
        return sections.keys.sorted().compactMap { key in
            guard let items = sections[key], !items.isEmpty else { return nil }
            return UIMenu(
                title: key.isEmpty ? String(localized: "Ungrouped") : key, image: UIImage(systemName: "folder"), options: options,
                children: items.map { item in UIAction(title: item.0) { _ in selectionHandler(item.1) } },
            )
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
