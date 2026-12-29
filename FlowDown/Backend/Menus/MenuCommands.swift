import Combine
import Foundation
import Storage
import UIKit

extension MenuKeyModifiers {
    var uiKeyModifierFlags: UIKeyModifierFlags {
        var flags: UIKeyModifierFlags = []
        if contains(.command) { flags.insert(.command) }
        if contains(.shift) { flags.insert(.shift) }
        if contains(.alternate) { flags.insert(.alternate) }
        if contains(.control) { flags.insert(.control) }
        return flags
    }

    init(uiKeyModifierFlags flags: UIKeyModifierFlags) {
        var modifiers: MenuKeyModifiers = []
        if flags.contains(.command) { modifiers.insert(.command) }
        if flags.contains(.shift) { modifiers.insert(.shift) }
        if flags.contains(.alternate) { modifiers.insert(.alternate) }
        if flags.contains(.control) { modifiers.insert(.control) }
        self = modifiers
    }
}

@MainActor
protocol MenuBarBuilder {
    func insertChild(_ childMenu: UIMenu, atStartOfMenu parentIdentifier: UIMenu.Identifier)
    func insertChild(_ childMenu: UIMenu, atEndOfMenu parentIdentifier: UIMenu.Identifier)
    func insertSibling(_ siblingMenu: UIMenu, afterMenu siblingIdentifier: UIMenu.Identifier)
    func replace(menu replacedIdentifier: UIMenu.Identifier, with replacementMenu: UIMenu)
    func remove(menu removedIdentifier: UIMenu.Identifier)
}

@MainActor
private struct UIMenuBuilderAdapter: MenuBarBuilder {
    let builder: UIMenuBuilder

    func insertChild(_ childMenu: UIMenu, atStartOfMenu parentIdentifier: UIMenu.Identifier) {
        builder.insertChild(childMenu, atStartOfMenu: parentIdentifier)
    }

    func insertChild(_ childMenu: UIMenu, atEndOfMenu parentIdentifier: UIMenu.Identifier) {
        builder.insertChild(childMenu, atEndOfMenu: parentIdentifier)
    }

    func insertSibling(_ siblingMenu: UIMenu, afterMenu siblingIdentifier: UIMenu.Identifier) {
        builder.insertSibling(siblingMenu, afterMenu: siblingIdentifier)
    }

    func replace(menu replacedIdentifier: UIMenu.Identifier, with replacementMenu: UIMenu) {
        builder.replace(menu: replacedIdentifier, with: replacementMenu)
    }

    func remove(menu removedIdentifier: UIMenu.Identifier) {
        builder.remove(menu: removedIdentifier)
    }
}

struct MenuCommandSpec: Hashable, Sendable {
    var action: MenuActionID
    var title: String
    var symbol: String
    var shortcut: MenuShortcut
    var isDestructive: Bool
}

enum MenuCommands {
    struct SidebarConversationEntry: Hashable, Sendable {
        var id: String
        var isFavorite: Bool
        var creation: Date

        init(id: String, isFavorite: Bool, creation: Date) {
            self.id = id
            self.isFavorite = isFavorite
            self.creation = creation
        }
    }

    struct CommandState: Hashable, Sendable {
        var hasActiveConversation: Bool
        var conversationCount: Int
        var activeConversationIndex: Int?
        var isConversationEmpty: Bool
        var isConversationFavorite: Bool
        var isConversationRunning: Bool
        var isFailedMigrationReadOnly: Bool
        var hasRetryableMessage: Bool
        var modelSupportsTools: Bool
        var isToolsEnabled: Bool
        var hasModalPresentation: Bool
        var isEditingText: Bool
        var canCheckForUpdates: Bool
        var hasTemplates: Bool

