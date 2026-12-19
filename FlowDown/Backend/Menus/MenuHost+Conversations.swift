import AlertController
import Foundation
import Storage
import UIKit

private let conversationMenuDateFormatter = DateFormatter().with {
    $0.locale = .current
    $0.dateStyle = .short
    $0.timeStyle = .short
}

extension MenuConversationRef {
    /// Production check for 6.0 failed-migration read-only conversations (overridable in unit tests).
    @MainActor
    static var isFailedMigrationReadOnlyCheck: @MainActor (Conversation.ID) -> Bool = {
        DataAreaMigrationCoordinator.shared.isFailedConversation($0)
    }

    /// Builds a pure value reference for `conversation` while preserving the 6.0 non-opening invariant:
    /// unopened `.fdconv` packages are NEVER force-opened just to construct a menu.
    @MainActor
    static func from(conversation conv: Conversation) -> MenuConversationRef {
        let manager = ConversationManager.shared
        let cachedSession = ConversationSessionManager.shared.cachedSession(for: conv.id)
        let openedSession: ConversationSession? = manager.usesConversationFile(conv.id)
            ? cachedSession
            : ConversationSessionManager.shared.session(for: conv.id)

        let isEmpty: Bool = if let openedSession {
            !openedSession.messages.contains { $0.role == .user || $0.role == .assistant }
        } else if let indexed = manager.files.entry(for: conv.id), let hasChat = indexed.hasChatMessages {
            // Read directly from the index without touching the package; not-downloaded conversations
            // keep full actions so rename, favorite, and delete work while downloading.
            indexed.isDownloaded ? !hasChat : false
        } else if let shows = FDConvSession.showsMessages(conversationId: conv.id, creation: conv.creation) {
            !shows
        } else if manager.files.known(conv.id) == .described {
            false
        } else {
            !manager.message(within: conv.id).contains { $0.role == .user || $0.role == .assistant }
        }

        let isRunning = ((openedSession ?? cachedSession)?.currentTask != nil)
            || ConversationSessionManager.shared.isSessionExecuting(conv.id)
        let isFailedReadOnly = Self.isFailedMigrationReadOnlyCheck(conv.id)
            || ((openedSession ?? cachedSession)?.isReadOnlyMigrationFallback == true)

        return MenuConversationRef(
            id: conv.id,
            title: conv.title,
            creationDateText: conversationMenuDateFormatter.string(from: conv.creation),
            isFavorite: conv.isFavorite,
            hasCustomIcon: !conv.icon.isEmpty,
            isEmpty: isEmpty,
            isRunning: isRunning,
            isFailedMigrationReadOnly: isFailedReadOnly,
        )
    }
}

extension MenuFacts {
    @MainActor
    static func forChatTemplates() -> MenuFacts {
        let choices = ChatTemplateManager.shared.templates.values.map { template in
            MenuChoice(
                id: template.id.uuidString,
                title: template.name,
                symbol: "doc.text",
            )
        }
        return MenuFacts(templates: choices)
    }

    @MainActor
    static func forConversation(_ conv: Conversation) -> MenuFacts {
        let manager = ConversationManager.shared
        let cachedSession = ConversationSessionManager.shared.cachedSession(for: conv.id)
        let openedSession: ConversationSession? = manager.usesConversationFile(conv.id)
            ? cachedSession
            : ConversationSessionManager.shared.session(for: conv.id)
        let chatModel: ModelManager.ModelIdentifier? = openedSession.map(\.models.chat) ?? .defaultModelForConversation
        let supportsTools = ChatTemplateManager.modelSupportsToolCalls(chatModel)
        let isFailedReadOnly = MenuConversationRef.isFailedMigrationReadOnlyCheck(conv.id)
            || ((openedSession ?? cachedSession)?.isReadOnlyMigrationFallback == true)

        let templates = ChatTemplateManager.shared.templates.values.map { template in
            MenuChoice(
                id: template.id.uuidString,
                title: template.name,
                symbol: "doc.text",
            )
        }

        let capturePresets = ConversationCaptureView.LayoutPreset.allCases.map { preset in
            let symbol: String = switch preset {
            case .small: "iphone"
            case .medium: "ipad"
            case .large: "desktopcomputer"
            }
            return MenuChoice(
                id: "\(Int(preset.rawValue))",
                title: preset.displayName,
                symbol: symbol,
            )
        }

        return MenuFacts(
            isFailedMigrationReadOnly: isFailedReadOnly,
            hasAvailableChatModel: chatModel.map { !ModelManager.shared.modelName(identifier: $0).isEmpty } ?? false,
            modelSupportsTools: supportsTools,
            templates: templates,
            capturePresets: capturePresets,
        )
    }

