import Storage
import UIKit

extension AppDelegate {
    override func buildMenu(with builder: UIMenuBuilder) {
        super.buildMenu(with: builder)
        guard builder.system == UIMenuSystem.main else { return }
        MenuCommands.buildMainMenu(with: builder, target: self)
    }

    override func validate(_ command: UICommand) {
        super.validate(command)
        guard let actionID = MenuCommands.actionID(for: command.action) else { return }
        MenuCommands.applyValidation(to: command, action: actionID, state: currentCommandState())
    }

    var mainWindow: UIWindow? {
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        return windows.first(where: \.isKeyWindow) ?? windows.first
    }

    private var mainController: MainController? { mainWindow?.rootViewController as? MainController }

    func currentCommandState(
        for controller: MainController? = nil,
        window: UIWindow? = nil,
    ) -> MenuCommands.CommandState {
        let resolvedWindow = window ?? mainWindow
        let resolvedMain = controller ?? (resolvedWindow?.rootViewController as? MainController)
        let hasModal = resolvedMain?.presentedViewController != nil
        let isEditing = MenuCommands.isEditingText(in: resolvedWindow)
        let hasTemplates = !ChatTemplateManager.shared.templates.isEmpty
        let canCheckUpdates = UpdateManager.shared.canCheckForUpdates

        let orderedIDs = MenuCommands.sidebarOrderedIdentifiers(ConversationManager.shared.conversations.value.values)
        guard let mainVC = resolvedMain,
              let convID = mainVC.chatView.conversationIdentifier,
              let conversation = ConversationManager.shared.conversation(identifier: convID)
        else {
            return MenuCommands.CommandState(
                hasActiveConversation: false,
                conversationCount: orderedIDs.count,
                hasModalPresentation: hasModal,
                isEditingText: isEditing,
                canCheckForUpdates: canCheckUpdates,
                hasTemplates: hasTemplates,
            )
        }

        let ref = MenuConversationRef.from(conversation: conversation)
        let cachedSession = ConversationSessionManager.shared.cachedSession(for: convID)
        let isReadOnly = ref.isFailedMigrationReadOnly || mainVC.chatView.isReadOnlyMigrationFallback
        let isRunning = ref.isRunning || ConversationSessionManager.shared.isSessionExecuting(convID)
        let hasRetryable = MessageMenuExecutor.latestRetryableMessageID(in: cachedSession) != nil
        let modelID = mainVC.chatView.modelIdentifier() ?? cachedSession?.models.chat ?? .defaultModelForConversation
        let supportsTools = !modelID.isEmpty && ModelManager.shared.modelCapabilities(identifier: modelID).contains(.tool)
        let toolsEnabled = supportsTools && mainVC.chatView.editor.quickSettingBar.toolsToggle.isOn

        return MenuCommands.CommandState(
            hasActiveConversation: true,
            conversationCount: orderedIDs.count,
            activeConversationIndex: orderedIDs.firstIndex(of: convID),
            isConversationEmpty: ref.isEmpty,
            isConversationFavorite: ref.isFavorite,
            isConversationRunning: isRunning,
            isFailedMigrationReadOnly: isReadOnly,
            hasRetryableMessage: hasRetryable,
            modelSupportsTools: supportsTools,
            isToolsEnabled: toolsEnabled,
            hasModalPresentation: hasModal,
            isEditingText: isEditing,
            canCheckForUpdates: canCheckUpdates,
            hasTemplates: hasTemplates,
        )
    }

    // MARK: - File Commands

    @objc func requestNewChatFromMenu(_: Any?) {
        guard let mainVC = mainController, mainVC.presentedViewController == nil else { return }
        mainVC.requestNewChat()
    }

    @objc func requestNewChatWithTemplateFromMenu(_ sender: UICommand) {
        guard let mainVC = mainController, mainVC.presentedViewController == nil else { return }
        if let templateID = sender.propertyList as? String {
            requestNewChatWithTemplateFromMenuWithID(templateID, in: mainVC)
        }
    }

    func requestNewChatWithTemplateFromMenuWithID(_ templateID: String, in controller: MainController? = nil) {
        guard let id = UUID(uuidString: templateID),
              let template = ChatTemplateManager.shared.template(for: id)
        else { return }
        let conversationID = ChatTemplateManager.shared.createConversationFromTemplate(template)
        if let mainVC = controller ?? mainController {
            selectAndFocus(conversationID, in: mainVC)
        }
    }

    @objc func duplicateConversationFromMenu(_: Any?) {
        performConversationMenuAction(.duplicateConversation)
    }

