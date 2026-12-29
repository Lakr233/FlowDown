import AlertController
import Combine
@preconcurrency @testable import FlowDown
import Foundation
import OrderedCollections
import RunestoneEditor
import Storage
import Testing
import UIKit

@MainActor
private final class RecordingMenuBuilder: MenuBarBuilder {
    var childrenByMenu: [UIMenu.Identifier: [UIMenu]] = [:]
    var siblingsAfterMenu: [UIMenu.Identifier: [UIMenu]] = [:]
    var replacedMenus: [UIMenu.Identifier: UIMenu] = [:]
    var removedMenus: Set<UIMenu.Identifier> = []

    func remove(menu removedIdentifier: UIMenu.Identifier) {
        removedMenus.insert(removedIdentifier)
    }

    func replace(menu replacedIdentifier: UIMenu.Identifier, with replacementMenu: UIMenu) {
        replacedMenus[replacedIdentifier] = replacementMenu
    }

    func insertSibling(_ siblingMenu: UIMenu, afterMenu siblingIdentifier: UIMenu.Identifier) {
        siblingsAfterMenu[siblingIdentifier, default: []].insert(siblingMenu, at: 0)
    }

    func insertChild(_ childMenu: UIMenu, atStartOfMenu parentIdentifier: UIMenu.Identifier) {
        childrenByMenu[parentIdentifier, default: []].insert(childMenu, at: 0)
    }

    func insertChild(_ childMenu: UIMenu, atEndOfMenu parentIdentifier: UIMenu.Identifier) {
        childrenByMenu[parentIdentifier, default: []].append(childMenu)
    }
}

@Suite(.serialized)
@MainActor
struct MenuStage5CommandsAndDuoTests {
    // MARK: - Helpers

    private func collectElements(from menus: [UIMenu]) -> [UIMenuElement] {
        menus.flatMap { collectElements(from: $0) }
    }

    private func collectElements(from element: UIMenuElement) -> [UIMenuElement] {
        if let menu = element as? UIMenu {
            return menu.children.flatMap(collectElements(from:))
        }
        return [element]
    }

    private func collectCommands(from menus: [UIMenu]) -> [UICommand] {
        collectElements(from: menus).compactMap { $0 as? UICommand }
    }

    private func collectSubmenus(from menus: [UIMenu]) -> [UIMenu] {
        var found: [UIMenu] = []
        func visit(_ element: UIMenuElement) {
            guard let menu = element as? UIMenu else { return }
            if !menu.options.contains(.displayInline) {
                found.append(menu)
            }
            for child in menu.children {
                visit(child)
            }
        }
        menus.forEach(visit)
        return found
    }

    private func maxNonInlineDepth(in elements: [UIMenuElement]) -> Int {
        var deepest = 0
        for element in elements {
            guard let menu = element as? UIMenu else { continue }
            let depth = (menu.options.contains(.displayInline) ? 0 : 1) + maxNonInlineDepth(in: menu.children)
            if depth > deepest {
                deepest = depth
            }
        }
        return deepest
    }

    private func makeTestConversation(
        title: String,
        creation: Date? = nil,
        isFavorite: Bool = false,
        withMessage: Bool = false,
    ) -> Conversation {
        let conv = ConversationManager.shared.createNewConversation {
            $0.update(\.title, to: title)
            if let creation { $0.update(\.creation, to: creation) }
            $0.update(\.isFavorite, to: isFavorite)
            $0.update(\.shouldAutoRename, to: false)
        }
        if withMessage {
            let session = ConversationSessionManager.shared.session(for: conv.id)
            session.appendNewMessage(role: .user) {
                $0.update(\.document, to: "Stage 5 test prompt for \(title)")
            }
            session.save()
        }
        return ConversationManager.shared.conversation(identifier: conv.id) ?? conv
    }

