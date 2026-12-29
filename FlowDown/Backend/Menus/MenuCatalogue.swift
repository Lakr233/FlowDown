import Foundation

struct MenuKeyModifiers: OptionSet, Hashable, Sendable {
    let rawValue: Int

    static let command = MenuKeyModifiers(rawValue: 1 << 0)
    static let shift = MenuKeyModifiers(rawValue: 1 << 1)
    static let alternate = MenuKeyModifiers(rawValue: 1 << 2)
    static let control = MenuKeyModifiers(rawValue: 1 << 3)
}

struct MenuShortcut: Hashable, Sendable {
    var input: String
    var modifiers: MenuKeyModifiers
    var yieldsWhenEditingText: Bool

    init(input: String, modifiers: MenuKeyModifiers = [], yieldsWhenEditingText: Bool? = nil) {
        self.input = input
        self.modifiers = modifiers
        self.yieldsWhenEditingText = yieldsWhenEditingText ?? modifiers.isEmpty
    }
}

struct MenuConfirmation: Hashable, Sendable {
    var title: String
    var message: String
    var confirmTitle: String
    var cancelTitle: String
    var isDestructive: Bool

    init(
        title: String,
        message: String,
        confirmTitle: String = String(localized: "Delete"),
        cancelTitle: String = String(localized: "Cancel"),
        isDestructive: Bool = true,
    ) {
        self.title = title
        self.message = message
        self.confirmTitle = confirmTitle
        self.cancelTitle = cancelTitle
        self.isDestructive = isDestructive
    }
}

enum MenuActionID: String, CaseIterable, Hashable, Sendable {
    // Conversation
    case terminateConversation
    case newChat
    case newChatWithTemplate
    case showSidebar
    case favoriteConversation
    case unfavoriteConversation
    case renameConversation
    case pickConversationIcon
    case generateConversationTitle
    case saveConversationImage
    case exportConversationDocument
    case exportConversationMarkdown
    case exportConversationPlainText
    case exportConversationFile
    case compressConversation
    case generateChatTemplate
    case duplicateConversation
    case removeConversationIcon
    case deleteConversation

    // Message, tool attachments, and single attachment tiles
    case retryMessage
    case redoEditMessage
    case copyMessage
    case viewRawMessage
    case copyAsImage
    case shareMessage
    case rewriteMessage
    case editMessage
    case deleteMessage
    case deleteMessageAndAfter
    case saveAllImages
    case quickLookAttachment
    case copyAttachmentImage
    case shareAttachment
    case exportAttachment
    case addAttachmentToInput

    // Trace search sources
    case viewTraceSource
    case shareTraceSource
    case openTraceSourceInBrowser

    // Models
    case newChatWithModel
    case validateModel
    case evaluateModel
    case openModelOnHuggingFace
    case exportModel
    case duplicateModel
    case deleteModel

    // Subscription accounts
    case manageSubscriptionUsage
    case removeSubscriptionAccount

    // Chat templates
    case editChatTemplate
    case duplicateChatTemplate
    case exportChatTemplate
    case deleteChatTemplate

    // MCP servers
    case signInMCPServer
    case signOutMCPServer
    case enableMCPServer
    case disableMCPServer
    case verifyMCPServerConfig
    case exportMCPServer
    case deleteMCPServer

    // Evaluations
    case openEvaluationSession
    case exportEvaluationSession
    case deleteEvaluationSession
    case markEvaluationCaseSuccess
    case markEvaluationCaseFailure
    case rerunEvaluationCase
    case deleteEvaluationCase

    // Logs
    case copyLogLine
    case copyLogMessage
    case filterLogLevel
    case filterLogCategory
    case refreshLogs
    case shareLogs
    case clearLogs

    // Page & Mac menu bar commands
    case toggleSidebar
    case searchConversations
    case focusInput
    case toggleTools
    case previousConversation
    case nextConversation
    case openSettings
    case checkForUpdates
    case closeWindow
    case exitApp
}

