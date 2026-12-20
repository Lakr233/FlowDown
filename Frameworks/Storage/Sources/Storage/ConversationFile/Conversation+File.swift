import Foundation

public extension Conversation {
    /// A conversation the database does not hold, built in memory for the conversation list (step 3): a conversation
    /// made in a data area gets no row, and its title, icon and the rest are records of its file (`ConversationInfo`).
    static func inMemory(id: String, creation: Date, deviceId: String = Storage.deviceId) -> Conversation {
        let conversation = Conversation(deviceId: deviceId)
        conversation.objectId = id
        conversation.creation = creation
        conversation.modified = creation
        return conversation
    }

    /// A copy with every field: the conversation list changes a copy and hands it on, leaving the one it had as it was.
    func copy() -> Conversation {
        let copy = Conversation(deviceId: deviceId)
        copy.objectId = objectId
        copy.title = title
        copy.creation = creation
        copy.icon = icon
        copy.isFavorite = isFavorite
        copy.shouldAutoRename = shouldAutoRename
        copy.modelId = modelId
        copy.removed = removed
        copy.modified = modified
        return copy
    }
}