    @MainActor
    static func forConversations(_ refs: [MenuConversationRef]) -> MenuFacts {
        let writable = refs.filter { !$0.isFailedMigrationReadOnly }
        let allFavorited = !writable.isEmpty && writable.allSatisfy(\.isFavorite)
        return MenuFacts(isAllFavorited: allFavorited)
    }
}

/// Shared conversation action executor driving sidebar rows, sidebar multi-select,
/// chat title bar, new chat button, and search results through one single code path.
@MainActor
struct ConversationMenuExecutor {
    var viewControllerProvider: @MainActor () -> UIViewController?
    var anchorViewProvider: @MainActor () -> UIView?
    var activeConversationIDProvider: (@MainActor () -> Conversation.ID?)?
    var onCreateNewChat: (@MainActor () -> Void)?
    var onSelectConversation: (@MainActor (Conversation.ID) -> Void)?
    var onExitMultiSelect: (@MainActor () -> Void)?
    var onDidMutateConversations: (@MainActor () -> Void)?

    static func scaledTemplateAvatar(for templateID: String?) -> UIImage? {
        guard let templateID,
              let uuid = UUID(uuidString: templateID),
              let template = ChatTemplateManager.shared.template(for: uuid),
              let original = UIImage(data: template.avatar),
              original.size.width > 0,
              original.size.height > 0
        else {
            return nil
        }
        let side = UIFont.preferredFont(forTextStyle: .body).pointSize
        let ratio = original.size.width / original.size.height
        let size = ratio > 1
            ? CGSize(width: side, height: side / ratio)
            : CGSize(width: side * ratio, height: side)
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side)).image { _ in
            original.draw(in: CGRect(
                x: (side - size.width) / 2,
                y: (side - size.height) / 2,
                width: size.width,
                height: size.height,
            ))
        }
    }

    static func templateImageProvider(_ item: MenuPlanItem) -> UIImage? {
        guard item.action == .newChatWithTemplate else { return nil }
        return scaledTemplateAvatar(for: item.payloadID)
    }

    func perform(_ item: MenuPlanItem, subject: MenuSubject) {
        switch subject {
        case let .conversation(ref):
            performSingle(item, ref: ref)
        case let .conversations(refs):
            performBatch(item, refs: refs)
        case .page:
            performPage(item)
        default:
            break
        }
    }

    // MARK: - Single Conversation Actions

    private func performSingle(_ item: MenuPlanItem, ref: MenuConversationRef) {
        switch item.action {
        case .terminateConversation:
            ConversationSessionManager.shared.cachedSession(for: ref.id)?.cancelCurrentTask {}
            onDidMutateConversations?()

        case .newChat:
            createNewChat()

        case .newChatWithTemplate:
            createNewChatWithTemplate(payloadID: item.payloadID)

        case .showSidebar:
            let controller = resolvedController()
            if let mainController = controller as? MainController {
                mainController.openSidebar()
            } else if let mainController = anchorViewProvider()?.parentViewController as? MainController {
                mainController.openSidebar()
            }

        case .favoriteConversation, .unfavoriteConversation:
            guard !ref.isFailedMigrationReadOnly, !MenuConversationRef.isFailedMigrationReadOnlyCheck(ref.id) else { return }
            let target = item.action == .favoriteConversation
            ConversationManager.shared.editConversation(identifier: ref.id) {
                $0.update(\.isFavorite, to: target)
            }
            onDidMutateConversations?()

        case .renameConversation:
            guard !ref.isFailedMigrationReadOnly,
                  !MenuConversationRef.isFailedMigrationReadOnlyCheck(ref.id),
                  let controller = resolvedController(),
                  let conv = ConversationManager.shared.conversation(identifier: ref.id)
            else { return }
            let initialText = ConversationManager.shared.conversationHasKnownTitle(conv.id) ? conv.title : ""
            let onMutate = onDidMutateConversations
            let alert = AlertInputViewController(
                title: "Rename",
                message: "Set a new title for the conversation. Leave empty to keep unchanged. This will disable auto-renaming.",
                placeholder: "Title",
                text: initialText,
            ) { text in
                guard !text.isEmpty else { return }
                ConversationManager.shared.editConversation(identifier: conv.id) {
                    $0.update(\.title, to: text)
                    $0.update(\.shouldAutoRename, to: false)
                }
                onMutate?()
            }
            controller.presentOnTop(alert, animated: true)

        case .pickConversationIcon:
            guard !ref.isFailedMigrationReadOnly,
                  !MenuConversationRef.isFailedMigrationReadOnlyCheck(ref.id),
                  let controller = resolvedController()
            else { return }
            let anchor = anchorViewProvider() ?? controller.view!
            let onMutate = onDidMutateConversations
            let picker = EmojiPickerViewController(sourceView: anchor) { emoji in
                ConversationManager.shared.editConversation(identifier: ref.id) {
                    $0.update(\.icon, to: ConversationIcon.data(emoji: emoji.emoji))
                    $0.update(\.shouldAutoRename, to: false)
                }
                onMutate?()
            }
            controller.presentOnTop(picker, animated: true)

        case .generateConversationTitle:
            guard !ref.isFailedMigrationReadOnly,
                  !MenuConversationRef.isFailedMigrationReadOnlyCheck(ref.id),
                  let controller = resolvedController()
            else { return }
            let presenter = controller.topPresentableController ?? controller
            let anchor = anchorViewProvider() ?? presenter.view
            let convID = ref.id
            let onMutate = onDidMutateConversations
            Indicator.progress(title: "Generating New Title", controller: presenter) { completion in
                let opened = await MainActor.run { ConversationSessionManager.shared.session(for: convID) }
                await opened.waitUntilOpen()
                if let error = await MainActor.run(body: { opened.engine?.openFailureError(domain: "ConversationManager") }) {
                    throw error
                }
                let metadata = await opened.generateConversationMetadata()
                await completion {
                    if let metadata {
                        ConversationManager.shared.applyMetadata(metadata, to: convID, isAutomatic: false)
                        onMutate?()
                    } else {
                        Indicator.present(title: "Unable to generate title", preset: .error, referencingView: anchor)
                    }
                }
            }

        case .saveConversationImage:
            guard let controller = resolvedController() else { return }
            let presenter = controller.topPresentableController ?? controller
            let anchor = anchorViewProvider() ?? presenter.view
            let preset = item.payloadID
                .flatMap(Double.init)
                .flatMap { ConversationCaptureView.LayoutPreset(rawValue: CGFloat($0)) }
                ?? .small
            let shown = ConversationSessionManager.shared.session(for: ref.id)
            let captureView = ConversationCaptureView(session: shown, preset: preset)
            Indicator.progress(title: "Rendering Content", controller: presenter) { completion in
                await shown.waitUntilOpen()
                if let error = await MainActor.run(body: { shown.engine?.openFailureError(domain: "ConversationManager") }) {
                    throw error
                }
                let image = await withCheckedContinuation { cont in
                    Task { @MainActor in
                        captureView.capture(controller: presenter) { cont.resume(returning: $0) }
                    }
                }
                guard let png = image?.pngData() else { throw NSError() }
                let exporter = DisposableExporter(
                    data: png,
                    name: "Exported-\(Int(Date().timeIntervalSince1970))-\(Int(preset.rawValue))".sanitizedFileName,
                    pathExtension: "png",
                    title: "Export Image",
                )
                await completion {
                    if let anchor {
                        exporter.run(anchor: anchor)
                    }
                }
            }

        case .exportConversationMarkdown, .exportConversationPlainText:
            let format: ConversationManager.ExportFormat = item.action == .exportConversationPlainText ? .plainText : .markdown
            let ext = format == .plainText ? "txt" : "md"
            let exportTitle: String.LocalizationValue = format == .plainText ? "Export Plain Text" : "Export Markdown"
            let anchor = anchorViewProvider() ?? resolvedController()?.view
            ConversationManager.shared.exportConversation(identifier: ref.id, exportFormat: format) { result in
                if case let .success(content) = result {
                    if let anchor {
                        DisposableExporter(
                            data: Data(content.utf8),
                            name: "Exported-\(Int(Date().timeIntervalSince1970))",
                            pathExtension: ext,
                            title: exportTitle,
                        ).run(anchor: anchor, mode: .file)
                    }
                } else {
                    Indicator.present(title: "Export Failed", preset: .error, referencingView: anchor)
                }
            }

        case .compressConversation:
            guard !ref.isFailedMigrationReadOnly,
                  !MenuConversationRef.isFailedMigrationReadOnlyCheck(ref.id),
                  let controller = resolvedController()
            else { return }
            let presenter = controller.topPresentableController ?? controller
            let anchor = anchorViewProvider() ?? presenter.view
            let convID = ref.id
            let selectCallback = onSelectConversation
            let onMutate = onDidMutateConversations
            confirmWithModel(
                for: convID,
                on: presenter,
                missingModelMessage: "Please select a model to compress this conversation.",
                title: "Compress to New Chat",
                message: { "This will use \($0) compress the current conversation into a short summary and create a new chat with it. The original conversation will remain unchanged." },
                confirmTitle: "Compress",
            ) { model in
                Indicator.progress(title: "Compressing", controller: presenter) { completion in
                    let result = await withCheckedContinuation { cont in
                        ConversationManager.shared.compressConversation(identifier: convID, model: model) { newID in
                            if let selectCallback {
                                selectCallback(newID)
                            } else {
                                ChatSelection.shared.select(newID, options: [.collapseSidebar])
                            }
                        } completion: { cont.resume(returning: $0) }
                    }
                    _ = try result.get()
                    await completion {
                        Indicator.present(title: "Conversation Compressed", preset: .done, referencingView: anchor)
                        onMutate?()
                    }
                }
            }

        case .generateChatTemplate:
            guard !ref.isFailedMigrationReadOnly,
                  !MenuConversationRef.isFailedMigrationReadOnlyCheck(ref.id),
                  let controller = resolvedController(),
                  let conv = ConversationManager.shared.conversation(identifier: ref.id)
            else { return }
            let presenter = controller.topPresentableController ?? controller
            confirmWithModel(
                for: conv.id,
                on: presenter,
                missingModelMessage: "Please select a model to generate chat template.",
                title: "Generate Chat Template",
                message: { "This will extract your requests from the current conversation using \($0) and save it as a template for later use. This may take some time." },
                confirmTitle: "Generate",
            ) { model in
                Indicator.progress(title: "Generating Template", controller: presenter) { completion in
                    let result = await withCheckedContinuation { cont in
                        ChatTemplateManager.shared.createTemplateFromConversation(conv, model: model) {
                            cont.resume(returning: $0)
                        }
                    }
                    let template = try result.get()
                    await completion {
                        ChatTemplateManager.shared.addTemplate(template)
                        Self.presentConfirmationOnTop(
                            on: presenter,
                            title: "Template Generated",
                            message: "Template \(template.name) has been successfully generated and saved.",
                            cancelTitle: "OK",
                            confirmTitle: "Edit",
                        ) {
                            let setting = SettingController()
                            SettingController.setNextEntryPage(.chatTemplateEditor(templateIdentifier: template.id))
                            presenter.presentOnTop(setting, animated: true)
                        }
                    }
                }
            }

        case .duplicateConversation:
            guard !ref.isFailedMigrationReadOnly, !MenuConversationRef.isFailedMigrationReadOnlyCheck(ref.id) else { return }
            if let copyID = ConversationManager.shared.duplicateConversation(identifier: ref.id) {
                if let onSelectConversation {
                    onSelectConversation(copyID)
                } else {
                    ChatSelection.shared.select(copyID, options: [.collapseSidebar])
                }
                onDidMutateConversations?()
            }

        case .removeConversationIcon:
            guard !ref.isFailedMigrationReadOnly, !MenuConversationRef.isFailedMigrationReadOnlyCheck(ref.id) else { return }
            ConversationManager.shared.editConversation(identifier: ref.id) {
                $0.update(\.icon, to: .init())
            }
            onDidMutateConversations?()

        case .deleteConversation:
            deleteConversations(ids: [ref.id])

        default:
            break
        }
    }

    // MARK: - Batch Conversation Actions

    private func performBatch(_ item: MenuPlanItem, refs: [MenuConversationRef]) {
        guard !refs.isEmpty else { return }
        switch item.action {
        case .favoriteConversation, .unfavoriteConversation:
            let target = item.action == .favoriteConversation
            let writableIDs = refs
                .filter { !$0.isFailedMigrationReadOnly && !MenuConversationRef.isFailedMigrationReadOnlyCheck($0.id) }
                .map(\.id)
            for id in writableIDs {
                ConversationManager.shared.editConversation(identifier: id) {
                    $0.update(\.isFavorite, to: target)
                }
            }
            onDidMutateConversations?()

        case .exportConversationMarkdown:
            let nonEmptyIDs = refs.filter { !$0.isEmpty }.map(\.id)
            guard !nonEmptyIDs.isEmpty else { return }
            let anchor = anchorViewProvider() ?? resolvedController()?.view
            Task { @MainActor in
                var sections: [String] = []
                for id in nonEmptyIDs {
                    let result: Result<String, Error> = await withCheckedContinuation { cont in
                        ConversationManager.shared.exportConversation(identifier: id, exportFormat: .markdown) {
                            cont.resume(returning: $0)
                        }
                    }
                    if case let .success(markdown) = result, !markdown.isEmpty {
                        sections.append(markdown)
                    }
                }
                guard !sections.isEmpty else {
                    Indicator.present(title: "Export Failed", preset: .error, referencingView: anchor)
                    return
                }
                let combined = sections.joined(separator: "\n\n---\n\n")
                if let anchor {
                    DisposableExporter(
                        data: Data(combined.utf8),
                        name: "Exported-\(Int(Date().timeIntervalSince1970))-\(sections.count)",
                        pathExtension: "md",
                        title: "Export Markdown",
                    ).run(anchor: anchor, mode: .file)
                }
            }

        case .deleteConversations:
            onExitMultiSelect?()
            deleteConversations(ids: refs.map(\.id))

        default:
            break
        }
    }

    // MARK: - Page / NewChatButton Actions

    private func performPage(_ item: MenuPlanItem) {
        switch item.action {
        case .newChat:
            createNewChat()
        case .newChatWithTemplate:
            createNewChatWithTemplate(payloadID: item.payloadID)
        default:
            break
        }
    }

    // MARK: - Helpers

    private func createNewChat() {
        if let onCreateNewChat {
            onCreateNewChat()
            return
        }
        let id = ConversationManager.shared.createNewConversation().id
        if let onSelectConversation {
            onSelectConversation(id)
        } else {
            ChatSelection.shared.select(id, options: [.collapseSidebar, .focusEditor])
        }
    }

    private func createNewChatWithTemplate(payloadID: String?) {
        guard let payloadID,
              let templateID = UUID(uuidString: payloadID),
              let template = ChatTemplateManager.shared.template(for: templateID)
        else { return }
        let id = ChatTemplateManager.shared.createConversationFromTemplate(template)
        if let onSelectConversation {
            onSelectConversation(id)
        } else {
            ChatSelection.shared.select(id, options: [.collapseSidebar, .focusEditor])
        }
    }

    private func deleteConversations(ids: [Conversation.ID]) {
        guard !ids.isEmpty else { return }
        let deleteSet = Set(ids)
        let orderedBefore = MenuCommands.sidebarOrderedIdentifiers(ConversationManager.shared.conversations.value.values)
        let activeID = activeConversationIDProvider?() ?? ChatSelection.shared.latestSelection.identifier
        let wasActiveDeleted = activeID.map { deleteSet.contains($0) } ?? false

        let nextCandidate: Conversation.ID? = {
            guard wasActiveDeleted else { return nil }
            let anchorIndex = activeID.flatMap { orderedBefore.firstIndex(of: $0) }
                ?? orderedBefore.firstIndex(where: { deleteSet.contains($0) })
            if let anchorIndex {
                if let after = orderedBefore.dropFirst(anchorIndex + 1).first(where: { !deleteSet.contains($0) }) {
                    return after
                }
                if let before = orderedBefore.prefix(anchorIndex).last(where: { !deleteSet.contains($0) }) {
                    return before
                }
            }
            return orderedBefore.first(where: { !deleteSet.contains($0) })
        }()

        for id in ids {
            ConversationManager.shared.deleteConversation(identifier: id)
        }

        if wasActiveDeleted {
            if let nextCandidate, ConversationManager.shared.conversation(identifier: nextCandidate) != nil {
                ChatSelection.shared.select(nextCandidate)
            } else if let fallback = MenuCommands.sidebarOrderedIdentifiers(ConversationManager.shared.conversations.value.values).first {
                ChatSelection.shared.select(fallback)
            }
        }
        onDidMutateConversations?()
    }

    private func resolvedController() -> UIViewController? {
        viewControllerProvider() ?? anchorViewProvider()?.parentViewController
    }

    private func confirmWithModel(
        for conversationID: Conversation.ID,
        on controller: UIViewController,
        missingModelMessage: String.LocalizationValue,
        title: String.LocalizationValue,
        message: (String) -> String.LocalizationValue,
        confirmTitle: String.LocalizationValue,
        onConfirm: @escaping @MainActor (ModelManager.ModelIdentifier) -> Void,
    ) {
        let cachedSession = ConversationSessionManager.shared.cachedSession(for: conversationID)
        let openedSession: ConversationSession? = ConversationManager.shared.usesConversationFile(conversationID)
            ? cachedSession
            : ConversationSessionManager.shared.session(for: conversationID)
        let model: ModelManager.ModelIdentifier? = openedSession.map(\.models.chat) ?? .defaultModelForConversation
        let name = ModelManager.shared.modelName(identifier: model)
        guard let model, !name.isEmpty else {
            Self.presentNoticeOnTop(on: controller, title: "Model Not Available", message: missingModelMessage)
            return
        }
        Self.presentConfirmationOnTop(
            on: controller,
            title: title,
            message: message(name),
            confirmTitle: confirmTitle,
        ) {
            onConfirm(model)
        }
    }

    private static func presentNoticeOnTop(
        on controller: UIViewController,
        title: String.LocalizationValue,
        message: String.LocalizationValue,
    ) {
        let alert = AlertViewController(title: title, message: message) { context in
            context.allowSimpleDispose()
            context.addAction(title: "OK", attribute: .accent) { context.dispose() }
        }
        controller.presentOnTop(alert, animated: true)
    }

    private static func presentConfirmationOnTop(
        on controller: UIViewController,
        title: String.LocalizationValue,
        message: String.LocalizationValue,
        cancelTitle: String.LocalizationValue = "Cancel",
        confirmTitle: String.LocalizationValue,
        onConfirm: @escaping @MainActor () -> Void,
    ) {
        let alert = AlertViewController(title: title, message: message) { context in
            context.allowSimpleDispose()
            context.addAction(title: cancelTitle) { context.dispose() }
            context.addAction(title: confirmTitle, attribute: .accent) {
                context.dispose {
                    onConfirm()
                }
            }
        }
        controller.presentOnTop(alert, animated: true)
    }
}