        init(
            hasActiveConversation: Bool = false,
            conversationCount: Int = 0,
            activeConversationIndex: Int? = nil,
            isConversationEmpty: Bool = true,
            isConversationFavorite: Bool = false,
            isConversationRunning: Bool = false,
            isFailedMigrationReadOnly: Bool = false,
            hasRetryableMessage: Bool = false,
            modelSupportsTools: Bool = false,
            isToolsEnabled: Bool = false,
            hasModalPresentation: Bool = false,
            isEditingText: Bool = false,
            canCheckForUpdates: Bool = false,
            hasTemplates: Bool = false,
        ) {
            self.hasActiveConversation = hasActiveConversation
            self.conversationCount = conversationCount
            self.activeConversationIndex = activeConversationIndex
            self.isConversationEmpty = isConversationEmpty
            self.isConversationFavorite = isConversationFavorite
            self.isConversationRunning = isConversationRunning
            self.isFailedMigrationReadOnly = isFailedMigrationReadOnly
            self.hasRetryableMessage = hasRetryableMessage
            self.modelSupportsTools = modelSupportsTools
            self.isToolsEnabled = isToolsEnabled
            self.hasModalPresentation = hasModalPresentation
            self.isEditingText = isEditingText
            self.canCheckForUpdates = canCheckForUpdates
            self.hasTemplates = hasTemplates
        }
    }

    struct CommandValidation: Hashable, Sendable {
        var isEnabled: Bool
        var titleOverride: String?
        var state: UIMenuElement.State?

        init(
            isEnabled: Bool,
            titleOverride: String? = nil,
            state: UIMenuElement.State? = nil,
        ) {
            self.isEnabled = isEnabled
            self.titleOverride = titleOverride
            self.state = state
        }
    }

    static var allSpecs: [MenuCommandSpec] {
        MenuCatalogue.all.compactMap { def in
            guard let shortcut = def.shortcut else { return nil }
            return MenuCommandSpec(
                action: def.id,
                title: def.title,
                symbol: def.symbol,
                shortcut: shortcut,
                isDestructive: def.isDestructive,
            )
        }
    }

    static func spec(for action: MenuActionID) -> MenuCommandSpec? {
        allSpecs.first { $0.action == action }
    }

    static func uiKeyInput(for shortcut: MenuShortcut) -> String {
        switch shortcut.input {
        case "UIKeyInputUpArrow":
            UIKeyCommand.inputUpArrow
        case "UIKeyInputDownArrow":
            UIKeyCommand.inputDownArrow
        case "UIKeyInputLeftArrow":
            UIKeyCommand.inputLeftArrow
        case "UIKeyInputRightArrow":
            UIKeyCommand.inputRightArrow
        case "UIKeyInputEscape":
            UIKeyCommand.inputEscape
        default:
            shortcut.input
        }
    }

    /// Single-source sidebar ordering: favorites first, then remaining conversations grouped by
    /// calendar day descending while preserving each group's relative order.
    static func sidebarOrderedIdentifiers(
        _ entries: some Sequence<SidebarConversationEntry>,
        calendar: Calendar = .current,
    ) -> [String] {
        let items = Array(entries)
        let favorites = items.filter(\.isFavorite).map(\.id)
        let regular = items.filter { !$0.isFavorite }
        let byDay = Dictionary(grouping: regular) { calendar.startOfDay(for: $0.creation) }
        let orderedRegular = byDay.keys.sorted(by: >).flatMap { day in
            (byDay[day] ?? []).map(\.id)
        }
        return favorites + orderedRegular
    }

    static func sidebarOrderedIdentifiers(
        _ conversations: some Collection<Conversation>,
        calendar: Calendar = .current,
    ) -> [Conversation.ID] {
        sidebarOrderedIdentifiers(
            conversations.map {
                SidebarConversationEntry(id: $0.id, isFavorite: $0.isFavorite, creation: $0.creation)
            },
            calendar: calendar,
        )
    }