    private func assertDuoBarItem(
        _ item: UIBarButtonItem?,
        expectedPriority: DuoBarPriority,
        expectedSymbol: String? = nil,
        requireTitle: Bool = true,
    ) throws {
        let resolved = try #require(item)
        if requireTitle {
            #expect(resolved.title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
        }
        #expect(resolved.accessibilityLabel?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
        #expect(resolved.duoPriority == expectedPriority)
        if let expectedSymbol {
            // Which symbol it is, not its color: the check mark is white where system glass fills it with the accent color.
            let uncolored: (UIImage?) -> UIImage? = { $0?.withTintColor(.black, renderingMode: .alwaysOriginal) }
            #expect(uncolored(resolved.image) == uncolored(UIImage(systemName: expectedSymbol)))
        }
        #if FLOWDOWN_HAS_RESERVED_REGIONS && !targetEnvironment(macCatalyst)
            if #available(iOS 27.1, *) {
                switch expectedPriority {
                case .high:
                    #expect(resolved.visibilityPriority == .high)
                case .standard:
                    #expect(resolved.visibilityPriority == .standard)
                case .low:
                    #expect(resolved.visibilityPriority == .low)
                }
            }
        #endif
    }

    // MARK: - 1. Main Menu Builder Structure, Templates, and Rebuild Observer

    @Test
    func mainMenuBuilderStructureDynamicTemplatesAndRebuildObserver() throws {
        let builder = RecordingMenuBuilder()
        let elevenTemplates = (1 ... 11).map { index in
            MenuChoice(id: "tpl-\(index)", title: "Template \(index)", symbol: "doc.text")
        }

        MenuCommands.buildMainMenu(
            into: builder,
            templates: elevenTemplates,
            capturePresets: MenuFacts.defaultCapturePresets,
            canCheckForUpdates: true,
            isMacCatalyst: true,
        )

        // File menu: New Chat, New Chat with Template (11 items, first 9 Cmd+Opt+1..9),
        // Duplicate, Export Markdown, Export Plain Text, Export Conversation File, Save Image presets, Delete Conversation.
        let fileMenus = try #require(builder.childrenByMenu[.file])
        #expect(maxNonInlineDepth(in: fileMenus) <= 1)

        let fileCommands = collectCommands(from: fileMenus)
        let newChat = try #require(fileCommands.first { $0.action == #selector(AppDelegate.requestNewChatFromMenu(_:)) } as? UIKeyCommand)
        #expect(newChat.input == "n" && newChat.modifierFlags == .command)

        let duplicate = try #require(fileCommands.first { $0.action == #selector(AppDelegate.duplicateConversationFromMenu(_:)) } as? UIKeyCommand)
        #expect(duplicate.input == "d" && duplicate.modifierFlags == .command)

        let exportMD = try #require(fileCommands.first { $0.action == #selector(AppDelegate.exportConversationMarkdownFromMenu(_:)) } as? UIKeyCommand)
        #expect(exportMD.input == "e" && exportMD.modifierFlags == [.command, .shift])

        #expect(fileCommands.contains { $0.action == #selector(AppDelegate.exportConversationPlainTextFromMenu(_:)) })
        #expect(fileCommands.contains { $0.action == #selector(AppDelegate.exportConversationFileFromMenu(_:)) })

        let deleteCmd = try #require(fileCommands.first { $0.action == #selector(AppDelegate.deleteConversationFromMenu(_:)) } as? UIKeyCommand)
        #expect(deleteCmd.input == "\u{8}" && deleteCmd.modifierFlags == [.command, .shift])
        #expect(deleteCmd.attributes.contains(.destructive))

        let fileSubmenus = collectSubmenus(from: fileMenus)
        let templateSubmenu = try #require(fileSubmenus.first { $0.title == MenuCatalogue.definition(for: .newChatWithTemplate).title })
        #expect(templateSubmenu.children.count == 11)
        for idx in 0 ..< 9 {
            let keyCmd = try #require(templateSubmenu.children[idx] as? UIKeyCommand)
            #expect(keyCmd.title == "Template \(idx + 1)")
            #expect(keyCmd.input == String(idx + 1))
            #expect(keyCmd.modifierFlags == [.command, .alternate])
            #expect(keyCmd.propertyList as? String == "tpl-\(idx + 1)")
        }
        for idx in 9 ..< 11 {
            let plainCmd = try #require(templateSubmenu.children[idx] as? UICommand)
            #expect(!(plainCmd is UIKeyCommand))
            #expect(plainCmd.title == "Template \(idx + 1)")
            #expect(plainCmd.propertyList as? String == "tpl-\(idx + 1)")
        }

        let saveImageSubmenu = try #require(fileSubmenus.first { $0.title == MenuCatalogue.definition(for: .saveConversationImage).title })
        #expect(saveImageSubmenu.children.count == MenuFacts.defaultCapturePresets.count)
        let presetIDs = saveImageSubmenu.children.compactMap { ($0 as? UICommand)?.propertyList as? String }
        #expect(presetIDs == MenuFacts.defaultCapturePresets.map(\.id))

        // Edit menu: Search, Focus Input, Favorite, Rename, Compress, Retry, Terminate, Toggle Tools.
        let editMenus = try #require(builder.childrenByMenu[.edit])
        #expect(maxNonInlineDepth(in: editMenus) == 0)
        let editCommands = collectCommands(from: editMenus)
        let expectedEditSelectors: [(Selector, String?, UIKeyModifierFlags?)] = [
            (#selector(AppDelegate.searchConversationsFromMenu(_:)), "f", [.command, .shift]),
            (#selector(AppDelegate.focusInputFromMenu(_:)), "l", [.command]),
            (#selector(AppDelegate.toggleFavoriteConversationFromMenu(_:)), "s", [.command, .shift]),
            (#selector(AppDelegate.renameConversationFromMenu(_:)), "r", [.command, .shift]),
            (#selector(AppDelegate.compressConversationFromMenu(_:)), nil, nil),
            (#selector(AppDelegate.retryLatestMessageFromMenu(_:)), "r", [.command]),
            (#selector(AppDelegate.terminateConversationFromMenu(_:)), ".", [.command]),
            (#selector(AppDelegate.toggleToolsFromMenu(_:)), "t", [.command]),
        ]
        for (selector, input, modifiers) in expectedEditSelectors {
            let cmd = try #require(editCommands.first { $0.action == selector })
            if let input, let modifiers {
                let keyCmd = try #require(cmd as? UIKeyCommand)
                #expect(keyCmd.input == input && keyCmd.modifierFlags == modifiers)
            }
        }

        // View menu: Previous Conversation, Next Conversation, Toggle Sidebar.
        let viewMenus = try #require(builder.childrenByMenu[.view])
        let viewCommands = collectCommands(from: viewMenus)
        let prevCmd = try #require(viewCommands.first { $0.action == #selector(AppDelegate.selectPreviousConversationFromMenu(_:)) } as? UIKeyCommand)
        #expect(prevCmd.input == UIKeyCommand.inputUpArrow && prevCmd.modifierFlags == [.command, .alternate])
        let nextCmd = try #require(viewCommands.first { $0.action == #selector(AppDelegate.selectNextConversationFromMenu(_:)) } as? UIKeyCommand)
        #expect(nextCmd.input == UIKeyCommand.inputDownArrow && nextCmd.modifierFlags == [.command, .alternate])
        let sidebarCmd = try #require(viewCommands.first { $0.action == #selector(AppDelegate.toggleSidebarFromMenu(_:)) } as? UIKeyCommand)
        #expect(sidebarCmd.input == "/" && sidebarCmd.modifierFlags == [.control, .shift])

        // Application menu: Settings... directly after Preferences, followed by Check for Updates..., plus Catalyst Close & Exit.
        let prefSiblings = try #require(builder.siblingsAfterMenu[.preferences])
        let appCommands = collectCommands(from: prefSiblings)
        #expect(appCommands.map(\.action) == [
            #selector(AppDelegate.openSettingsFromMenu(_:)),
            #selector(AppDelegate.checkForUpdatesFromMenu(_:)),
        ])
        let closeMenu = try #require(builder.replacedMenus[.close])
        let closeCmd = try #require(collectCommands(from: [closeMenu]).first as? UIKeyCommand)
        #expect(closeCmd.input == "w" && closeCmd.modifierFlags == .command)
        let quitMenu = try #require(builder.replacedMenus[.quit])
        let exitCmd = try #require(collectCommands(from: [quitMenu]).first as? UIKeyCommand)
        #expect(exitCmd.input == "q" && exitCmd.modifierFlags == .command)
        // A replaced system menu keeps its identifier, or macOS shows an empty row for the missing one.
        for (identifier, menu) in builder.replacedMenus {
            #expect(menu.identifier == identifier)
        }

        // Empty templates produce disabled "No Chat Templates" placeholder, and non-Catalyst omits Close/Exit replacement.
        let emptyBuilder = RecordingMenuBuilder()
        MenuCommands.buildMainMenu(
            into: emptyBuilder,
            templates: [],
            canCheckForUpdates: false,
            isMacCatalyst: false,
        )
        let emptyFileMenus = try #require(emptyBuilder.childrenByMenu[.file])
        let emptyFileSubmenus = collectSubmenus(from: emptyFileMenus)
        let emptyTemplateMenu = try #require(emptyFileSubmenus.first { $0.title == MenuCatalogue.definition(for: .newChatWithTemplate).title })
        let placeholder = try #require(emptyTemplateMenu.children.first as? UIAction)
        #expect(emptyTemplateMenu.children.count == 1)
        #expect(placeholder.title == String(localized: "No Chat Templates"))
        #expect(placeholder.attributes.contains(.disabled))
        #expect(emptyBuilder.replacedMenus[.close] == nil && emptyBuilder.replacedMenus[.quit] == nil)
        let nonUpdatePrefSiblings = try #require(emptyBuilder.siblingsAfterMenu[.preferences])
        let nonUpdateAppCommands = collectCommands(from: nonUpdatePrefSiblings)
        #expect(nonUpdateAppCommands.map(\.action) == [#selector(AppDelegate.openSettingsFromMenu(_:))])

        // Live rebuild observer triggers on ChatTemplateManager.shared.$templates mutations and stops on invalidate().
        let savedTemplates = ChatTemplateManager.shared.templates
        defer { ChatTemplateManager.shared.replaceTemplates(savedTemplates) }

        var rebuildCount = 0
        let observer = MenuCommandsRebuildObserver {
            rebuildCount += 1
        }
        let added = ChatTemplate(name: "Stage 5 Observer Template", prompt: "Observe rebuild.")
        ChatTemplateManager.shared.addTemplate(added)
        #expect(rebuildCount == 1)

        ChatTemplateManager.shared.remove(for: added.id)
        #expect(rebuildCount == 2)

        observer.invalidate()
        ChatTemplateManager.shared.replaceTemplates(savedTemplates)
        #expect(rebuildCount == 2)
    }

    /// The system's shortcuts in the menu bar of macOS 27.3. UIKit leaves out a whole section of ours if it repeats one, and
    /// the recording builder does not.
    private static let systemShortcuts: [UIMenu.Identifier: [String]] = [
        .application: ["⌘h", "⌥⌘h"],
        .quit: ["⌘q"],
        .file: ["⌘o"],
        .close: ["⌘w"],
        .document: ["⇧⌘s"],
        .edit: ["⌘z", "⇧⌘z", "⌘x", "⌘c", "⌘v", "⌥⇧⌘v", "⌘a", "⌘f", "⌥⌘f", "⌘g", "⇧⌘g", "⌘e", "⌘:", "⌘;"],
        .format: ["⌘t", "⌘b", "⌘i", "⌘u", "⌘+", "⌘-", "⇧⌘c", "⌥⌘c", "⌥⌘v", "⌘{", "⌘|", "⌘}"],
        .view: ["⌃⌘s", "⌃⌘f"],
        .window: ["⌘m"],
        .help: ["⌘?"],
    ]

    @Test
    func menuBarShortcutsAreNotTakenBySystem() {
        let builder = RecordingMenuBuilder()
        MenuCommands.buildMainMenu(
            into: builder,
            templates: (1 ... 9).map { MenuChoice(id: "\($0)", title: "Template \($0)", symbol: "doc.text") },
            canCheckForUpdates: true,
            isMacCatalyst: true,
        )
        let gone = builder.removedMenus.union(builder.replacedMenus.keys)
        var taken = Set(Self.systemShortcuts.filter { !gone.contains($0.key) }.values.joined())

        let menus = Array(builder.childrenByMenu.values.joined()) + builder.siblingsAfterMenu.values.joined() + builder.replacedMenus.values
        let commands = collectCommands(from: menus).compactMap { $0 as? UIKeyCommand }
        #expect(commands.count > 20)
        for command in commands {
            let modifiers = [(UIKeyModifierFlags.control, "⌃"), (.alternate, "⌥"), (.shift, "⇧"), (.command, "⌘")]
                .filter { command.modifierFlags.contains($0.0) }.map(\.1).joined()
            let shortcut = modifiers + (command.input ?? "").lowercased()
            #expect(taken.insert(shortcut).inserted, "\(shortcut) for \(command.title) is taken")
        }
    }

    // MARK: - 2. Sidebar Ordering Exact Parity

    @Test
    func sidebarOrderedIdentifiersMatchesConversationSelectionViewSnapshot() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        let savedGuide = ConversationManager.shouldShowGuideMessage
        ConversationManager.shouldShowGuideMessage = false
        defer { ConversationManager.shouldShowGuideMessage = savedGuide }

        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        let day3Morning = cal.date(byAdding: .hour, value: 9, to: today)!
        let day3Afternoon = cal.date(byAdding: .hour, value: 15, to: today)!
        let day2Morning = cal.date(byAdding: .day, value: -1, to: day3Morning)!
        let day2Afternoon = cal.date(byAdding: .day, value: -1, to: day3Afternoon)!
        let day1 = cal.date(byAdding: .day, value: -2, to: day3Morning)!

        let c1 = makeTestConversation(title: "S5 Day1", creation: day1, isFavorite: false)
        let c2 = makeTestConversation(title: "S5 Fav Old", creation: day1, isFavorite: true)
        let c3 = makeTestConversation(title: "S5 Day2 A", creation: day2Morning, isFavorite: false)
        let c4 = makeTestConversation(title: "S5 Day3 A", creation: day3Morning, isFavorite: false)
        let c5 = makeTestConversation(title: "S5 Fav New", creation: day3Afternoon, isFavorite: true)
        let c6 = makeTestConversation(title: "S5 Day2 B", creation: day2Afternoon, isFavorite: false)
        let c7 = makeTestConversation(title: "S5 Day3 B", creation: day3Afternoon, isFavorite: false)
        let created = [c1, c2, c3, c4, c5, c6, c7]
        defer {
            for conv in created {
                ConversationManager.shared.deleteConversation(identifier: conv.id)
            }
        }

        let selectionView = ConversationSelectionView()
        selectionView.frame = CGRect(x: 0, y: 0, width: 320, height: 600)
        selectionView.updateDataSource()
        selectionView.layoutIfNeeded()

        let allLive = ConversationManager.shared.conversations.value.values
        let expectedOrder = MenuCommands.sidebarOrderedIdentifiers(allLive)
        #expect(selectionView.dataSource.snapshot().itemIdentifiers == expectedOrder)

        // Favorites precede all regular conversations, and newer calendar days precede older calendar days.
        let favOldIdx = try #require(expectedOrder.firstIndex(of: c2.id))
        let favNewIdx = try #require(expectedOrder.firstIndex(of: c5.id))
        let day3AIdx = try #require(expectedOrder.firstIndex(of: c4.id))
        let day3BIdx = try #require(expectedOrder.firstIndex(of: c7.id))
        let day2AIdx = try #require(expectedOrder.firstIndex(of: c3.id))
        let day2BIdx = try #require(expectedOrder.firstIndex(of: c6.id))
        let day1Idx = try #require(expectedOrder.firstIndex(of: c1.id))

        #expect(max(favOldIdx, favNewIdx) < min(day3AIdx, day3BIdx))
        #expect(max(day3AIdx, day3BIdx) < min(day2AIdx, day2BIdx))
        #expect(max(day2AIdx, day2BIdx) < day1Idx)

        // Adjacent navigation and post-delete selection follow the exact same ordered list.
        #expect(MenuCommands.adjacentConversationIdentifier(from: c4.id, offset: 1, in: [c2.id, c4.id, c1.id]) == c1.id)
        #expect(MenuCommands.adjacentConversationIdentifier(from: c4.id, offset: -1, in: [c2.id, c4.id, c1.id]) == c2.id)
        #expect(MenuCommands.adjacentConversationIdentifier(from: c2.id, offset: -1, in: [c2.id, c4.id, c1.id]) == nil)
        #expect(MenuCommands.nextConversationIdentifier(afterDeleting: c4.id, in: [c2.id, c4.id, c1.id]) == c1.id)
        #expect(MenuCommands.nextConversationIdentifier(afterDeleting: c1.id, in: [c2.id, c4.id, c1.id]) == c4.id)
    }

    // MARK: - 3. Command Validation Matrix & Live Delete Confirmation Behavior

    @Test
    func commandValidationMatrixCoversNormalRunningEmptyReadOnlyModalAndTextYield() {
        // 3a. Normal non-empty conversation.
        let normal = MenuCommands.CommandState(
            hasActiveConversation: true,
            conversationCount: 3,
            activeConversationIndex: 1,
            isConversationEmpty: false,
            isConversationFavorite: false,
            isConversationRunning: false,
            isFailedMigrationReadOnly: false,
            hasRetryableMessage: true,
            modelSupportsTools: true,
            isToolsEnabled: true,
            hasModalPresentation: false,
            isEditingText: false,
            canCheckForUpdates: true,
            hasTemplates: true,
        )
        for action: MenuActionID in [
            .newChat, .newChatWithTemplate, .duplicateConversation,
            .exportConversationMarkdown, .exportConversationPlainText, .exportConversationFile, .saveConversationImage,
            .deleteConversation, .searchConversations, .focusInput,
            .favoriteConversation, .renameConversation, .compressConversation,
            .retryMessage, .toggleTools, .previousConversation, .nextConversation,
            .toggleSidebar, .openSettings, .checkForUpdates,
        ] {
            #expect(MenuCommands.validate(action: action, state: normal).isEnabled == true, "Expected \(action) enabled in normal state")
        }
        #expect(MenuCommands.validate(action: .terminateConversation, state: normal).isEnabled == false)
        #expect(MenuCommands.validate(action: .favoriteConversation, state: normal).titleOverride == String(localized: "Favorite"))
        #expect(MenuCommands.validate(action: .toggleTools, state: normal).state == .on)

        // Dynamic Unfavorite title when active conversation is favorited.
        var favorited = normal
        favorited.isConversationFavorite = true
        let favCommand = UIKeyCommand(title: String(localized: "Favorite"), action: #selector(AppDelegate.toggleFavoriteConversationFromMenu(_:)), input: "s", modifierFlags: [.command, .shift])
        MenuCommands.applyValidation(to: favCommand, action: .favoriteConversation, state: favorited)
        #expect(favCommand.title == String(localized: "Unfavorite"))
        #expect(!favCommand.attributes.contains(.disabled))

        // 3b. Running conversation enables Terminate and disables Retry.
        var running = normal
        running.isConversationRunning = true
        #expect(MenuCommands.validate(action: .terminateConversation, state: running).isEnabled == true)
        #expect(MenuCommands.validate(action: .retryMessage, state: running).isEnabled == false)

        // 3c. Empty conversation disables Duplicate, Export, Save Image, Compress, Retry; keeps Delete enabled.
        var empty = normal
        empty.isConversationEmpty = true
        empty.hasRetryableMessage = false
        for action: MenuActionID in [
            .duplicateConversation, .exportConversationMarkdown, .exportConversationPlainText, .exportConversationFile,
            .saveConversationImage, .compressConversation, .retryMessage,
        ] {
            #expect(MenuCommands.validate(action: action, state: empty).isEnabled == false, "Expected \(action) disabled when empty")
        }
        #expect(MenuCommands.validate(action: .deleteConversation, state: empty).isEnabled == true)

        // 3d. 6.0 failed-migration read-only disables mutating commands, preserves read-only Export & Delete.
        var readOnly = normal
        readOnly.isFailedMigrationReadOnly = true
        for action: MenuActionID in [
            .duplicateConversation, .exportConversationFile, .favoriteConversation, .renameConversation,
            .compressConversation, .retryMessage, .toggleTools, .focusInput,
        ] {
            #expect(MenuCommands.validate(action: action, state: readOnly).isEnabled == false, "Expected \(action) disabled in read-only fallback")
        }
        for action: MenuActionID in [
            .exportConversationMarkdown, .exportConversationPlainText,
            .saveConversationImage, .deleteConversation,
        ] {
            #expect(MenuCommands.validate(action: action, state: readOnly).isEnabled == true, "Expected \(action) enabled in read-only fallback")
        }

        // 3e. Model without tool support disables Toggle Tools.
        var noTools = normal
        noTools.modelSupportsTools = false
        noTools.isToolsEnabled = false
        let toolsValidation = MenuCommands.validate(action: .toggleTools, state: noTools)
        #expect(toolsValidation.isEnabled == false && toolsValidation.state == .off)

        // 3f. Modal presentation disables conversation/navigation/settings commands while preserving Close/Exit.
        var modal = normal
        modal.hasModalPresentation = true
        for action: MenuActionID in [
            .newChat, .newChatWithTemplate, .duplicateConversation,
            .exportConversationMarkdown, .exportConversationPlainText, .exportConversationFile, .saveConversationImage,
            .deleteConversation, .searchConversations, .focusInput,
            .favoriteConversation, .renameConversation, .compressConversation,
            .retryMessage, .terminateConversation, .toggleTools,
            .previousConversation, .nextConversation, .toggleSidebar,
            .openSettings, .checkForUpdates,
        ] {
            #expect(MenuCommands.validate(action: action, state: modal).isEnabled == false, "Expected \(action) disabled under modal")
        }
        #expect(MenuCommands.validate(action: .closeWindow, state: modal).isEnabled == true)
        #expect(MenuCommands.validate(action: .exitApp, state: modal).isEnabled == true)

        // 3g. Destructive attribute survives disabled/enabled validation toggles.
        let deleteCmd = UIKeyCommand(title: String(localized: "Delete Conversation"), action: #selector(AppDelegate.deleteConversationFromMenu(_:)), input: "\u{8}", modifierFlags: [.command, .shift])
        deleteCmd.attributes = .destructive
        MenuCommands.applyValidation(to: deleteCmd, action: .deleteConversation, state: modal)
        #expect(deleteCmd.attributes.contains(.disabled) && deleteCmd.attributes.contains(.destructive))
        MenuCommands.applyValidation(to: deleteCmd, action: .deleteConversation, state: normal)
        #expect(!deleteCmd.attributes.contains(.disabled) && deleteCmd.attributes.contains(.destructive))

        // 3h. Bare / text-yielding shortcut yields while editing text (preserving CJK IME candidate selection).
        var editing = normal
        editing.isEditingText = true
        let bareKey = UIKeyCommand(title: "Bare", action: #selector(AppDelegate.toggleSidebarFromMenu(_:)), input: " ", modifierFlags: [])
        MenuCommands.applyValidation(to: bareKey, action: .toggleSidebar, state: editing)
        #expect(bareKey.attributes.contains(.disabled))
        #expect(MenuCommands.isTextInputResponder(UITextField()) == true)
        #expect(MenuCommands.isTextInputResponder(UITextView()) == true)
        #expect(MenuCommands.isTextInputResponder(RunestoneEditorView.new()) == true)
        #expect(MenuCommands.isTextInputResponder(UIView()) == false)
    }

    @Test
    func deleteShortcutDeletesEmptyDirectlyAndConfirmsNonEmptyBeforeSelectingNext() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        let savedGuide = ConversationManager.shouldShowGuideMessage
        ConversationManager.shouldShowGuideMessage = false
        defer { ConversationManager.shouldShowGuideMessage = savedGuide }

        let now = Date()
        let convA = makeTestConversation(title: "S5 Delete Empty", creation: now, withMessage: false)
        let convB = makeTestConversation(title: "S5 Delete Filled", creation: now.addingTimeInterval(-60), withMessage: true)
        let convC = makeTestConversation(title: "S5 Delete Neighbor", creation: now.addingTimeInterval(-120), withMessage: true)
        defer {
            ConversationManager.shared.deleteConversation(identifier: convA.id)
            ConversationManager.shared.deleteConversation(identifier: convB.id)
            ConversationManager.shared.deleteConversation(identifier: convC.id)
        }

        let appDelegate = AppDelegate()

        try withWindow(size: CGSize(width: 420, height: 844), makeKey: true) { window, _ in
            let mainVC = MainController()
            mainVC.hasScheduledWelcome = true
            window.rootViewController = mainVC
            mainVC.view.frame = window.bounds
            mainVC.view.layoutIfNeeded()

            // 1. Empty conversation deletes directly with zero confirmation alert and selects next in sidebar order.
            ChatSelection.shared.select(convA.id)
            mainVC.load(convA.id)
            let orderBeforeEmptyDelete = MenuCommands.sidebarOrderedIdentifiers(ConversationManager.shared.conversations.value.values)
            let expectedAfterEmpty = MenuCommands.nextConversationIdentifier(afterDeleting: convA.id, in: orderBeforeEmptyDelete)

            var emptyConfirmationCount = 0
            let emptyHost = appDelegate.makeMenuCommandHost(for: mainVC)
            emptyHost.confirmationPresenter = { _, _ in
                emptyConfirmationCount += 1
                return true
            }
            appDelegate.performDeleteConversationFromMenu(in: mainVC, host: emptyHost)
            #expect(emptyConfirmationCount == 0)
            #expect(ConversationManager.shared.conversation(identifier: convA.id) == nil)
            #expect(ChatSelection.shared.latestSelection.identifier == expectedAfterEmpty)

            // 2. Non-empty conversation routes through real AlertViewController and does NOT delete until confirmed.
            ChatSelection.shared.select(convB.id)
            mainVC.load(convB.id)
            appDelegate.performDeleteConversationFromMenu(in: mainVC)
            #expect(mainVC.presentedViewController is AlertViewController)
            #expect(ConversationManager.shared.conversation(identifier: convB.id) != nil)
            mainVC.dismiss(animated: false)

            // 3. Confirming non-empty deletion removes convB and selects the next conversation via sidebarOrderedIdentifiers.
            let orderBeforeFilledDelete = MenuCommands.sidebarOrderedIdentifiers(ConversationManager.shared.conversations.value.values)
            let expectedAfterFilled = MenuCommands.nextConversationIdentifier(afterDeleting: convB.id, in: orderBeforeFilledDelete)
            var capturedConfirmation: MenuConfirmation?
            var capturedConfirmAction: (() -> Void)?
            let confirmHost = appDelegate.makeMenuCommandHost(for: mainVC)
            confirmHost.confirmationPresenter = { confirmation, onConfirm in
                capturedConfirmation = confirmation
                capturedConfirmAction = onConfirm
                return true
            }
            appDelegate.performDeleteConversationFromMenu(in: mainVC, host: confirmHost)
            #expect(capturedConfirmation != nil)
            #expect(capturedConfirmation?.message.contains("S5 Delete Filled") == true)
            #expect(ConversationManager.shared.conversation(identifier: convB.id) != nil)

            capturedConfirmAction?()
            #expect(ConversationManager.shared.conversation(identifier: convB.id) == nil)
            #expect(ChatSelection.shared.latestSelection.identifier == expectedAfterFilled)
        }
    }

    // MARK: - 4. iPhone Duo visibilityPriority & Accessibility Label Audit

    @Test
    func duoBarButtonItemsAcrossControllersCarryTitlesLabelsAndExpectedPriorities() throws {
        // ModelController
        let modelController = SettingController.SettingContent.ModelController()
        modelController.loadViewIfNeeded()
        try assertDuoBarItem(modelController.addItem, expectedPriority: .high, expectedSymbol: "plus")
        try assertDuoBarItem(modelController.filterBarItem, expectedPriority: .low, expectedSymbol: "line.3.horizontal.decrease")

        // CloudModelEditorController
        let cloudEditor = CloudModelEditorController(identifier: "duo-audit-cloud")
        cloudEditor.loadViewIfNeeded()
        let cloudRight = try #require(cloudEditor.navigationItem.rightBarButtonItems)
        #expect(cloudRight.count == 2)
        try assertDuoBarItem(cloudRight[0], expectedPriority: .high, expectedSymbol: "checkmark")
        try assertDuoBarItem(cloudRight[1], expectedPriority: .low, expectedSymbol: "ellipsis")

        // LocalModelEditorController
        let localEditor = LocalModelEditorController(identifier: "duo-audit-local")
        localEditor.loadViewIfNeeded()
        let localRight = try #require(localEditor.navigationItem.rightBarButtonItems)
        #expect(localRight.count == 2)
        try assertDuoBarItem(localRight[0], expectedPriority: .high, expectedSymbol: "checkmark")
        try assertDuoBarItem(localRight[1], expectedPriority: .low, expectedSymbol: "ellipsis")

        // ChatTemplateListController & ChatTemplateEditorController
        let templateList = ChatTemplateListController()
        templateList.loadViewIfNeeded()
        try assertDuoBarItem(templateList.navigationItem.rightBarButtonItem, expectedPriority: .standard, expectedSymbol: "plus")

        let savedTemplates = ChatTemplateManager.shared.templates
        defer { ChatTemplateManager.shared.replaceTemplates(savedTemplates) }
        let tempTemplate = ChatTemplate(name: "Duo Audit Template", prompt: "Test prompt.")
        ChatTemplateManager.shared.addTemplate(tempTemplate)
        let templateEditor = ChatTemplateEditorController(templateIdentifier: tempTemplate.id)
        templateEditor.loadViewIfNeeded()
        let templateRight = try #require(templateEditor.navigationItem.rightBarButtonItems)
        #expect(templateRight.count == 3)
        try assertDuoBarItem(templateRight[0], expectedPriority: .high, expectedSymbol: "checkmark")
        try assertDuoBarItem(templateRight[1], expectedPriority: .low, expectedSymbol: "ellipsis")
        try assertDuoBarItem(templateRight[2], expectedPriority: .standard, expectedSymbol: "sparkles")

        // ToolsController & MCPEditorController
        let toolsController = SettingController.SettingContent.ToolsController()
        toolsController.loadViewIfNeeded()
        let toolsAdd = try #require(toolsController.navigationItem.rightBarButtonItem)
        try assertDuoBarItem(toolsAdd, expectedPriority: .standard, expectedSymbol: "plus")
        #expect(toolsAdd.title == String(localized: "Add MCP Server"))
        #expect(toolsAdd.accessibilityLabel == String(localized: "Add MCP Server"))

        let mcpEditor = MCPEditorController(clientId: "duo-audit-mcp")
        mcpEditor.loadViewIfNeeded()
        let mcpRight = try #require(mcpEditor.navigationItem.rightBarButtonItems)
        #expect(mcpRight.count == 2)
        try assertDuoBarItem(mcpRight[0], expectedPriority: .high, expectedSymbol: "checkmark")
        try assertDuoBarItem(mcpRight[1], expectedPriority: .low, expectedSymbol: "ellipsis")

        // LogViewerController
        let logViewer = LogViewerController()
        logViewer.loadViewIfNeeded()
        try assertDuoBarItem(logViewer.navigationItem.rightBarButtonItem, expectedPriority: .low, expectedSymbol: "ellipsis")

        // Evaluation controllers
        let manifest = EvaluationManifest(title: "Duo Audit Suite", description: "", suites: [])
        let evalSession = EvaluationSession(options: EvaluationOptions(modelIdentifier: "duo-audit-model", manifesets: [manifest]))

        let evalAssistant = EvaluationAssistantController(identifier: "duo-audit-model")
        evalAssistant.loadViewIfNeeded()
        let assistantRight = try #require(evalAssistant.navigationItem.rightBarButtonItems)
        #expect(assistantRight.count == 2)
        try assertDuoBarItem(assistantRight[0], expectedPriority: .high, expectedSymbol: "play.fill")
        try assertDuoBarItem(assistantRight[1], expectedPriority: .low, expectedSymbol: "ellipsis")

        let evalStatus = EvaluationStatusController(session: evalSession)
        evalStatus.setupNavigation()
        try assertDuoBarItem(evalStatus.navigationItem.leftBarButtonItem, expectedPriority: .high, expectedSymbol: "chevron.left")
        let statusRight = try #require(evalStatus.navigationItem.rightBarButtonItems)
        #expect(statusRight.count == 2)
        try assertDuoBarItem(statusRight[0], expectedPriority: .standard, expectedSymbol: "square.and.arrow.up")
        try assertDuoBarItem(statusRight[1], expectedPriority: .low, expectedSymbol: "line.3.horizontal.decrease")

        let sampleCase = EvaluationManifest.Suite.Case(title: "Case 1", content: [], verifier: [])
        let evalDetail = EvaluationCaseDetailController(caseItem: sampleCase, session: evalSession)
        evalDetail.loadViewIfNeeded()
        try assertDuoBarItem(evalDetail.navigationItem.rightBarButtonItem, expectedPriority: .low, expectedSymbol: "ellipsis")

        let evalHistory = EvaluationHistoryController()
        evalHistory.loadViewIfNeeded()
        let historyRight = try #require(evalHistory.navigationItem.rightBarButtonItems)
        #expect(historyRight.count == 2)
        try assertDuoBarItem(historyRight[0], expectedPriority: .low, expectedSymbol: "trash")
        try assertDuoBarItem(historyRight[1], expectedPriority: .standard, expectedSymbol: "square.and.arrow.down")

        // CodeEditorController & JsonEditorController & HTMLPreviewController & TextEditorContentController
        let codeEditor = CodeEditorController(language: "markdown", text: "Hello")
        codeEditor.collectEditedContent { _ in }
        try assertDuoBarItem(codeEditor.doneBarButtonItem, expectedPriority: .high, expectedSymbol: "checkmark")
        try assertDuoBarItem(codeEditor.cancelBarButtonItem, expectedPriority: .high, expectedSymbol: "xmark")

        let jsonEditor = JsonEditorController(text: "{}")
        jsonEditor.secondaryMenuBuilder = { _ in UIMenu(children: []) }
        let jsonRight = try #require(jsonEditor.navigationItem.rightBarButtonItems)
        #expect(jsonRight.count == 2)
        try assertDuoBarItem(jsonRight[0], expectedPriority: .high, expectedSymbol: "checkmark")
        try assertDuoBarItem(jsonRight[1], expectedPriority: .low, expectedSymbol: "plus")

        let htmlPreview = HTMLPreviewController(content: "<p>Hello</p>")
        htmlPreview.loadViewIfNeeded()
        try assertDuoBarItem(htmlPreview.navigationItem.rightBarButtonItems?.first, expectedPriority: .high, expectedSymbol: "checkmark")

        let textHolder = TextEditorController(text: "Hello")
        textHolder.rootController.loadViewIfNeeded()
        try assertDuoBarItem(textHolder.rootController.navigationItem.rightBarButtonItem, expectedPriority: .high, expectedSymbol: "checkmark")
        try assertDuoBarItem(textHolder.rootController.navigationItem.leftBarButtonItem, expectedPriority: .high, expectedSymbol: "xmark")

        // ModelExchangeSelectionController
        let exchangeController = ModelExchangeSelectionController(appName: "Demo", capabilities: [], multipleSelection: true)
        exchangeController.loadViewIfNeeded()
        try assertDuoBarItem(exchangeController.navigationItem.leftBarButtonItem, expectedPriority: .high, expectedSymbol: "xmark")
        try assertDuoBarItem(exchangeController.navigationItem.rightBarButtonItem, expectedPriority: .high, expectedSymbol: "checkmark")

        // HubModelDownloadController & HubModelDetailController (no network call triggered)
        let hubDownload = HubModelDownloadController(source: .huggingFace)
        try assertDuoBarItem(hubDownload.filterBarItem, expectedPriority: .low, expectedSymbol: "line.3.horizontal.decrease")

        let remoteModel = HubModelSummary(source: .modelScope, id: "mlx-community/duo-audit", author: "mlx-community", downloads: 100, task: "text-generation")
        let hubDetail = HubModelDetailController(model: remoteModel)
        hubDetail.downloadSize = 1024 * 1024
        try assertDuoBarItem(hubDetail.navigationItem.rightBarButtonItem, expectedPriority: .high)

        // SettingContent & PermissionController
        let settingContent = SettingController.SettingContent()
        settingContent.loadViewIfNeeded()
        try assertDuoBarItem(settingContent.navigationItem.rightBarButtonItem, expectedPriority: .high, requireTitle: false)

        let permissionController = SettingController.SettingContent.PermissionController()
        permissionController.loadViewIfNeeded()
        try assertDuoBarItem(permissionController.navigationItem.rightBarButtonItem, expectedPriority: .standard, expectedSymbol: "arrow.clockwise")

        // Chrome, Sidebar, and RichEditor accessibility labels.
        let chatView = ChatView()
        #expect(chatView.title.menuButton.accessibilityLabel?.isEmpty == false)
        #if !targetEnvironment(macCatalyst)
            #expect(chatView.escapeButton.accessibilityLabel?.isEmpty == false)
        #endif
        #expect(chatView.editor.inputEditor.bossButton.accessibilityLabel?.isEmpty == false)
        #expect(chatView.editor.inputEditor.voiceButton.accessibilityLabel?.isEmpty == false)
        #expect(chatView.editor.inputEditor.moreButton.accessibilityLabel?.isEmpty == false)
        #expect(chatView.editor.inputEditor.sendButton.accessibilityLabel?.isEmpty == false)
        #expect(chatView.editor.quickSettingBar.modelPicker.accessibilityLabel?.isEmpty == false)
        #expect(chatView.editor.quickSettingBar.toolsToggle.accessibilityLabel?.isEmpty == false)
        #expect(chatView.editor.quickSettingBar.terminateButton.accessibilityLabel?.isEmpty == false)

        let sidebar = Sidebar()
        #expect(sidebar.newChatButton.accessibilityLabel?.isEmpty == false)
        #expect(sidebar.searchButton.accessibilityLabel?.isEmpty == false)
        #expect(sidebar.settingButton.accessibilityLabel?.isEmpty == false)
    }

    // MARK: - 5. SearchContentController Off-Main Refresh After Menu Mutation

    @Test
    func searchContentControllerRefreshesNonEmptyQueryOffMainThreadAfterMenuMutation() async throws {
        let initialConv = Conversation(deviceId: Storage.deviceId)
        initialConv.update(\.objectId, to: "search-s5-initial")
        initialConv.update(\.title, to: "Initial Match")
        let initialResult = ConversationSearchResult(
            conversation: initialConv,
            matchType: .title,
            matchedText: "Initial",
            messagePreview: nil,
        )

        let updatedConv = Conversation(deviceId: Storage.deviceId)
        updatedConv.update(\.objectId, to: "search-s5-updated")
        updatedConv.update(\.title, to: "Updated Match")
        let updatedResult = ConversationSearchResult(
            conversation: updatedConv,
            matchType: .title,
            matchedText: "Updated",
            messagePreview: nil,
        )

        final class Probe: @unchecked Sendable {
            private let lock = NSLock()
            private var calls: [(query: String, wasMainThread: Bool)] = []
            private var continuation: CheckedContinuation<Void, Never>?

            func record(query: String, isMain: Bool) {
                let pending: CheckedContinuation<Void, Never>? = lock.withLock {
                    calls.append((query, isMain))
                    let cont = continuation
                    continuation = nil
                    return cont
                }
                pending?.resume()
            }

            func waitForCall() async {
                let alreadyCalled = lock.withLock { !calls.isEmpty }
                if alreadyCalled { return }
                await withCheckedContinuation { cont in
                    let shouldResumeImmediately: Bool = lock.withLock {
                        if !calls.isEmpty {
                            return true
                        }
                        continuation = cont
                        return false
                    }
                    if shouldResumeImmediately {
                        cont.resume()
                    }
                }
            }

            func snapshot() -> [(query: String, wasMainThread: Bool)] {
                lock.withLock { calls }
            }
        }

        let probe = Probe()
        let controller = SearchContentController(
            callback: { _ in },
            isFloatingPanel: true,
            recentConversationsProvider: { [initialResult] },
            searchConversationsProvider: { query in
                probe.record(query: query, isMain: Thread.isMainThread)
                return [updatedResult]
            },
        )
        controller.loadViewIfNeeded()
        controller.searchField.text = "Match"
        #expect(controller.clearButton.accessibilityLabel == String(localized: "Clear"))

        // Context menu freeze defers dispatch until menu closes.
        controller.menuHost.contextMenuWillDisplay(identifier: .conversation(initialConv.id))
        controller.scheduleRefreshAfterMenuMutation()
        #expect(probe.snapshot().isEmpty)

        controller.menuHost.contextMenuWillEnd()
        await probe.waitForCall()

        let recorded = probe.snapshot()
        #expect(recorded.count == 1)
        #expect(recorded.first?.query == "Match")
        #expect(recorded.first?.wasMainThread == false)

        // Wait briefly for MainActor delivery of searchResults update.
        for _ in 0 ..< 50 where controller.searchResults.first?.conversation.id != updatedConv.id {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(controller.searchResults.map(\.conversation.id) == [updatedConv.id])
    }
}