struct MenuActionDefinition: Hashable, Sendable {
    var id: MenuActionID
    var title: String
    var shortTitle: String?
    var symbol: String
    var isDestructive: Bool
    var confirmation: MenuConfirmation?
    var shortcut: MenuShortcut?
    var firstPickIsDefault: Bool

    init(
        id: MenuActionID,
        title: String,
        shortTitle: String? = nil,
        symbol: String,
        isDestructive: Bool = false,
        confirmation: MenuConfirmation? = nil,
        shortcut: MenuShortcut? = nil,
        firstPickIsDefault: Bool = false,
    ) {
        self.id = id
        self.title = title
        self.shortTitle = shortTitle
        self.symbol = symbol
        self.isDestructive = isDestructive
        self.confirmation = confirmation
        self.shortcut = shortcut
        self.firstPickIsDefault = firstPickIsDefault
    }
}

enum MenuCatalogue {
    /// Destructive actions explicitly exempted from requiring a confirmation dialog.
    /// Empty-conversation deletion is also bypassed contextually in `MenuPlanner`.
    static let destructiveConfirmationExempt: Set<MenuActionID> = [
        .removeConversationIcon,
    ]

    static let swipeEligibleActions: Set<MenuActionID> = [
        .favoriteConversation,
        .unfavoriteConversation,
        .duplicateConversation,
        .deleteConversation,
        .deleteModel,
        .removeSubscriptionAccount,
        .deleteChatTemplate,
        .deleteMCPServer,
        .deleteEvaluationSession,
    ]

    static var all: [MenuActionDefinition] {
        MenuActionID.allCases.map(definition(for:))
    }