    @objc func exportConversationMarkdownFromMenu(_: Any?) {
        performConversationMenuAction(.exportConversationMarkdown)
    }

    @objc func exportConversationPlainTextFromMenu(_: Any?) {
        performConversationMenuAction(.exportConversationPlainText)
    }

    @objc func exportConversationFileFromMenu(_: Any?) {
        performConversationMenuAction(.exportConversationFile)
    }

    @objc func saveConversationImageFromMenu(_ sender: UICommand) {
        let presetID = sender.propertyList as? String
        performConversationMenuAction(.saveConversationImage, payloadID: presetID)
    }

    @objc func deleteConversationFromMenu(_: Any?) {
        guard let mainVC = mainController, mainVC.presentedViewController == nil else { return }
        performDeleteConversationFromMenu(in: mainVC)
    }

    func performDeleteConversationFromMenu(in mainVC: MainController, host: MenuHost? = nil) {
        guard let conversationID = mainVC.chatView.conversationIdentifier,
              let conv = ConversationManager.shared.conversation(identifier: conversationID)
        else { return }
        var ref = MenuConversationRef.from(conversation: conv)
        var facts = MenuFacts.forConversation(conv)
        if mainVC.chatView.isReadOnlyMigrationFallback {
            ref.isFailedMigrationReadOnly = true
            facts.isFailedMigrationReadOnly = true
        }
        let subject = MenuSubject.conversation(ref)
        let plan = MenuPlanner.plan(
            subject: subject,
            place: MenuPlace(screen: .chatTitleBar),
            surface: .menuBar,
            facts: facts,
        )
        guard let deleteItem = firstPlanItem(withAction: .deleteConversation, in: plan) else { return }
        let resolvedHost = host ?? makeMenuCommandHost(for: mainVC)
        resolvedHost.execute(deleteItem, subject: subject)
    }

    // MARK: - Edit & Conversation Commands

    @objc func searchConversationsFromMenu(_: Any?) {
        guard let mainVC = mainController, mainVC.presentedViewController == nil else { return }
        mainVC.searchConversationsFromMenu()
    }

    @objc func focusInputFromMenu(_: Any?) {
        withCurrentConversation { mainVC, _ in
            guard !mainVC.chatView.isReadOnlyMigrationFallback else { return }
            mainVC.chatView.focusEditor()
        }
    }

    @objc func toggleFavoriteConversationFromMenu(_: Any?) {
        withCurrentConversation { mainVC, conversationID in
            guard let conv = ConversationManager.shared.conversation(identifier: conversationID) else { return }
            let ref = MenuConversationRef.from(conversation: conv)
            guard !ref.isFailedMigrationReadOnly, !mainVC.chatView.isReadOnlyMigrationFallback else { return }
            let action: MenuActionID = ref.isFavorite ? .unfavoriteConversation : .favoriteConversation
            executePlannedConversationAction(action, conversation: conv, in: mainVC)
        }
    }

    @objc func renameConversationFromMenu(_: Any?) {
        performConversationMenuAction(.renameConversation)
    }

    @objc func compressConversationFromMenu(_: Any?) {
        performConversationMenuAction(.compressConversation)
    }

    @objc func retryLatestMessageFromMenu(_: Any?) {
        withCurrentConversation { mainVC, conversationID in
            guard !mainVC.chatView.isReadOnlyMigrationFallback else { return }
            let session = ConversationSessionManager.shared.cachedSession(for: conversationID)
                ?? ConversationSessionManager.shared.session(for: conversationID)
            _ = MessageMenuExecutor.retryLatestMessage(in: session)
        }
    }

    @objc func terminateConversationFromMenu(_: Any?) {
        performConversationMenuAction(.terminateConversation)
    }

    @objc func toggleToolsFromMenu(_: Any?) {
        withCurrentConversation { mainVC, _ in
            mainVC.chatView.toggleToolsFromMenu()
        }
    }

    // MARK: - View & Application Commands

    @objc func selectPreviousConversationFromMenu(_: Any?) { selectAdjacentConversation(offset: -1) }
    @objc func selectNextConversationFromMenu(_: Any?) { selectAdjacentConversation(offset: 1) }

    @objc func toggleSidebarFromMenu(_: Any?) {
        guard let mainVC = mainController, mainVC.presentedViewController == nil else { return }
        mainVC.view.doWithAnimation { mainVC.isSidebarCollapsed.toggle() }
    }