extension MenuHost {
    static func makeConversationHost(
        viewController: UIViewController? = nil,
        viewControllerProvider: (@MainActor () -> UIViewController?)? = nil,
        place: MenuPlace,
        anchorViewProvider: @escaping @MainActor () -> UIView? = { nil },
        activeConversationIDProvider: (@MainActor () -> Conversation.ID?)? = nil,
        onCreateNewChat: (@MainActor () -> Void)? = nil,
        onSelectConversation: (@MainActor (Conversation.ID) -> Void)? = nil,
        onExitMultiSelect: (@MainActor () -> Void)? = nil,
        onDidMutateConversations: (@MainActor () -> Void)? = nil,
    ) -> MenuHost {
        let executor = ConversationMenuExecutor(
            viewControllerProvider: { [weak viewController] in
                viewController ?? viewControllerProvider?()
            },
            anchorViewProvider: anchorViewProvider,
            activeConversationIDProvider: activeConversationIDProvider,
            onCreateNewChat: onCreateNewChat,
            onSelectConversation: onSelectConversation,
            onExitMultiSelect: onExitMultiSelect,
            onDidMutateConversations: onDidMutateConversations,
        )
        return MenuHost(
            viewController: viewController,
            viewControllerProvider: viewControllerProvider,
            place: place,
            imageProvider: ConversationMenuExecutor.templateImageProvider,
            performer: { item, subject in
                executor.perform(item, subject: subject)
            },
        )
    }

