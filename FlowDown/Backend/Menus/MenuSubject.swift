import Foundation

enum MenuMessageRole: String, CaseIterable, Hashable, Sendable {
    case user
    case assistant
    case tool
    case error
    case hint
}

struct MenuConversationRef: Hashable, Sendable {
    var id: UUID
    var title: String
    var creationDateText: String
    var isFavorite: Bool
    var hasCustomIcon: Bool
    var isEmpty: Bool
    var isRunning: Bool
    var isFailedMigrationReadOnly: Bool

    init(
        id: UUID,
        title: String,
        creationDateText: String = "",
        isFavorite: Bool = false,
        hasCustomIcon: Bool = false,
        isEmpty: Bool = false,
        isRunning: Bool = false,
        isFailedMigrationReadOnly: Bool = false,
    ) {
        self.id = id
        self.title = title
        self.creationDateText = creationDateText
        self.isFavorite = isFavorite
        self.hasCustomIcon = hasCustomIcon
        self.isEmpty = isEmpty
        self.isRunning = isRunning
        self.isFailedMigrationReadOnly = isFailedMigrationReadOnly
    }
}

struct MenuMessageRef: Hashable, Sendable {
    var id: UUID
    var conversationID: UUID
    var role: MenuMessageRole
    var hasText: Bool
    var hasAttachments: Bool
    var imageCount: Int
    var isFailedMigrationReadOnly: Bool
    var canRetry: Bool
    var canRedoEdit: Bool
    var canRewrite: Bool
    var canEdit: Bool
    var canShare: Bool
    var canCopyAsImage: Bool
    var followingMessageCount: Int

    init(
        id: UUID,
        conversationID: UUID,
        role: MenuMessageRole,
        hasText: Bool = true,
        hasAttachments: Bool = false,
        imageCount: Int = 0,
        isFailedMigrationReadOnly: Bool = false,
        canRetry: Bool = true,
        canRedoEdit: Bool = false,
        canRewrite: Bool = true,
        canEdit: Bool = true,
        canShare: Bool = true,
        canCopyAsImage: Bool = true,
        followingMessageCount: Int = 0,
    ) {
        self.id = id
        self.conversationID = conversationID
        self.role = role
        self.hasText = hasText
        self.hasAttachments = hasAttachments
        self.imageCount = imageCount
        self.isFailedMigrationReadOnly = isFailedMigrationReadOnly
        self.canRetry = canRetry
        self.canRedoEdit = canRedoEdit
        self.canRewrite = canRewrite
        self.canEdit = canEdit
        self.canShare = canShare
        self.canCopyAsImage = canCopyAsImage
        self.followingMessageCount = followingMessageCount
    }
}

struct MenuAttachmentRef: Hashable, Sendable {
    enum Kind: String, CaseIterable, Hashable, Sendable {
        case image
        case file
    }

    var id: String
    var messageID: UUID
    var conversationID: UUID
    var kind: Kind
    var fileName: String
    var isFailedMigrationReadOnly: Bool

    init(
        id: String,
        messageID: UUID,
        conversationID: UUID,
        kind: Kind,
        fileName: String,
        isFailedMigrationReadOnly: Bool = false,
    ) {
        self.id = id
        self.messageID = messageID
        self.conversationID = conversationID
        self.kind = kind
        self.fileName = fileName
        self.isFailedMigrationReadOnly = isFailedMigrationReadOnly
    }
}

struct MenuModelRef: Hashable, Sendable {
    var id: String
    var displayName: String
    var isLocal: Bool
    var modelIdentifier: String
    var canDuplicate: Bool

    init(
        id: String,
        displayName: String,
        isLocal: Bool,
        modelIdentifier: String,
        canDuplicate: Bool = false,
    ) {
        self.id = id
        self.displayName = displayName
        self.isLocal = isLocal
        self.modelIdentifier = modelIdentifier
        self.canDuplicate = canDuplicate
    }
}

struct MenuMCPServerRef: Hashable, Sendable {
    var id: UUID
    var displayName: String
    var isEnabled: Bool
    var requiresLogin: Bool
    var isLoggedIn: Bool

    init(
        id: UUID,
        displayName: String,
        isEnabled: Bool = true,
        requiresLogin: Bool = false,
        isLoggedIn: Bool = false,
    ) {
        self.id = id
        self.displayName = displayName
        self.isEnabled = isEnabled
        self.requiresLogin = requiresLogin
        self.isLoggedIn = isLoggedIn
    }
}

struct MenuChatTemplateRef: Hashable, Sendable {
    var id: UUID
    var name: String