    @objc func openSettingsFromMenu(_: Any?) {
        guard let mainVC = mainController, mainVC.presentedViewController == nil else { return }
        mainVC.openSettings()
    }

    @objc func checkForUpdatesFromMenu(_: Any?) {
        guard mainController?.presentedViewController == nil else { return }
        UpdateManager.shared.anchor(mainWindow?.rootViewController?.view ?? .init())
        UpdateManager.shared.performUpdateCheckFromUI()
    }

    @objc func requestWindowCloseFromMenu(_: Any?) {
        #if targetEnvironment(macCatalyst)
            requestApplicationExit()
        #endif
    }

    @objc func requestAppExitFromMenu(_: Any?) {
        #if targetEnvironment(macCatalyst)
            requestApplicationExit()
        #endif
    }

    // MARK: - Helpers

    func makeMenuCommandHost(for mainVC: MainController) -> MenuHost {
        MenuHost.makeConversationHost(
            viewController: mainVC,
            place: MenuPlace(screen: .chatTitleBar),
            anchorViewProvider: { [weak mainVC] in mainVC?.chatView.title.menuButton ?? mainVC?.view },
            activeConversationIDProvider: { [weak mainVC] in
                mainVC?.chatView.conversationIdentifier ?? ChatSelection.shared.latestSelection.identifier
            },
            onCreateNewChat: { [weak mainVC] in mainVC?.requestNewChat() },
            onSelectConversation: { [weak mainVC] id in
                guard let mainVC else { return }
                ChatSelection.shared.select(id)
                mainVC.chatView.use(conversation: id) { mainVC.chatView.focusEditor() }
            },
        )
    }

    private func performConversationMenuAction(_ action: MenuActionID, payloadID: String? = nil) {
        withCurrentConversation { mainVC, conversationID in
            guard let conv = ConversationManager.shared.conversation(identifier: conversationID) else { return }
            executePlannedConversationAction(action, payloadID: payloadID, conversation: conv, in: mainVC)
        }
    }

    private func executePlannedConversationAction(
        _ action: MenuActionID,
        payloadID: String? = nil,
        conversation: Conversation,
        in mainVC: MainController,
    ) {
        var ref = MenuConversationRef.from(conversation: conversation)
        var facts = MenuFacts.forConversation(conversation)
        if mainVC.chatView.isReadOnlyMigrationFallback {
            ref.isFailedMigrationReadOnly = true
            facts.isFailedMigrationReadOnly = true
        }
        let subject = MenuSubject.conversation(ref)
        let plan = MenuPlanner.plan(
            subject: subject,
            place: MenuPlace(screen: .chatTitleBar),
            surface: .menuBar,
            facts: facts,
        )
        guard let item = firstPlanItem(withAction: action, payloadID: payloadID, in: plan) else { return }
        makeMenuCommandHost(for: mainVC).execute(item, subject: subject)
    }

    private func firstPlanItem(
        withAction action: MenuActionID,
        payloadID: String? = nil,
        in plan: MenuPlan,
    ) -> MenuPlanItem? {
        for section in plan.sections {
            for node in section {
                switch node {
                case let .item(item):
                    if item.action == action, payloadID == nil || item.payloadID == payloadID {
                        return item
                    }
                case let .submenu(submenu):
                    for subSection in submenu.sections {
                        for item in subSection {
                            if item.action == action, payloadID == nil || item.payloadID == payloadID {
                                return item
                            }
                        }
                    }
                case .pending:
                    continue
                }
            }
        }
        return nil
    }

    private func selectAdjacentConversation(offset: Int) {
        withCurrentConversation { mainVC, conversationID in
            let ordered = MenuCommands.sidebarOrderedIdentifiers(ConversationManager.shared.conversations.value.values)
            guard let nextID = MenuCommands.adjacentConversationIdentifier(
                from: conversationID,
                offset: offset,
                in: ordered,
            ) else { return }
            selectAndFocus(nextID, in: mainVC)
        }
    }

    private func selectAndFocus(_ conversationID: Conversation.ID, in mainVC: MainController) {
        ChatSelection.shared.select(conversationID)
        mainVC.chatView.use(conversation: conversationID) { mainVC.chatView.focusEditor() }
    }

    private func withCurrentConversation(_ block: (MainController, Conversation.ID) -> Void) {
        guard let mainVC = mainController,
              mainVC.presentedViewController == nil,
              let conversationID = mainVC.chatView.conversationIdentifier,
              ConversationManager.shared.conversation(identifier: conversationID) != nil
        else { return }
        block(mainVC, conversationID)
    }
}