    /// Configures `NewChatButton` using unified `New Chat` and `New Chat with Template` copy and
    /// body-height scaled template avatars. Empty template catalogs switch to a direct tap action.
    func attachNewChatButtonMenu(
        to button: UIButton,
        hasTemplates: Bool,
        primaryTapTarget: AnyObject,
        primaryTapAction: Selector,
    ) {
        button.removeTarget(primaryTapTarget, action: primaryTapAction, for: .touchUpInside)
        button.showsMenuAsPrimaryAction = hasTemplates
        guard hasTemplates else {
            button.addTarget(primaryTapTarget, action: primaryTapAction, for: .touchUpInside)
            detachButtonMenu(from: button)
            return
        }
        let element = deferredFactory { [weak self] completion in
            guard let self else {
                completion([])
                return
            }
            let facts = MenuFacts.forChatTemplates()
            let renderer = makeRenderer(for: .page(.sidebar))
            let newChatAction = renderer.renderItem(MenuLayout.item(.newChat))
            let templateItems = MenuLayout.choiceItems(
                action: .newChatWithTemplate,
                choices: facts.templates,
                emptyPlaceholderTitle: String(localized: "No Chat Templates"),
            )
            let templateActions = templateItems.map(renderer.renderItem)
            let templateSectionTitle = MenuCatalogue.definition(for: .newChatWithTemplate).title
            completion([
                UIMenu(title: "", options: [.displayInline], children: [newChatAction]),
                UIMenu(title: templateSectionTitle, options: [.displayInline], children: templateActions),
            ])
        }
        button.menu = UIMenu(title: "", children: [element])
    }
}