    static func adjacentConversationIdentifier(
        from currentID: Conversation.ID,
        offset: Int,
        in orderedIDs: [Conversation.ID],
    ) -> Conversation.ID? {
        guard let index = orderedIDs.firstIndex(of: currentID),
              orderedIDs.indices.contains(index + offset)
        else { return nil }
        return orderedIDs[index + offset]
    }

    static func nextConversationIdentifier(
        afterDeleting deletedID: Conversation.ID,
        in orderedIDs: [Conversation.ID],
    ) -> Conversation.ID? {
        guard let index = orderedIDs.firstIndex(of: deletedID) else {
            return orderedIDs.first { $0 != deletedID }
        }
        if index + 1 < orderedIDs.count {
            return orderedIDs[index + 1]
        }
        if index > 0 {
            return orderedIDs[index - 1]
        }
        return nil
    }

    /// Yields shortcuts when a modal presentation covers the window, or when bare/text-yielding keys
    /// would interfere with text entry and CJK IME candidate selection.
    static func shouldYieldShortcut(
        _ shortcut: MenuShortcut,
        isEditingText: Bool,
        hasModalPresentation: Bool,
    ) -> Bool {
        if hasModalPresentation {
            return true
        }
        if isEditingText, shortcut.yieldsWhenEditingText || shortcut.modifiers.isEmpty {
            return true
        }
        return false
    }

    @MainActor
    static func isTextInputResponder(_ responder: UIResponder?) -> Bool {
        guard let responder else { return false }
        if responder is UITextField || responder is UITextView {
            return true
        }
        if responder is any UITextInput {
            return true
        }
        let className = NSStringFromClass(type(of: responder))
        return className.contains("TextView") || className.contains("Runestone")
    }

    @MainActor
    static func firstResponder(in view: UIView?) -> UIResponder? {
        guard let view else { return nil }
        if view.isFirstResponder {
            return view
        }
        for subview in view.subviews {
            if let found = firstResponder(in: subview) {
                return found
            }
        }
        return nil
    }

    @MainActor
    static func isEditingText(in window: UIWindow?) -> Bool {
        isTextInputResponder(firstResponder(in: window))
    }

    // MARK: - Main Menu Construction

    @MainActor
    static func buildMainMenu(
        with builder: UIMenuBuilder,
        target: AnyObject? = nil,
        templates: [MenuChoice]? = nil,
        capturePresets: [MenuChoice]? = nil,
        canCheckForUpdates: Bool? = nil,
        isMacCatalyst: Bool? = nil,
    ) {
        buildMainMenu(
            into: UIMenuBuilderAdapter(builder: builder),
            target: target,
            templates: templates,
            capturePresets: capturePresets,
            canCheckForUpdates: canCheckForUpdates,
            isMacCatalyst: isMacCatalyst,
        )
    }