    init(id: UUID, name: String) {
        self.id = id
        self.name = name
    }
}

struct MenuEvaluationSessionRef: Hashable, Sendable {
    var id: UUID
    var title: String

    init(id: UUID, title: String) {
        self.id = id
        self.title = title
    }
}

struct MenuEvaluationCaseRef: Hashable, Sendable {
    var id: String
    var sessionID: UUID
    var title: String
    var isFlagged: Bool
    var canRerun: Bool

    init(
        id: String,
        sessionID: UUID,
        title: String,
        isFlagged: Bool = false,
        canRerun: Bool = true,
    ) {
        self.id = id
        self.sessionID = sessionID
        self.title = title
        self.isFlagged = isFlagged
        self.canRerun = canRerun
    }
}

struct MenuLogEntryRef: Hashable, Sendable {
    var id: String
    var timestampText: String
    var hasBody: Bool

    init(id: String, timestampText: String, hasBody: Bool = true) {
        self.id = id
        self.timestampText = timestampText
        self.hasBody = hasBody
    }
}

enum MenuPage: String, CaseIterable, Hashable, Sendable {
    case sidebar
    case chat
    case modelList
    case modelEditor
    case chatTemplateList
    case chatTemplateEditor
    case mcpTools
    case mcpEditor
    case logViewer
    case evaluationAssistant
    case evaluationStatus
    case evaluationCaseDetail
    case evaluationHistory
    case hubModelDownload
}

enum MenuSubject: Hashable, Sendable {
    case conversation(MenuConversationRef)
    case conversations([MenuConversationRef])
    case message(MenuMessageRef)
    case messageAttachment(MenuAttachmentRef)
    case toolAttachments(messageID: UUID, conversationID: UUID, imageCount: Int)
    case model(MenuModelRef)
    case mcpServer(MenuMCPServerRef)
    case chatTemplate(MenuChatTemplateRef)
    case evaluationSession(MenuEvaluationSessionRef)
    case evaluationCase(MenuEvaluationCaseRef)
    case logEntry(MenuLogEntryRef)
    case page(MenuPage)
}

/// Stable context-menu item identifier so migrated context menus never pass `identifier: nil`.
struct MenuItemID: Hashable, Sendable {
    let rawValue: String

    init(rawValue: String) {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        self.rawValue = trimmed.isEmpty ? "item:unknown" : trimmed
    }

    init?(identifier: (any NSCopying)?) {
        if let nsString = identifier as? NSString {
            let value = (nsString as String).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { return nil }
            rawValue = value
        } else if let string = identifier as? String {
            let value = string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { return nil }
            rawValue = value
        } else {
            return nil
        }
    }

    var nsStringIdentifier: NSString {
        rawValue as NSString
    }

    static func conversation(_ id: UUID) -> MenuItemID {
        MenuItemID(rawValue: "conversation:\(id.uuidString)")
    }

    static func conversations(_ ids: [UUID]) -> MenuItemID {
        let joined = ids.map(\.uuidString).sorted().joined(separator: ",")
        return MenuItemID(rawValue: "conversations:\(joined.isEmpty ? "empty" : joined)")
    }

    static func message(_ id: UUID) -> MenuItemID {
        MenuItemID(rawValue: "message:\(id.uuidString)")
    }

    static func attachment(_ id: String) -> MenuItemID {
        MenuItemID(rawValue: "attachment:\(id)")
    }

    static func toolAttachments(messageID: UUID) -> MenuItemID {
        MenuItemID(rawValue: "toolAttachments:\(messageID.uuidString)")
    }

    static func model(_ id: String) -> MenuItemID {
        MenuItemID(rawValue: "model:\(id)")
    }

    static func mcpServer(_ id: UUID) -> MenuItemID {
        MenuItemID(rawValue: "mcpServer:\(id.uuidString)")
    }

    static func chatTemplate(_ id: UUID) -> MenuItemID {
        MenuItemID(rawValue: "chatTemplate:\(id.uuidString)")
    }

    static func evaluationSession(_ id: UUID) -> MenuItemID {
        MenuItemID(rawValue: "evaluationSession:\(id.uuidString)")
    }

    static func evaluationCase(_ id: String) -> MenuItemID {
        MenuItemID(rawValue: "evaluationCase:\(id)")
    }

    static func logEntry(_ id: String) -> MenuItemID {
        MenuItemID(rawValue: "logEntry:\(id)")
    }

    static func page(_ page: MenuPage) -> MenuItemID {
        MenuItemID(rawValue: "page:\(page.rawValue)")
    }
}
