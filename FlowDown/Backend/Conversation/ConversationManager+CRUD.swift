//
//  ConversationManager+CRUD.swift
//  FlowDown
//
//  Created by 秋星桥 on 1/31/25.
//

import Combine
import Foundation
import OrderedCollections
import Storage

extension ConversationManager {
    func scanAll() {
        let items: [Conversation] = sdb.conversationList()
        Logger.database.infoFile("scanned \(items.count) conversations")
        // Cannot convert value of type '[Conversation]' to expected argument type 'OrderedDictionary<Conversation.ID, Conversation>' (aka 'OrderedDictionary<Int64, Conversation>')
        let dic = OrderedDictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        conversations.send(dic)
    }

    func initialConversation() -> Conversation {
        if let firstItem = conversations.value.values.first,
           message(within: firstItem.id).isEmpty
        {
            Logger.database.debugFile("using first empty conversation id: \(firstItem.id)")
            return firstItem
        }
        Logger.database.infoFile("creating a new conversation")
        return createNewConversation()
    }

    func createNewConversation(
        _ block: Storage.ConversationMakeInitDataBlock? = nil,
        autoSelect: Bool = false
    ) -> Conversation {
        let tempObject = sdb.conversationMake {
            $0.update(\.title, to: String(localized: "Conversation"))
            if $0.modelId?.isEmpty ?? true {
                $0.update(\.modelId, to: ModelManager.ModelIdentifier.defaultModelForConversation)
            }

            if let block {
                block($0)
            }
        }

        scanAll()
        guard let object = sdb.conversationWith(identifier: tempObject.id) else {
            preconditionFailure()
        }
        Logger.database.infoFile("created new conversation id: \(object.id)")
        NotificationCenter.default.post(name: .newChatCreated, object: object.id)
        let session = ConversationSessionManager.shared.session(for: object.id)

        // guide message when no history message
        if ConversationManager.shouldShowGuideMessage {
            if conversations.value.count <= 1 {
                let guide = String(localized:
                    """
                    **Welcome to FlowDown🐦**, a blazing fast and smooth client app for LLMs with respect of your privacy.

                    Use Apple Intelligence or _run local models_ on supported devices. You can also _configure cloud models_ with your own provider.

                    💡 For more information, check out [our wiki](https://flowdown.ai/docs/).

                    ---
                    **What to do next?**

                    1. Select or _add a new model_, and **create a new conversation**.
                    2. Later, you can go to **Settings** to customize your experience.
                    3. For any issues, feel free to [contact us](https://discord.gg/UHKMRyJcgc).

                    ✨ **Enjoy your FlowDown experience!**
                    """)

                session.appendNewMessage(role: .assistant) {
                    $0.update(\.document, to: guide)
                }
                session.save()
                session.notifyMessagesDidChange()

                editConversation(identifier: object.id) { conversation in
                    let icon = "🥳".textToImage(size: 128)?.pngData() ?? .init()

                    conversation.update(\.title, to: String(localized: "Introduction to FlowDown"))
                    conversation.update(\.icon, to: icon)
                    conversation.update(\.shouldAutoRename, to: false)
                }

                ConversationManager.shouldShowGuideMessage = false
            }
        }

        session.prepareSystemPrompt()

        if autoSelect { ChatSelection.shared.select(object.id, options: [.collapseSidebar, .focusEditor]) }

        return object
    }

    func conversation(identifier: Conversation.ID?) -> Conversation? {
        guard let identifier else { return nil }
        if let cached = conversations.value[identifier] {
            return cached
        }
        return sdb.conversationWith(identifier: identifier)
    }

    func editConversation(identifier: Conversation.ID, block: @escaping (inout Conversation) -> Void) {
        let conv = conversation(identifier: identifier)
        guard var conv else { return }
        block(&conv)
        sdb.conversationUpdate(object: conv)
        scanAll()
    }

    func duplicateConversation(identifier: Conversation.ID) -> Conversation.ID? {
        let ans = sdb.conversationDuplicate(identifier: identifier) { conv in
            let title = String(localized: "\(conv.title) Copy")
            conv.update(\.title, to: title)
        }
        scanAll()
        return ans
    }

    func deleteConversation(identifier: Conversation.ID) {
        let session = ConversationSessionManager.shared.session(for: identifier)
        session.cancelCurrentTask {}
        sdb.conversationRemove(conversationWith: identifier)
        try? Storage.db().deleteSummary(forConversation: identifier.description)
        setRichEditorObject(identifier: identifier, nil)
        scanAll()
        // Invalidate session cache so next access reloads from DB
        ConversationSessionManager.shared.invalidateSession(for: identifier)
    }

    /// Stops every running reply before Erase All Data and returns the conversations it erases.
    ///
    /// A reply still running would write its message back after the erase, so the replies get
    /// up to the timeout to end and finish their last write.
    @MainActor
    func endAllRepliesBeforeErase(timeout: Duration = .seconds(10)) async -> [Conversation.ID] {
        // Capture the identifiers first: after the erase, scanAll no longer
        // lists the erased conversations, so their sessions would stay cached.
        let erasedIdentifiers = Array(conversations.value.keys)
        let sessions = erasedIdentifiers.compactMap {
            ConversationSessionManager.shared.cachedSession(for: $0)
        }
        for session in sessions {
            session.cancelCurrentTask {}
        }
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while sessions.contains(where: { $0.currentTask != nil }), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
        return erasedIdentifiers
    }

    /// Forgets the erased conversations, their sessions and the drafts after Erase All Data.
    @MainActor
    func didEraseAllData(erasedConversations: [Conversation.ID]) {
        clearRichEditorObject()
        ConversationManager.shouldShowGuideMessage = true
        scanAll()
        for identifier in erasedConversations {
            ConversationSessionManager.shared.invalidateSession(for: identifier)
        }
    }
}

extension ConversationManager {
    func message(within conv: Conversation.ID) -> [Message] {
        sdb.listMessages(within: conv)
    }
}

extension Notification.Name {
    static let newChatCreated = Notification.Name("newChatCreated")
}

extension ConversationManager {
    static var shouldShowGuideMessage: Bool {
        get {
            if UserDefaults.standard.object(forKey: "ShowGuideMessage") == nil {
                // true on initial start
                UserDefaults.standard.set(true, forKey: "ShowGuideMessage")
                return true
            }
            return UserDefaults.standard.bool(forKey: "ShowGuideMessage")
        }
        set {
            UserDefaults.standard.set(newValue, forKey: "ShowGuideMessage")
        }
    }
}