    static func definition(for id: MenuActionID) -> MenuActionDefinition {
        switch id {
        // Conversation
        case .terminateConversation:
            MenuActionDefinition(
                id: .terminateConversation,
                title: String(localized: "Terminate"),
                shortTitle: String(localized: "Terminate"),
                symbol: "stop.circle",
                shortcut: MenuShortcut(input: ".", modifiers: [.command]),
            )
        case .newChat:
            MenuActionDefinition(
                id: .newChat,
                title: String(localized: "New Chat"),
                symbol: "plus",
                shortcut: MenuShortcut(input: "n", modifiers: [.command]),
            )
        case .newChatWithTemplate:
            MenuActionDefinition(
                id: .newChatWithTemplate,
                title: String(localized: "New Chat with Template"),
                symbol: "doc.badge.plus",
            )
        case .showSidebar:
            MenuActionDefinition(
                id: .showSidebar,
                title: String(localized: "Show Sidebar"),
                symbol: "sidebar.left",
            )
        case .favoriteConversation:
            MenuActionDefinition(
                id: .favoriteConversation,
                title: String(localized: "Favorite (Menu Action)", defaultValue: "Favorite"),
                shortTitle: String(localized: "Favorite (Menu Action)", defaultValue: "Favorite"),
                symbol: "star",
                shortcut: MenuShortcut(input: "s", modifiers: [.command, .shift]),
            )
        case .unfavoriteConversation:
            MenuActionDefinition(
                id: .unfavoriteConversation,
                title: String(localized: "Unfavorite"),
                shortTitle: String(localized: "Unfavorite"),
                symbol: "star.slash",
            )
        case .renameConversation:
            MenuActionDefinition(
                id: .renameConversation,
                title: String(localized: "Rename"),
                symbol: "pencil",
                shortcut: MenuShortcut(input: "r", modifiers: [.command, .shift]),
            )
        case .pickConversationIcon:
            MenuActionDefinition(
                id: .pickConversationIcon,
                title: String(localized: "Pick New Icon"),
                symbol: "face.smiling",
            )
        case .generateConversationTitle:
            MenuActionDefinition(
                id: .generateConversationTitle,
                title: String(localized: "Generate New Title"),
                symbol: "sparkles",
            )
        case .saveConversationImage:
            MenuActionDefinition(
                id: .saveConversationImage,
                title: String(localized: "Save Image"),
                symbol: "text.below.photo",
            )
        case .exportConversationDocument:
            MenuActionDefinition(
                id: .exportConversationDocument,
                title: String(localized: "Export Document"),
                symbol: "square.and.arrow.up",
            )
        case .exportConversationMarkdown:
            MenuActionDefinition(
                id: .exportConversationMarkdown,
                title: String(localized: "Export Markdown"),
                symbol: "doc.richtext",
                shortcut: MenuShortcut(input: "e", modifiers: [.command, .shift]),
            )
        case .exportConversationPlainText:
            MenuActionDefinition(
                id: .exportConversationPlainText,
                title: String(localized: "Export Plain Text"),
                symbol: "doc.plaintext",
            )
        case .exportConversationFile:
            MenuActionDefinition(
                id: .exportConversationFile,
                title: String(localized: "Export Conversation File"),
                symbol: "doc.zipper",
            )
        case .compressConversation:
            MenuActionDefinition(
                id: .compressConversation,
                title: String(localized: "Compress to New Chat"),
                symbol: "arrow.down.doc",
            )
        case .generateChatTemplate:
            MenuActionDefinition(
                id: .generateChatTemplate,
                title: String(localized: "Generate Chat Template"),
                symbol: "wand.and.stars",
            )
        case .duplicateConversation:
            MenuActionDefinition(
                id: .duplicateConversation,
                title: String(localized: "Duplicate"),
                shortTitle: String(localized: "Duplicate"),
                symbol: "doc.on.doc",
                shortcut: MenuShortcut(input: "d", modifiers: [.command]),
            )
        case .removeConversationIcon:
            MenuActionDefinition(
                id: .removeConversationIcon,
                title: String(localized: "Remove Icon"),
                shortTitle: String(localized: "Remove Icon"),
                symbol: "xmark.circle",
                isDestructive: true,
                confirmation: nil,
            )
        case .deleteConversation:
            MenuActionDefinition(
                id: .deleteConversation,
                title: String(localized: "Delete Conversation"),
                shortTitle: String(localized: "Delete"),
                symbol: "trash",
                isDestructive: true,
                confirmation: MenuConfirmation(
                    title: String(localized: "Delete Conversation"),
                    message: String(localized: "Are you sure you want to delete this conversation? This action cannot be undone."),
                    confirmTitle: String(localized: "Delete"),
                    cancelTitle: String(localized: "Cancel"),
                    isDestructive: true,
                ),
                shortcut: MenuShortcut(input: "\u{8}", modifiers: [.command, .shift]),
            )

        // Message & Attachments
        case .retryMessage:
            MenuActionDefinition(
                id: .retryMessage,
                title: String(localized: "Retry"),
                symbol: "arrow.clockwise",
                shortcut: MenuShortcut(input: "r", modifiers: [.command]),
            )
        case .redoEditMessage:
            MenuActionDefinition(
                id: .redoEditMessage,
                title: String(localized: "Redo (Edit)"),
                symbol: "arrow.uturn.backward",
            )
        case .copyMessage:
            MenuActionDefinition(
                id: .copyMessage,
                title: String(localized: "Copy"),
                symbol: "doc.on.doc",
            )
        case .viewRawMessage:
            MenuActionDefinition(
                id: .viewRawMessage,
                title: String(localized: "View Raw"),
                symbol: "doc.text.magnifyingglass",
            )
        case .copyAsImage:
            MenuActionDefinition(
                id: .copyAsImage,
                title: String(localized: "Copy as Image"),
                symbol: "photo.on.rectangle",
            )
        case .shareMessage:
            MenuActionDefinition(
                id: .shareMessage,
                title: String(localized: "Share"),
                symbol: "square.and.arrow.up",
            )
        case .rewriteMessage:
            MenuActionDefinition(
                id: .rewriteMessage,
                title: String(localized: "Rewrite"),
                symbol: "sparkles",
            )
        case .editMessage:
            MenuActionDefinition(
                id: .editMessage,
                title: String(localized: "Edit"),
                symbol: "pencil",
            )
        case .deleteMessage:
            MenuActionDefinition(
                id: .deleteMessage,
                title: String(localized: "Delete"),
                shortTitle: String(localized: "Delete"),
                symbol: "trash",
                isDestructive: true,
                confirmation: MenuConfirmation(
                    title: String(localized: "Delete Message"),
                    message: String(localized: "Are you sure you want to delete this message? This action cannot be undone."),
                    confirmTitle: String(localized: "Delete"),
                    cancelTitle: String(localized: "Cancel"),
                    isDestructive: true,
                ),
            )
        case .deleteMessageAndAfter:
            MenuActionDefinition(
                id: .deleteMessageAndAfter,
                title: String(localized: "Delete w/ After"),
                shortTitle: String(localized: "Delete"),
                symbol: "trash.slash",
                isDestructive: true,
                confirmation: MenuConfirmation(
                    title: String(localized: "Delete w/ After"),
                    message: String(localized: "Are you sure you want to delete this message? This action cannot be undone."),
                    confirmTitle: String(localized: "Delete"),
                    cancelTitle: String(localized: "Cancel"),
                    isDestructive: true,
                ),
            )
        case .saveAllImages:
            MenuActionDefinition(
                id: .saveAllImages,
                title: String(localized: "Save All Images"),
                symbol: "square.and.arrow.down.on.square",
            )
        case .quickLookAttachment:
            MenuActionDefinition(
                id: .quickLookAttachment,
                title: String(localized: "Quick Look"),
                symbol: "eye",
            )
        case .copyAttachmentImage:
            MenuActionDefinition(
                id: .copyAttachmentImage,
                title: String(localized: "Copy Image"),
                symbol: "doc.on.doc",
            )
        case .shareAttachment:
            MenuActionDefinition(
                id: .shareAttachment,
                title: String(localized: "Share"),
                symbol: "square.and.arrow.up",
            )
        case .exportAttachment:
            MenuActionDefinition(
                id: .exportAttachment,
                title: String(localized: "Export Document"),
                symbol: "square.and.arrow.down",
            )
        case .addAttachmentToInput:
            MenuActionDefinition(
                id: .addAttachmentToInput,
                title: String(localized: "Add to Input"),
                symbol: "arrow.turn.down.left",
            )

        // Trace Search Source
        case .viewTraceSource:
            MenuActionDefinition(
                id: .viewTraceSource,
                title: String(localized: "View"),
                symbol: "eye",
            )
        case .shareTraceSource:
            MenuActionDefinition(
                id: .shareTraceSource,
                title: String(localized: "Share"),
                symbol: "square.and.arrow.up",
            )
        case .openTraceSourceInBrowser:
            MenuActionDefinition(
                id: .openTraceSourceInBrowser,
                title: String(localized: "Open in Default Browser"),
                symbol: "safari",
            )

        // Model
        case .newChatWithModel:
            MenuActionDefinition(
                id: .newChatWithModel,
                title: String(localized: "New Chat with Model"),
                symbol: "plus.bubble",
            )
        case .validateModel:
            MenuActionDefinition(
                id: .validateModel,
                title: String(localized: "Verify Model"),
                symbol: "testtube.2",
            )
        case .evaluateModel:
            MenuActionDefinition(
                id: .evaluateModel,
                title: String(localized: "Evaluate"),
                symbol: "chart.bar.xaxis.ascending",
            )
        case .openModelOnHuggingFace:
            MenuActionDefinition(
                id: .openModelOnHuggingFace,
                title: String(localized: "Open in Hugging Face"),
                symbol: "safari",
            )
        case .exportModel:
            MenuActionDefinition(
                id: .exportModel,
                title: String(localized: "Export Model"),
                symbol: "square.and.arrow.up",
            )
        case .duplicateModel:
            MenuActionDefinition(
                id: .duplicateModel,
                title: String(localized: "Duplicate"),
                shortTitle: String(localized: "Duplicate"),
                symbol: "doc.on.doc",
            )
        case .deleteModel:
            MenuActionDefinition(
                id: .deleteModel,
                title: String(localized: "Delete Model"),
                shortTitle: String(localized: "Delete"),
                symbol: "trash",
                isDestructive: true,
                confirmation: MenuConfirmation(
                    title: String(localized: "Delete Model"),
                    message: String(localized: "Are you sure you want to delete this model? This action cannot be undone."),
                    confirmTitle: String(localized: "Delete"),
                    cancelTitle: String(localized: "Cancel"),
                    isDestructive: true,
                ),
            )

        // Subscription Account
        case .manageSubscriptionUsage:
            MenuActionDefinition(
                id: .manageSubscriptionUsage,
                title: String(localized: "Manage Usage"),
                symbol: "chart.bar",
            )
        case .removeSubscriptionAccount:
            MenuActionDefinition(
                id: .removeSubscriptionAccount,
                title: String(localized: "Remove Account"),
                shortTitle: String(localized: "Remove"),
                symbol: "trash",
                isDestructive: true,
                confirmation: MenuConfirmation(
                    title: String(localized: "Remove Account"),
                    message: String(localized: "This removes the account and its models. If iCloud Sync is on, they are also removed from your other devices. Your conversations are kept."),
                    confirmTitle: String(localized: "Remove"),
                    cancelTitle: String(localized: "Cancel"),
                    isDestructive: true,
                ),
            )

        // Chat Template
        case .editChatTemplate:
            MenuActionDefinition(
                id: .editChatTemplate,
                title: String(localized: "Edit"),
                symbol: "pencil",
            )
        case .duplicateChatTemplate:
            MenuActionDefinition(
                id: .duplicateChatTemplate,
                title: String(localized: "Duplicate"),
                shortTitle: String(localized: "Duplicate"),
                symbol: "doc.on.doc",
            )
        case .exportChatTemplate:
            MenuActionDefinition(
                id: .exportChatTemplate,
                title: String(localized: "Export Template"),
                symbol: "square.and.arrow.up",
            )
        case .deleteChatTemplate:
            MenuActionDefinition(
                id: .deleteChatTemplate,
                title: String(localized: "Delete Template"),
                shortTitle: String(localized: "Delete"),
                symbol: "trash",
                isDestructive: true,
                confirmation: MenuConfirmation(
                    title: String(localized: "Delete Template"),
                    message: String(localized: "Are you sure you want to delete this template? This action cannot be undone."),
                    confirmTitle: String(localized: "Delete"),
                    cancelTitle: String(localized: "Cancel"),
                    isDestructive: true,
                ),
            )

        // MCP Server
        case .signInMCPServer:
            MenuActionDefinition(
                id: .signInMCPServer,
                title: String(localized: "Sign In"),
                symbol: "person.badge.key",
            )
        case .signOutMCPServer:
            MenuActionDefinition(
                id: .signOutMCPServer,
                title: String(localized: "Sign Out"),
                symbol: "rectangle.portrait.and.arrow.right",
            )
        case .enableMCPServer:
            MenuActionDefinition(
                id: .enableMCPServer,
                title: String(localized: "Enable"),
                symbol: "play.circle",
            )
        case .disableMCPServer:
            MenuActionDefinition(
                id: .disableMCPServer,
                title: String(localized: "Disable"),
                symbol: "pause.circle",
            )
        case .verifyMCPServerConfig:
            MenuActionDefinition(
                id: .verifyMCPServerConfig,
                title: String(localized: "Verify Configuration"),
                symbol: "checkmark.shield",
            )
        case .exportMCPServer:
            MenuActionDefinition(
                id: .exportMCPServer,
                title: String(localized: "Export Server"),
                symbol: "square.and.arrow.up",
            )
        case .deleteMCPServer:
            MenuActionDefinition(
                id: .deleteMCPServer,
                title: String(localized: "Delete Server"),
                shortTitle: String(localized: "Delete"),
                symbol: "trash",
                isDestructive: true,
                confirmation: MenuConfirmation(
                    title: String(localized: "Delete Server"),
                    message: String(localized: "Are you sure you want to delete this MCP server? This action cannot be undone."),
                    confirmTitle: String(localized: "Delete"),
                    cancelTitle: String(localized: "Cancel"),
                    isDestructive: true,
                ),
            )

        // Evaluation
        case .openEvaluationSession:
            MenuActionDefinition(
                id: .openEvaluationSession,
                title: String(localized: "Open"),
                symbol: "arrow.up.right.square",
            )
        case .exportEvaluationSession:
            MenuActionDefinition(
                id: .exportEvaluationSession,
                title: String(localized: "Export Evaluation"),
                symbol: "square.and.arrow.up",
            )
        case .deleteEvaluationSession:
            MenuActionDefinition(
                id: .deleteEvaluationSession,
                title: String(localized: "Delete Evaluation"),
                shortTitle: String(localized: "Delete"),
                symbol: "trash",
                isDestructive: true,
                confirmation: MenuConfirmation(
                    title: String(localized: "Delete Evaluation"),
                    message: String(localized: "Are you sure you want to delete this evaluation? This action cannot be undone."),
                    confirmTitle: String(localized: "Delete"),
                    cancelTitle: String(localized: "Cancel"),
                    isDestructive: true,
                ),
            )
        case .markEvaluationCaseSuccess:
            MenuActionDefinition(
                id: .markEvaluationCaseSuccess,
                title: String(localized: "Mark as Success"),
                symbol: "checkmark.circle",
            )
        case .markEvaluationCaseFailure:
            MenuActionDefinition(
                id: .markEvaluationCaseFailure,
                title: String(localized: "Mark as Failure"),
                symbol: "xmark.circle",
            )
        case .rerunEvaluationCase:
            MenuActionDefinition(
                id: .rerunEvaluationCase,
                title: String(localized: "Re-run"),
                symbol: "arrow.clockwise",
            )
        case .deleteEvaluationCase:
            MenuActionDefinition(
                id: .deleteEvaluationCase,
                title: String(localized: "Delete Case"),
                shortTitle: String(localized: "Delete"),
                symbol: "trash",
                isDestructive: true,
                confirmation: MenuConfirmation(
                    title: String(localized: "Delete Case"),
                    message: String(localized: "Are you sure you want to delete this case? This action cannot be undone."),
                    confirmTitle: String(localized: "Delete"),
                    cancelTitle: String(localized: "Cancel"),
                    isDestructive: true,
                ),
            )

        // Log Viewer & Log Entry
        case .copyLogLine:
            MenuActionDefinition(
                id: .copyLogLine,
                title: String(localized: "Copy Line"),
                symbol: "doc.on.doc",
            )
        case .copyLogMessage:
            MenuActionDefinition(
                id: .copyLogMessage,
                title: String(localized: "Copy Message"),
                symbol: "text.quote",
            )
        case .filterLogLevel:
            MenuActionDefinition(
                id: .filterLogLevel,
                title: String(localized: "Filter by Level"),
                symbol: "slider.horizontal.3",
            )
        case .filterLogCategory:
            MenuActionDefinition(
                id: .filterLogCategory,
                title: String(localized: "Filter by Category"),
                symbol: "tag",
            )
        case .refreshLogs:
            MenuActionDefinition(
                id: .refreshLogs,
                title: String(localized: "Refresh"),
                symbol: "arrow.clockwise",
            )
        case .shareLogs:
            MenuActionDefinition(
                id: .shareLogs,
                title: String(localized: "Share"),
                symbol: "square.and.arrow.up",
            )
        case .clearLogs:
            MenuActionDefinition(
                id: .clearLogs,
                title: String(localized: "Clear Logs"),
                shortTitle: String(localized: "Clear"),
                symbol: "trash",
                isDestructive: true,
                confirmation: MenuConfirmation(
                    title: String(localized: "Clear Logs"),
                    message: String(localized: "Are you sure you want to clear all logs? This action cannot be undone."),
                    confirmTitle: String(localized: "Clear"),
                    cancelTitle: String(localized: "Cancel"),
                    isDestructive: true,
                ),
            )

        // Page & Mac Menu Bar Commands
        case .toggleSidebar:
            MenuActionDefinition(
                id: .toggleSidebar,
                title: String(localized: "Toggle Sidebar"),
                symbol: "sidebar.left",
                shortcut: MenuShortcut(input: "/", modifiers: [.control, .shift]),
            )
        case .searchConversations:
            MenuActionDefinition(
                id: .searchConversations,
                title: String(localized: "Search…"),
                symbol: "magnifyingglass",
                shortcut: MenuShortcut(input: "f", modifiers: [.command, .shift]),
            )
        case .focusInput:
            MenuActionDefinition(
                id: .focusInput,
                title: String(localized: "Focus Input"),
                symbol: "keyboard",
                shortcut: MenuShortcut(input: "l", modifiers: [.command]),
            )
        case .toggleTools:
            MenuActionDefinition(
                id: .toggleTools,
                title: String(localized: "Toggle Tools"),
                symbol: "wrench.and.screwdriver",
                shortcut: MenuShortcut(input: "t", modifiers: [.command]),
            )
        case .previousConversation:
            MenuActionDefinition(
                id: .previousConversation,
                title: String(localized: "Previous Conversation"),
                symbol: "chevron.up",
                shortcut: MenuShortcut(input: "UIKeyInputUpArrow", modifiers: [.command, .alternate]),
            )
        case .nextConversation:
            MenuActionDefinition(
                id: .nextConversation,
                title: String(localized: "Next Conversation"),
                symbol: "chevron.down",
                shortcut: MenuShortcut(input: "UIKeyInputDownArrow", modifiers: [.command, .alternate]),
            )
        case .openSettings:
            MenuActionDefinition(
                id: .openSettings,
                title: String(localized: "Settings..."),
                symbol: "gearshape",
                shortcut: MenuShortcut(input: ",", modifiers: [.command]),
            )
        case .checkForUpdates:
            MenuActionDefinition(
                id: .checkForUpdates,
                title: String(localized: "Check for Updates..."),
                symbol: "arrow.triangle.2.circlepath",
                shortcut: MenuShortcut(input: "u", modifiers: [.command, .shift]),
            )
        case .closeWindow:
            MenuActionDefinition(
                id: .closeWindow,
                title: String(localized: "Close"),
                symbol: "xmark",
                shortcut: MenuShortcut(input: "w", modifiers: [.command]),
            )
        case .exitApp:
            MenuActionDefinition(
                id: .exitApp,
                title: String(localized: "Exit"),
                symbol: "power",
                shortcut: MenuShortcut(input: "q", modifiers: [.command]),
            )
        }
    }
}

/// Single source of truth for external URLs opened by menu actions, eliminating list vs editor drift.
enum MenuURLs {
    static func huggingFaceModelURL(modelIdentifier: String) -> URL? {
        let trimmed = modelIdentifier
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmed.isEmpty else { return nil }
        let segments = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        guard !segments.isEmpty, segments.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            return nil
        }
        var components = URLComponents()
        components.scheme = "https"
        components.host = "huggingface.co"
        components.path = "/\(trimmed)"
        return components.url
    }
}