    @MainActor
    static func buildMainMenu(
        into builder: any MenuBarBuilder,
        target _: AnyObject? = nil,
        templates: [MenuChoice]? = nil,
        capturePresets: [MenuChoice]? = nil,
        canCheckForUpdates: Bool? = nil,
        isMacCatalyst: Bool? = nil,
    ) {
        let resolvedTemplates = templates ?? MenuFacts.forChatTemplates().templates
        let resolvedPresets = capturePresets ?? MenuFacts.defaultCapturePresets
        let allowUpdates = canCheckForUpdates ?? UpdateManager.shared.canCheckForUpdates
        let catalyst: Bool
        if let isMacCatalyst {
            catalyst = isMacCatalyst
        } else {
            #if targetEnvironment(macCatalyst)
                catalyst = true
            #else
                catalyst = false
            #endif
        }

        // UIKit drops a whole section of ours if the system has one of its shortcuts.
        // File > Duplicate has ⇧⌘S and Format > Show Fonts ⌘T, and neither menu does anything here.
        builder.remove(menu: .document)
        builder.remove(menu: .format)

        // File menu: creation, active conversation export/duplicate, and destructive delete.
        let fileConversationSection = inlineMenu(children: [
            makeKeyCommand(for: .duplicateConversation, action: #selector(AppDelegate.duplicateConversationFromMenu(_:))),
            makeKeyCommand(for: .exportConversationMarkdown, action: #selector(AppDelegate.exportConversationMarkdownFromMenu(_:))),
            makeCommand(for: .exportConversationPlainText, action: #selector(AppDelegate.exportConversationPlainTextFromMenu(_:))),
            makeCommand(for: .exportConversationFile, action: #selector(AppDelegate.exportConversationFileFromMenu(_:))),
            UIMenu(
                title: MenuCatalogue.definition(for: .saveConversationImage).title,
                children: buildCapturePresetElements(presets: resolvedPresets),
            ),
        ])
        builder.insertChild(fileConversationSection, atStartOfMenu: .file)

        let fileCreateSection = inlineMenu(children: [
            makeKeyCommand(for: .newChat, action: #selector(AppDelegate.requestNewChatFromMenu(_:))),
            UIMenu(
                title: MenuCatalogue.definition(for: .newChatWithTemplate).title,
                children: buildTemplateMenuElements(templates: resolvedTemplates),
            ),
        ])
        builder.insertChild(fileCreateSection, atStartOfMenu: .file)

        let deleteCommand = makeKeyCommand(for: .deleteConversation, action: #selector(AppDelegate.deleteConversationFromMenu(_:)))
        deleteCommand.attributes = .destructive
        builder.insertChild(inlineMenu(children: [deleteCommand]), atEndOfMenu: .file)

        // Application menu siblings after Preferences (last inserted sits first).
        if allowUpdates {
            builder.insertSibling(
                inlineMenu(children: [
                    makeKeyCommand(for: .checkForUpdates, action: #selector(AppDelegate.checkForUpdatesFromMenu(_:))),
                ]),
                afterMenu: .preferences,
            )
        }
        builder.insertSibling(
            inlineMenu(children: [
                makeKeyCommand(for: .openSettings, action: #selector(AppDelegate.openSettingsFromMenu(_:))),
            ]),
            afterMenu: .preferences,
        )

        if catalyst {
            // Both keep the system identifier: without a `.quit` menu, UIKit adds an empty one below ours.
            builder.replace(
                menu: .close,
                with: inlineMenu(identifier: .close, children: [
                    makeKeyCommand(for: .closeWindow, action: #selector(AppDelegate.requestWindowCloseFromMenu(_:))),
                ]),
            )
            builder.replace(
                menu: .quit,
                with: inlineMenu(identifier: .quit, children: [
                    makeKeyCommand(for: .exitApp, action: #selector(AppDelegate.requestAppExitFromMenu(_:))),
                ]),
            )
        }

        // Edit menu: search & focus at top, active conversation & generation commands below standard Edit items.
        let editSearchAndFocusSection = inlineMenu(children: [
            makeKeyCommand(for: .searchConversations, action: #selector(AppDelegate.searchConversationsFromMenu(_:))),
            makeKeyCommand(for: .focusInput, action: #selector(AppDelegate.focusInputFromMenu(_:))),
        ])
        builder.insertChild(editSearchAndFocusSection, atStartOfMenu: .edit)

        let editConversationSection = inlineMenu(
            title: String(localized: "Conversation"),
            children: [
                makeKeyCommand(for: .favoriteConversation, action: #selector(AppDelegate.toggleFavoriteConversationFromMenu(_:))),
                makeKeyCommand(for: .renameConversation, action: #selector(AppDelegate.renameConversationFromMenu(_:))),
                makeCommand(for: .compressConversation, action: #selector(AppDelegate.compressConversationFromMenu(_:))),
            ],
        )
        builder.insertChild(editConversationSection, atEndOfMenu: .edit)

        let editGenerationSection = inlineMenu(children: [
            makeKeyCommand(for: .retryMessage, action: #selector(AppDelegate.retryLatestMessageFromMenu(_:))),
            makeKeyCommand(for: .terminateConversation, action: #selector(AppDelegate.terminateConversationFromMenu(_:))),
            makeKeyCommand(for: .toggleTools, action: #selector(AppDelegate.toggleToolsFromMenu(_:))),
        ])
        builder.insertChild(editGenerationSection, atEndOfMenu: .edit)

        // View menu: conversation navigation and sidebar toggle.
        let viewSection = inlineMenu(children: [
            makeKeyCommand(for: .previousConversation, action: #selector(AppDelegate.selectPreviousConversationFromMenu(_:))),
            makeKeyCommand(for: .nextConversation, action: #selector(AppDelegate.selectNextConversationFromMenu(_:))),
            makeKeyCommand(for: .toggleSidebar, action: #selector(AppDelegate.toggleSidebarFromMenu(_:))),
        ])
        builder.insertChild(viewSection, atStartOfMenu: .view)
    }

    @MainActor
    static func buildTemplateMenuElements(templates: [MenuChoice]) -> [UIMenuElement] {
        guard !templates.isEmpty else {
            return [UIAction(title: String(localized: "No Chat Templates"), attributes: .disabled) { _ in }]
        }
        return templates.enumerated().map { index, choice in
            if index < 9 {
                return UIKeyCommand(
                    title: choice.title,
                    action: #selector(AppDelegate.requestNewChatWithTemplateFromMenu(_:)),
                    input: String(index + 1),
                    modifierFlags: [.command, .alternate],
                    propertyList: choice.id,
                )
            }
            return UICommand(
                title: choice.title,
                action: #selector(AppDelegate.requestNewChatWithTemplateFromMenu(_:)),
                propertyList: choice.id,
            )
        }
    }

    @MainActor
    static func buildCapturePresetElements(presets: [MenuChoice]) -> [UIMenuElement] {
        let effective = presets.isEmpty ? MenuFacts.defaultCapturePresets : presets
        return effective.map { preset in
            UICommand(
                title: preset.title,
                action: #selector(AppDelegate.saveConversationImageFromMenu(_:)),
                propertyList: preset.id,
            )
        }
    }

    // MARK: - Validation

    @MainActor
    static func actionID(for selector: Selector) -> MenuActionID? {
        switch selector {
        case #selector(AppDelegate.requestNewChatFromMenu(_:)):
            .newChat
        case #selector(AppDelegate.requestNewChatWithTemplateFromMenu(_:)):
            .newChatWithTemplate
        case #selector(AppDelegate.duplicateConversationFromMenu(_:)):
            .duplicateConversation
        case #selector(AppDelegate.exportConversationMarkdownFromMenu(_:)):
            .exportConversationMarkdown
        case #selector(AppDelegate.exportConversationPlainTextFromMenu(_:)):
            .exportConversationPlainText
        case #selector(AppDelegate.exportConversationFileFromMenu(_:)):
            .exportConversationFile
        case #selector(AppDelegate.saveConversationImageFromMenu(_:)):
            .saveConversationImage
        case #selector(AppDelegate.deleteConversationFromMenu(_:)):
            .deleteConversation
        case #selector(AppDelegate.searchConversationsFromMenu(_:)):
            .searchConversations
        case #selector(AppDelegate.focusInputFromMenu(_:)):
            .focusInput
        case #selector(AppDelegate.toggleFavoriteConversationFromMenu(_:)):
            .favoriteConversation
        case #selector(AppDelegate.renameConversationFromMenu(_:)):
            .renameConversation
        case #selector(AppDelegate.compressConversationFromMenu(_:)):
            .compressConversation
        case #selector(AppDelegate.retryLatestMessageFromMenu(_:)):
            .retryMessage
        case #selector(AppDelegate.terminateConversationFromMenu(_:)):
            .terminateConversation
        case #selector(AppDelegate.toggleToolsFromMenu(_:)):
            .toggleTools
        case #selector(AppDelegate.selectPreviousConversationFromMenu(_:)):
            .previousConversation
        case #selector(AppDelegate.selectNextConversationFromMenu(_:)):
            .nextConversation
        case #selector(AppDelegate.toggleSidebarFromMenu(_:)):
            .toggleSidebar
        case #selector(AppDelegate.openSettingsFromMenu(_:)):
            .openSettings
        case #selector(AppDelegate.checkForUpdatesFromMenu(_:)):
            .checkForUpdates
        case #selector(AppDelegate.requestWindowCloseFromMenu(_:)):
            .closeWindow
        case #selector(AppDelegate.requestAppExitFromMenu(_:)):
            .exitApp
        default:
            nil
        }
    }

    static func validate(
        action: MenuActionID,
        state: CommandState,
        shortcutOverride: MenuShortcut? = nil,
    ) -> CommandValidation {
        if action == .closeWindow || action == .exitApp {
            return CommandValidation(isEnabled: true)
        }

        let favoriteTitle: String? = (action == .favoriteConversation || action == .unfavoriteConversation)
            ? MenuCatalogue.definition(for: state.isConversationFavorite ? .unfavoriteConversation : .favoriteConversation).title
            : nil
        let toolsState: UIMenuElement.State? = action == .toggleTools
            ? (state.isToolsEnabled ? .on : .off)
            : nil

        let shortcut = shortcutOverride ?? MenuCatalogue.definition(for: action).shortcut
        if let shortcut, shouldYieldShortcut(
            shortcut,
            isEditingText: state.isEditingText,
            hasModalPresentation: state.hasModalPresentation,
        ) {
            return CommandValidation(isEnabled: false, titleOverride: favoriteTitle, state: toolsState)
        }
        if state.hasModalPresentation {
            return CommandValidation(isEnabled: false, titleOverride: favoriteTitle, state: toolsState)
        }

        switch action {
        case .newChat:
            return CommandValidation(isEnabled: true)
        case .newChatWithTemplate:
            return CommandValidation(isEnabled: state.hasTemplates)
        case .duplicateConversation, .exportConversationFile:
            return CommandValidation(
                isEnabled: state.hasActiveConversation && !state.isConversationEmpty && !state.isFailedMigrationReadOnly,
            )
        case .exportConversationMarkdown, .exportConversationPlainText, .saveConversationImage:
            return CommandValidation(isEnabled: state.hasActiveConversation && !state.isConversationEmpty)
        case .deleteConversation:
            return CommandValidation(isEnabled: state.hasActiveConversation)
        case .searchConversations:
            return CommandValidation(isEnabled: true)
        case .focusInput:
            return CommandValidation(isEnabled: state.hasActiveConversation && !state.isFailedMigrationReadOnly)
        case .favoriteConversation, .unfavoriteConversation:
            return CommandValidation(
                isEnabled: state.hasActiveConversation && !state.isFailedMigrationReadOnly,
                titleOverride: favoriteTitle,
            )
        case .renameConversation:
            return CommandValidation(isEnabled: state.hasActiveConversation && !state.isFailedMigrationReadOnly)
        case .compressConversation:
            return CommandValidation(
                isEnabled: state.hasActiveConversation && !state.isConversationEmpty && !state.isFailedMigrationReadOnly,
            )
        case .retryMessage:
            return CommandValidation(
                isEnabled: state.hasActiveConversation
                    && !state.isFailedMigrationReadOnly
                    && !state.isConversationRunning
                    && state.hasRetryableMessage,
            )
        case .terminateConversation:
            return CommandValidation(isEnabled: state.hasActiveConversation && state.isConversationRunning)
        case .toggleTools:
            return CommandValidation(
                isEnabled: state.hasActiveConversation && !state.isFailedMigrationReadOnly && state.modelSupportsTools,
                state: toolsState,
            )
        case .previousConversation:
            let hasPrevious = state.activeConversationIndex.map { $0 > 0 } ?? false
            return CommandValidation(isEnabled: state.hasActiveConversation && hasPrevious)
        case .nextConversation:
            let hasNext = state.activeConversationIndex.map { $0 + 1 < state.conversationCount } ?? false
            return CommandValidation(isEnabled: state.hasActiveConversation && hasNext)
        case .toggleSidebar:
            return CommandValidation(isEnabled: true)
        case .openSettings:
            return CommandValidation(isEnabled: true)
        case .checkForUpdates:
            return CommandValidation(isEnabled: state.canCheckForUpdates)
        default:
            return CommandValidation(isEnabled: false)
        }
    }

    @MainActor
    static func applyValidation(
        to command: UICommand,
        action: MenuActionID,
        state: CommandState,
    ) {
        var shortcutOverride: MenuShortcut?
        if let keyCommand = command as? UIKeyCommand, let input = keyCommand.input {
            let modifiers = MenuKeyModifiers(uiKeyModifierFlags: keyCommand.modifierFlags)
            let catalogueYields = MenuCatalogue.definition(for: action).shortcut?.yieldsWhenEditingText ?? false
            shortcutOverride = MenuShortcut(
                input: input,
                modifiers: modifiers,
                yieldsWhenEditingText: modifiers.isEmpty || catalogueYields,
            )
        }
        let validation = validate(action: action, state: state, shortcutOverride: shortcutOverride)
        if let title = validation.titleOverride {
            command.title = title
        }
        if let menuState = validation.state {
            command.state = menuState
        }
        if validation.isEnabled {
            command.attributes.remove(.disabled)
        } else {
            command.attributes.insert(.disabled)
        }
    }

    // MARK: - Private Builders

    @MainActor
    private static func inlineMenu(title: String = "", identifier: UIMenu.Identifier? = nil, children: [UIMenuElement]) -> UIMenu {
        UIMenu(title: title, identifier: identifier, options: .displayInline, children: children)
    }

    @MainActor
    private static func makeKeyCommand(for actionID: MenuActionID, action: Selector) -> UIKeyCommand {
        let def = MenuCatalogue.definition(for: actionID)
        let shortcut = def.shortcut ?? MenuShortcut(input: "", modifiers: [])
        return UIKeyCommand(
            title: def.title,
            action: action,
            input: uiKeyInput(for: shortcut),
            modifierFlags: shortcut.modifiers.uiKeyModifierFlags,
        )
    }

    @MainActor
    private static func makeCommand(for actionID: MenuActionID, action: Selector) -> UICommand {
        let def = MenuCatalogue.definition(for: actionID)
        return UICommand(title: def.title, action: action)
    }
}

/// Observes chat template catalog changes and triggers `UIMenuSystem.main.setNeedsRebuild()`
/// so Mac menu bar template shortcuts stay synchronized without restarting the app.
@MainActor
final class MenuCommandsRebuildObserver {
    private var cancellable: AnyCancellable?

    init<P: Publisher>(
        publisher: P,
        onRebuild: @escaping @MainActor () -> Void = {
            UIMenuSystem.main.setNeedsRebuild()
        },
    ) where P.Failure == Never {
        cancellable = publisher.sink { _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    onRebuild()
                }
            } else {
                Task { @MainActor in
                    onRebuild()
                }
            }
        }
    }

    convenience init(
        onRebuild: @escaping @MainActor () -> Void = {
            UIMenuSystem.main.setNeedsRebuild()
        },
    ) {
        self.init(
            publisher: ChatTemplateManager.shared.$templates.dropFirst(),
            onRebuild: onRebuild,
        )
    }

    func invalidate() {
        cancellable?.cancel()
        cancellable = nil
    }
}
