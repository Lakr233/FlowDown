import AlertController
import ChatClientKit
import ConfigurableKit
import Storage
import UIKit

enum ToolsSelectionPolicy {
    static func toolsEnabledAfterSelection(selectionTurnedOn: Bool, toolsEnabled: Bool, modelSupportsTools: Bool) -> Bool {
        toolsEnabled || (selectionTurnedOn && modelSupportsTools)
    }
    static func shouldHintToolsChange(toolsEnabledBefore: Bool, toolsEnabledAfter: Bool, selectionChanged: Bool, conversationHasMessages: Bool) -> Bool {
        conversationHasMessages && (toolsEnabledBefore != toolsEnabledAfter || (toolsEnabledAfter && selectionChanged))
    }
    static func conversationHasMessages(_ messages: [Message]) -> Bool {
        messages.contains { $0.role == .user || $0.role == .assistant }
    }
}

extension ChatView: RichEditorView.Delegate {
    static var toolsChangedHintText: String { String(localized: "Tools changed. The next reply may take a little longer.") }
    private var toolsToggleIsOn: Bool { editor.quickSettingBar.toolsToggle.isOn }

    func onRichEditorSubmit(object: RichEditorView.Object, completion: @escaping (Bool) -> Void) {
        guard let conversationID = conversationIdentifier, currentMessageListView != nil else {
            assertionFailure()
            return
        }
        let session = ConversationSessionManager.shared.session(for: conversationID)
        if session.isReadOnlyMigrationFallback || isReadOnlyMigrationFallback {
            completion(false)
            return
        }
        // The models are not there for a moment while the data area is switched. What is sent waits until they are.
        let isSwitching = DataAreaSwitchCoordinator.shared.isHoldingChats
        let hasNoFileModels = ModelManager.shared.localModels.value.isEmpty && ModelManager.shared.cloudModels.value.isEmpty
        // What comes with the system may have been switched on, or got ready, after the selection at launch.
        if !isSwitching, hasNoFileModels { onRichEditorRequestAutomaticModelSelection() }
        guard let modelID = isSwitching ? ModelManager.ModelIdentifier.defaultModelForConversation : modelIdentifier(), !modelID.isEmpty else {
            let cloudCenter = PrivateCloudComputeCenter.shared
            // Never selected by itself: with it the chat leaves the device. The menu a tap opens asks for it.
            if hasNoFileModels, cloudCenter.isListedInModelMenu, cloudCenter.isAvailable, #available(iOS 17.4, macCatalyst 17.4, *) {
                completion(false)
                let picker = editor.quickSettingBar.modelPicker
                // After the editor takes touches again.
                Task { @MainActor in picker.performPrimaryAction() }
                return
            }
            if hasNoFileModels, SubscriptionAccountSource.shared.accounts.value.isEmpty {
                parentViewController?.presentSimpleAlert(title: "Error", message: "You need to add a model to use.", cancel: "Cancel", confirm: "Add Model") {
                    SettingController.setNextEntryPage(.modelManagement)
                    self.parentViewController?.present(SettingController(), animated: true)
                }
            } else {
                parentViewController?.presentSimpleAlert(title: "Error", message: "You need to select a model to use.")
            }
            completion(false)
            return
        }
        offloadModelsToSession(modelIdentifier: modelIdentifier())
        completion(true)
        session.doInfere(modelID: modelID, inputObject: object) {}
        #if targetEnvironment(macCatalyst)
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(500))
                self.editor.focus()
            }
        #endif
    }

    func onRichEditorVisualInputHint(attachments: [RichEditorView.Object.Attachment], modelIdentifier: String) -> String? {
        guard !modelIdentifier.isEmpty else { return nil }
        let capabilities = ModelManager.shared.modelCapabilities(identifier: modelIdentifier)
        return ConversationSession.hasImagesRequiringVisualInput(attachments, modelCapabilities: capabilities) ? ConversationSession.visualInputUnsupportedHintText : nil
    }
    func onRichEditorError(_ error: String) { Indicator.present(title: "\(error)", preset: .error, referencingView: self) }
    func onRichEditorRequestObjectForRestore() -> RichEditorView.Object? {
        conversationIdentifier.flatMap { ConversationManager.shared.getRichEditorObject(identifier: $0) }
    }
    func onRichEditorUpdateObject(object: RichEditorView.Object) {
        guard let id = conversationIdentifier else { return }
        ConversationManager.shared.setRichEditorObject(identifier: id, object)
        offloadModelsToSession(modelIdentifier: modelIdentifier())
    }
    func modelIdentifier() -> String? { ModelManager.ModelIdentifier.availableDefaultModel }

    func onRichEditorRequestAutomaticModelSelection() {
        // The stored choice, also while that model is not on this device.
        guard ModelManager.ModelIdentifier.defaultModelForConversation.isEmpty else { return }
        guard let candidate = ModelManager.shared.automaticSelectionCandidate() else {
            Logger.model.infoFile("no model available for automatic selection")
            return
        }
        Logger.model.infoFile("automatically selected model: \(candidate)")
        ModelManager.ModelIdentifier.defaultModelForConversation = candidate
        editor.updateModelinfoFile()
        offloadModelsToSession(modelIdentifier: candidate)
    }

    func onRichEditorRequestCurrentModelName() -> String? {
        guard let id = modelIdentifier() else { return nil }
        if #available(iOS 26.0, macCatalyst 26.0, *), id == AppleIntelligenceModel.shared.modelIdentifier { return AppleIntelligenceModelNames.localModel }
        if id == PrivateCloudComputeCenter.modelIdentifier { return AppleIntelligenceModelNames.privateCloudComputeModel }
        if let local = ModelManager.shared.localModel(identifier: id) { return Self.modelButtonTitle(for: local.modelDisplayName) }
        if let cloud = ModelManager.shared.cloudModel(identifier: id) { return Self.modelButtonTitle(for: cloud.modelDisplayName) }
        return nil
    }

    static func modelButtonTitle(for name: String) -> String {
        let trimmed = (name.split(separator: "/", omittingEmptySubsequences: false).last ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? name : trimmed
    }

    func onRichEditorRequestCurrentModelIcon() -> UIImage? {
        modelIdentifier() == PrivateCloudComputeCenter.modelIdentifier ? UIImage(systemName: "icloud") : nil
    }
    func onRichEditorRequestCurrentModelIdentifier() -> String? { modelIdentifier() }
    func onRichEditorCheckIfModelSupportsToolCall(_ modelIdentifier: String) -> Bool {
        ModelManager.shared.modelCapabilities(identifier: modelIdentifier).contains(.tool)
    }

    func onRichEditorIsReadOnly() -> Bool {
        isReadOnlyMigrationFallback
    }

    func onRichEditorBuildModelSelectionMenu(completion: @escaping () -> Void) -> [UIMenuElement] {
        guard conversationIdentifier != nil else { return [] }
        return ModelManager.shared.buildModelSelectionMenu(currentSelection: modelIdentifier(), presenter: parentViewController) { id in
            ModelManager.ModelIdentifier.defaultModelForConversation = id
            completion()
        }
    }

    func onRichEditorBuildAlternativeToolsMenu(isEnabled: Bool, requestReload: @escaping (Bool) -> Void) -> [UIMenuElement] {
        func toggleAction(_ title: String, icon: String, on: Bool, change: @escaping () -> Bool) -> UIAction {
            UIAction(title: title, image: UIImage(systemName: icon), attributes: [.keepsMenuPresented], state: on ? .on : .off) { [weak self] _ in
                self?.applyToolSelectionChange(requestReload: requestReload, change: change)
            }
        }
        func groupAction(_ title: String, icon: String, tools: [any ConfigurableModelTool]) -> UIAction {
            toggleAction(title, icon: icon, on: tools.contains { $0.isEnabled }) {
                let target = !tools.contains { $0.isEnabled }
                tools.forEach { $0.isEnabled = target }
                return target
            }
        }
        let builtin = [
            groupAction(String(localized: "Calendar Tools"), icon: "calendar", tools: ModelToolsManager.shared.calendarTools),
            groupAction(String(localized: "Reminder Tools"), icon: "checklist", tools: ModelToolsManager.shared.reminderTools),
        ] + ModelToolsManager.shared.configurableTools.map { tool in
            toggleAction(tool.interfaceName, icon: tool.interfaceIcon, on: tool.isEnabled) {
                tool.isEnabled.toggle()
                return tool.isEnabled
            }
        }
        var items: [UIMenuElement] = [
            UIAction(title: String(localized: "Enabled"), image: UIImage(systemName: "hammer"), state: isEnabled ? .on : .off) { [weak self] _ in
                self?.applyToolsToggleChange(requestReload: requestReload)
            },
            UIMenu(title: String(localized: "Built-in Tools"), options: [.displayInline], children: builtin),
        ]
        let mcpServers = MCPService.shared.servers.value
        if !mcpServers.isEmpty {
            var mcpActions: [UIMenuElement] = mcpServers.map { server in
                let name = server.name.isEmpty ? (URL(string: server.endpoint)?.host ?? String(localized: "Unknown Server")) : server.name
                return toggleAction(name, icon: "server.rack", on: MCPService.shared.isEnabled(for: server.id)) {
                    let target = !MCPService.shared.isEnabled(for: server.id)
                    MCPService.shared.setEnabled(target, for: server.id)
                    return target
                }
            }
            mcpActions.append(UIAction(title: String(localized: "Settings"), image: UIImage(systemName: "gear")) { [weak self] _ in
                SettingController.setNextEntryPage(.tools)
                self?.parentViewController?.present(SettingController(), animated: true)
            })
            items.append(UIMenu(title: String(localized: "MCP Servers"), options: mcpServers.count < 5 ? [.displayInline] : [], children: mcpActions))
        }
        return items
    }

    func applyToolsToggleChange(requestReload: (Bool) -> Void) {
        let before = toolsToggleIsOn
        requestReload(!before)
        noteToolsChange(toolsEnabledBefore: before, selectionChanged: false)
    }

    func toggleToolsFromMenu() {
        guard !isReadOnlyMigrationFallback else { return }
        let supportsTools = modelIdentifier().map(onRichEditorCheckIfModelSupportsToolCall) ?? false
        guard supportsTools else { return }
        applyToolsToggleChange { [weak self] next in
            self?.editor.quickSettingBar.reloadToolsState(next)
            self?.editor.publishNewEditorStatus()
        }
    }

    func applyToolSelectionChange(requestReload: (Bool) -> Void, change: () -> Bool) {
        let before = toolsToggleIsOn
        let turnedOn = change()
        let supportsTools = modelIdentifier().map(onRichEditorCheckIfModelSupportsToolCall) ?? false
        requestReload(ToolsSelectionPolicy.toolsEnabledAfterSelection(selectionTurnedOn: turnedOn, toolsEnabled: before, modelSupportsTools: supportsTools))
        noteToolsChange(toolsEnabledBefore: before, selectionChanged: true)
    }

    private func noteToolsChange(toolsEnabledBefore: Bool, selectionChanged: Bool) {
        guard let id = conversationIdentifier else { return }
        let messages = ConversationSessionManager.shared.session(for: id).messages
        if ToolsSelectionPolicy.shouldHintToolsChange(
            toolsEnabledBefore: toolsEnabledBefore, toolsEnabledAfter: toolsToggleIsOn,
            selectionChanged: selectionChanged, conversationHasMessages: ToolsSelectionPolicy.conversationHasMessages(messages),
        ) { editor.showToolsChangeHint(Self.toolsChangedHintText) }
    }

    func offloadModelsToSession(modelIdentifier: ModelManager.ModelIdentifier?) {
        // None is open until the list of conversations is there; the one opened then takes the model itself.
        guard let id = conversationIdentifier else { return }
        // A closed chat is not opened again for this: a new session takes the model itself.
        ConversationSessionManager.shared.cachedSession(for: id)?.models.chat = modelIdentifier ?? .availableDefaultModel
        NSObject.cancelPreviousPerformRequests(withTarget: self)
        perform(#selector(printModelInfomation), with: nil, afterDelay: 0.25)
    }

    @objc func printModelInfomation() {
        guard let id = conversationIdentifier, let session = ConversationSessionManager.shared.cachedSession(for: id) else { return }
        Logger.model.infoFile("offloaded model to session: \(id)")
        Logger.model.debugFile("chat: \(session.models.chat ?? "-")")
        Logger.model.debugFile("task: \(session.models.auxiliary ?? "-")")
    }
}

extension ChatView: UIDropInteractionDelegate {
    func dropInteraction(_ interaction: UIDropInteraction, canHandle session: UIDropSession) -> Bool {
        guard !isReadOnlyMigrationFallback, !editor.toolApproval.isPresenting else { return false }
        return editor.dropInteraction(interaction, canHandle: session)
    }

    func dropInteraction(_ interaction: UIDropInteraction, sessionDidUpdate session: UIDropSession) -> UIDropProposal {
        guard !isReadOnlyMigrationFallback, !editor.toolApproval.isPresenting else {
            return UIDropProposal(operation: .forbidden)
        }
        return editor.dropInteraction(interaction, sessionDidUpdate: session)
    }

    func dropInteraction(_ interaction: UIDropInteraction, sessionDidEnter session: UIDropSession) {
        editor.dropInteraction(interaction, sessionDidEnter: session)
    }

    func dropInteraction(_ interaction: UIDropInteraction, sessionDidExit session: UIDropSession) {
        editor.dropInteraction(interaction, sessionDidExit: session)
    }

    func dropInteraction(_ interaction: UIDropInteraction, sessionDidEnd session: UIDropSession) {
        editor.dropInteraction(interaction, sessionDidEnd: session)
    }

    func dropInteraction(_ interaction: UIDropInteraction, performDrop session: UIDropSession) {
        guard !isReadOnlyMigrationFallback, !editor.toolApproval.isPresenting else {
            editor.dropInteraction(interaction, sessionDidEnd: session)
            return
        }
        editor.dropInteraction(interaction, performDrop: session)
    }
}
