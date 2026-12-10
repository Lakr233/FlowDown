import Storage
import UIKit

extension AppDelegate {
    override func buildMenu(with builder: UIMenuBuilder) {
        super.buildMenu(with: builder)
        guard builder.system == UIMenuSystem.main else { return }
        let menu: (String, [UIMenuElement]) -> UIMenu = { UIMenu(title: $0, options: .displayInline, children: $1) }
        let cmd: (String, Selector, String, UIKeyModifierFlags) -> UIKeyCommand = {
            UIKeyCommand(title: $0, action: $1, input: $2, modifierFlags: $3)
        }

        builder.insertChild(menu("", [
            cmd(String(localized: "New Chat"), #selector(requestNewChatFromMenu(_:)), "n", .command),
            menu(String(localized: "New Chat with Template"), Self.buildTemplateMenuItems(target: self)),
        ]), atStartOfMenu: .file)
        builder.insertChild(menu("", [cmd(String(localized: "Delete Chat"), #selector(deleteConversationFromMenu(_:)), "\u{8}", [.command, .shift])]), atEndOfMenu: .file)
        if UpdateManager.shared.canCheckForUpdates {
            builder.insertSibling(menu("", [cmd(String(localized: "Check for Updates..."), #selector(checkForUpdatesFromMenu(_:)), "u", [.command, .shift])]), afterMenu: .preferences)
        }
        builder.insertSibling(menu("", [cmd(String(localized: "Settings..."), #selector(openSettingsFromMenu(_:)), ",", .command)]), afterMenu: .preferences)
        #if targetEnvironment(macCatalyst)
            builder.replace(menu: .close, with: menu("", [cmd(String(localized: "Close"), #selector(requestAppExitFromMenu(_:)), "w", .command)]))
            builder.replace(menu: .quit, with: menu("", [cmd(String(localized: "Exit"), #selector(requestAppExitFromMenu(_:)), "q", .command)]))
        #endif
        builder.insertChild(menu("", [cmd(String(localized: "Search…"), #selector(searchConversationsFromMenu(_:)), "f", [.command, .shift])]), atStartOfMenu: .edit)
        builder.insertChild(menu("", [
            cmd(String(localized: "Previous Conversation"), #selector(selectPreviousConversationFromMenu(_:)), UIKeyCommand.inputUpArrow, [.command, .alternate]),
            cmd(String(localized: "Next Conversation"), #selector(selectNextConversationFromMenu(_:)), UIKeyCommand.inputDownArrow, [.command, .alternate]),
            cmd(String(localized: "Toggle Sidebar"), #selector(toggleSidebarFromMenu(_:)), "/", [.control, .shift]),
        ]), atStartOfMenu: .view)
    }

    private static func buildTemplateMenuItems(target: AppDelegate) -> [UIMenuElement] {
        let templates = Array(ChatTemplateManager.shared.templates.values)
        guard !templates.isEmpty else {
            return [UIAction(title: String(localized: "No Chat Templates"), attributes: .disabled) { _ in }]
        }
        return templates.enumerated().map { idx, template in
            let id = template.id.uuidString
            guard idx < 9 else {
                return UIAction(title: template.name) { _ in target.requestNewChatWithTemplateFromMenuWithID(id) }
            }
            return UIKeyCommand(
                title: template.name, action: #selector(AppDelegate.requestNewChatWithTemplateFromMenu(_:)),
                input: String(idx + 1), modifierFlags: [.command, .alternate], propertyList: id,
            )
        }
    }

    var mainWindow: UIWindow? {
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        return windows.first(where: \.isKeyWindow) ?? windows.first
    }

    private var mainController: MainController? { mainWindow?.rootViewController as? MainController }

    @objc func checkForUpdatesFromMenu(_: Any?) {
        UpdateManager.shared.anchor(mainWindow?.rootViewController?.view ?? .init())
        UpdateManager.shared.performUpdateCheckFromUI()
    }

    @objc func requestNewChatFromMenu(_: Any?) { mainController?.requestNewChat() }
    @objc func searchConversationsFromMenu(_: Any?) { mainController?.searchConversationsFromMenu() }
    @objc func openSettingsFromMenu(_: Any?) { mainController?.openSettings() }
    @objc func selectPreviousConversationFromMenu(_: Any?) { selectAdjacentConversation(offset: -1) }
    @objc func selectNextConversationFromMenu(_: Any?) { selectAdjacentConversation(offset: 1) }

    #if targetEnvironment(macCatalyst)
        @objc func requestAppExitFromMenu(_: Any?) { requestApplicationExit() }
    #endif

    @objc func requestNewChatWithTemplateFromMenu(_ sender: UICommand) {
        if let templateID = sender.propertyList as? String { requestNewChatWithTemplateFromMenuWithID(templateID) }
    }

    func requestNewChatWithTemplateFromMenuWithID(_ templateID: String) {
        guard let id = UUID(uuidString: templateID), let template = ChatTemplateManager.shared.template(for: id) else { return }
        let conversationID = ChatTemplateManager.shared.createConversationFromTemplate(template)
        if let mainVC = mainController { selectAndFocus(conversationID, in: mainVC) }
    }

    @objc func deleteConversationFromMenu(_: Any?) {
        withCurrentConversation { _, conversationID in
            let list = Self.sidebarOrderedIdentifiers(ConversationManager.shared.conversations.value.values)
            let nextID = list.firstIndex(of: conversationID).flatMap { index in
                index + 1 < list.count ? list[index + 1] : (index > 0 ? list[index - 1] : nil)
            }
            ConversationManager.shared.deleteConversation(identifier: conversationID)
            if let nextID { ChatSelection.shared.select(nextID) }
        }
    }

    @objc func toggleSidebarFromMenu(_: Any?) {
        if let mainVC = mainController { mainVC.view.doWithAnimation { mainVC.isSidebarCollapsed.toggle() } }
    }

    private func selectAdjacentConversation(offset: Int) {
        withCurrentConversation { mainVC, conversationID in
            let list = Self.sidebarOrderedIdentifiers(ConversationManager.shared.conversations.value.values)
            guard let index = list.firstIndex(of: conversationID), list.indices.contains(index + offset) else { return }
            selectAndFocus(list[index + offset], in: mainVC)
        }
    }

    private func selectAndFocus(_ conversationID: Conversation.ID, in mainVC: MainController) {
        ChatSelection.shared.select(conversationID)
        mainVC.chatView.use(conversation: conversationID) { mainVC.chatView.focusEditor() }
    }

    private func withCurrentConversation(_ block: (MainController, Conversation.ID) -> Void) {
        guard let mainVC = mainController,
              let conversationID = mainVC.chatView.conversationIdentifier,
              ConversationManager.shared.conversation(identifier: conversationID) != nil
        else { return }
        block(mainVC, conversationID)
    }

    static func sidebarOrderedIdentifiers(_ conversations: some Collection<Conversation>) -> [Conversation.ID] {
        conversations.filter(\.isFavorite).map(\.id) + conversations.filter { !$0.isFavorite }.map(\.id)
    }
}
