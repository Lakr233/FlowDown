import Foundation

enum MenuMessageRole: String, CaseIterable, Hashable, Sendable {
    case user
    case assistant
    case tool
    case error
    case hint
}

struct MenuConversationRef: Hashable, Sendable {
    var id: String
    var title: String
    var creationDateText: String
    var isFavorite: Bool
    var hasCustomIcon: Bool
    var isEmpty: Bool
    var isRunning: Bool
    var isFailedMigrationReadOnly: Bool
    /// Why the sidebar row shows a status dot (downloading, or could not be opened); the context menu header shows it
    /// under the title. Nil for normal rows and other surfaces.
    var statusReason: String?

    init(
        id: String,
        title: String,
        creationDateText: String = "",
        isFavorite: Bool = false,
        hasCustomIcon: Bool = false,
        isEmpty: Bool = false,
        isRunning: Bool = false,
        isFailedMigrationReadOnly: Bool = false,
        statusReason: String? = nil,
    ) {
        self.id = id
        self.title = title
        self.statusReason = statusReason
        self.creationDateText = creationDateText
        self.isFavorite = isFavorite
        self.hasCustomIcon = hasCustomIcon
        self.isEmpty = isEmpty
        self.isRunning = isRunning
        self.isFailedMigrationReadOnly = isFailedMigrationReadOnly
    }
}

struct MenuMessageRef: Hashable, Sendable {
    var id: String
    var conversationID: String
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
        id: String,
        conversationID: String,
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
    var messageID: String
    var conversationID: String
    var kind: Kind
    var fileName: String
    var isFailedMigrationReadOnly: Bool
    /// Whether the menu saves the file itself, where Share cannot.
    var canExport = false
    var canAddToInput = true

    init(
        id: String,
        messageID: String,
        conversationID: String,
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

struct MenuSubscriptionAccountRef: Hashable, Sendable {
    var id: String
    var displayName: String
}

struct MenuMCPServerRef: Hashable, Sendable {
    var id: String
    var displayName: String
    var isEnabled: Bool
    var requiresLogin: Bool
    var isLoggedIn: Bool

    init(
        id: String,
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
    enum OutcomeState: String, CaseIterable, Hashable, Sendable {
        case pass
        case fail
        case pending
    }

    var id: String
    var sessionID: UUID
    var title: String
    var outcome: OutcomeState
    var canRerun: Bool

    init(
        id: String,
        sessionID: UUID,
        title: String,
        outcome: OutcomeState = .pending,
        canRerun: Bool = true,
    ) {
        self.id = id
        self.sessionID = sessionID
        self.title = title
        self.outcome = outcome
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

struct MenuTraceSourceRef: Hashable, Sendable {
    var id: String
    var host: String
    var urlString: String
    var opensInBrowser: Bool

    init(
        id: String,
        host: String,
        urlString: String,
        opensInBrowser: Bool,
    ) {
        self.id = id
        self.host = host
        self.urlString = urlString
        self.opensInBrowser = opensInBrowser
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
    case message(MenuMessageRef)
    case messageAttachment(MenuAttachmentRef)
    case toolAttachments(messageID: String, conversationID: String, imageCount: Int)
    case traceSearchSource(MenuTraceSourceRef)
    case model(MenuModelRef)
    case subscriptionAccount(MenuSubscriptionAccountRef)
    case mcpServer(MenuMCPServerRef)
    case chatTemplate(MenuChatTemplateRef)
    case evaluationSession(MenuEvaluationSessionRef)
    case evaluationCase(MenuEvaluationCaseRef)
    case logEntry(MenuLogEntryRef)
    case page(MenuPage)
}

/// Stable context-menu item identifier so migrated context menus never pass `identifier: nil`.
/// Preserves raw string IDs verbatim (including colons such as `fdconv-pending:<path>` and exact casing).
struct MenuItemID: Hashable, Sendable {
    let rawValue: String

    init(rawValue: String) {
        let isBlank = rawValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        self.rawValue = isBlank ? "item:unknown" : rawValue
    }

    init?(identifier: (any NSCopying)?) {
        let value: String
        if let nsString = identifier as? NSString {
            value = nsString as String
        } else if let string = identifier as? String {
            value = string
        } else {
            return nil
        }
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        rawValue = value
    }

    var nsStringIdentifier: NSString {
        rawValue as NSString
    }

    /// Leading namespace before the first colon (for example `"conversation"` or `"message"`).
    var kind: String {
        guard let separator = rawValue.firstIndex(of: ":") else {
            return rawValue
        }
        return String(rawValue[..<separator])
    }

    /// Verbatim payload after the first colon, preserving embedded colons, slashes, and casing.
    var payload: String {
        guard let separator = rawValue.firstIndex(of: ":") else {
            return ""
        }
        return String(rawValue[rawValue.index(after: separator)...])
    }

    static func conversation(_ id: String) -> MenuItemID {
        MenuItemID(rawValue: "conversation:\(id)")
    }

    static func message(_ id: String) -> MenuItemID {
        MenuItemID(rawValue: "message:\(id)")
    }

    static func attachment(_ id: String) -> MenuItemID {
        MenuItemID(rawValue: "attachment:\(id)")
    }

    static func toolAttachments(messageID: String) -> MenuItemID {
        MenuItemID(rawValue: "toolAttachments:\(messageID)")
    }

    static func traceSource(_ id: String) -> MenuItemID {
        MenuItemID(rawValue: "traceSource:\(id)")
    }

    static func model(_ id: String) -> MenuItemID {
        MenuItemID(rawValue: "model:\(id)")
    }

    static func mcpServer(_ id: String) -> MenuItemID {
        MenuItemID(rawValue: "mcpServer:\(id)")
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
