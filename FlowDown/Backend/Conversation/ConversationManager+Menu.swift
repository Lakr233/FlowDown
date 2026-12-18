import AlertController
import ChatClientKit
import Foundation
import Storage
import UIKit

extension UIViewController {
    func presentNotice(title: String.LocalizationValue, message: String.LocalizationValue, accent: Bool = true) {
        let alert = AlertViewController(title: title, message: message) { context in
            context.allowSimpleDispose()
            if accent {
                context.addAction(title: "OK", attribute: .accent) { context.dispose() }
            } else {
                context.addAction(title: "OK") { context.dispose() }
            }
        }
        present(alert, animated: true)
    }

    func presentConfirmation(
        title: String.LocalizationValue,
        message: String.LocalizationValue,
        cancelTitle: String.LocalizationValue = "Cancel",
        confirmTitle: String.LocalizationValue,
        onConfirm: @escaping () -> Void,
    ) {
        let alert = AlertViewController(title: title, message: message) { context in
            context.allowSimpleDispose()
            context.addAction(title: cancelTitle) { context.dispose() }
            context.addAction(title: confirmTitle, attribute: .accent) { context.dispose { onConfirm() } }
        }
        present(alert, animated: true)
    }
}

private let dateFormatter = DateFormatter().with {
    $0.locale = .current
    $0.dateStyle = .short
    $0.timeStyle = .short
}

extension ConversationManager {
    enum ExportFormat: String { case plainText, markdown }

    static let markdownOutputGuidelines: String = [
        "- Do not output any additional text, such as 'Okay' or 'Continue', before the Markdown content.",
        "- Please ensure the output is in Markdown format, including appropriate headings and bullet points.",
        "- Do not output any code blocks or unnecessary formatting.",
        "- Please ensure the output is concise and focused on the key points of the conversation.",
        "**DO NOT START THE OUTPUT WITH ``` NOR ENDING WITH IT**",
    ].joined(separator: "\n")

    func exportConversation(identifier: Conversation.ID, exportFormat: ExportFormat, completion: @escaping (Result<String, Error>) -> Void) {
        guard let conversation = ConversationManager.shared.conversation(identifier: identifier) else {
            assertionFailure()
            return completion(.failure(NSError.localized(String(localized: "Unknown Error"), domain: "ConversationManager", code: 404)))
        }
        func joined(_ parts: [String], sep: String) -> String { parts.compactMap(\.nilIfEmpty).joined(separator: sep) }
        let session = ConversationSessionManager.shared.session(for: identifier)
        if let engine = session.engine, engine.isOpening {
            // The 6.0 path (step 3, commit 3.5): the conversation's file opens off the main thread; the export is made
            // once it is open.
            Task { @MainActor in
                await engine.waitUntilOpen()
                guard ConversationManager.shared.conversation(identifier: identifier) != nil else {
                    return completion(.failure(NSError.localized(String(localized: "Unknown Error"), domain: "ConversationManager", code: 404)))
                }
                self.exportConversation(identifier: identifier, exportFormat: exportFormat, completion: completion)
            }
            return
        }
        if let openFailure = session.engine?.openFailureError(domain: "ConversationManager") {
            return completion(.failure(openFailure))
        }
        let messages = session.messages.map { m in
            let role = m.role.rawValue.capitalized
            let date = m.creation.formatted(date: .abbreviated, time: .omitted)
            return exportFormat == .plainText
                ? joined([role, date, m.reasoningContent, m.document], sep: "\n")
                : joined(["## \(role) - \(date)", m.reasoningContent.isEmpty ? "" : " > \(m.reasoningContent)", m.document], sep: "\n\n")
        }
        let header = String(localized: "Exported Conversation - \(conversation.title)")
        completion(.success(joined([header] + messages, sep: exportFormat == .plainText ? "\n\n" : "\n\n---\n\n")))
    }

    func compressConversation(
        identifier: Conversation.ID,
        model: ModelManager.ModelIdentifier,
        onConversationCreated: @escaping (Conversation.ID) -> Void,
        completion: @escaping (Result<Conversation.ID, Error>) -> Void,
    ) {
        // The menu calls this from a background task: the export reads the session, and the new conversation, its
        // session (which opens or makes its file on the 6.0 path) and its rows are made on the main thread.
        guard Thread.isMainThread else {
            return DispatchQueue.main.async {
                self.compressConversation(identifier: identifier, model: model, onConversationCreated: onConversationCreated, completion: completion)
            }
        }
        guard let source = conversation(identifier: identifier) else {
            assertionFailure()
            return completion(.failure(NSError.localized(String(localized: "Unknown Error"), domain: "ConversationManager", code: 404)))
        }
        exportConversation(identifier: identifier, exportFormat: .markdown) { result in
            guard case let .success(text) = result else {
                if case let .failure(error) = result { completion(.failure(error)) }
                return
            }
            let title = self.conversation(identifier: identifier)?.title ?? source.title
            let conv = ConversationManager.shared.createNewConversation {
                $0.update(\.title, to: title)
                $0.update(\.icon, to: "🗜️".textToImage(size: 64)?.pngData() ?? .init())
                $0.update(\.shouldAutoRename, to: true)
            }
            let sess = ConversationSessionManager.shared.session(for: conv.id)
            sess.appendNewMessage(role: .hint) { $0.update(\.document, to: String(localized: "This conversation is created by compressing \"\(title)\".")) }
            sess.save()
            sess.notifyMessagesDidChange()

            let messageBody: [ChatRequestBody.Message] = [
                .system(content: .text(
                    String(localized: """
                    You are a professional conversation summarization assistant. Please compress and summarize the previous conversation according to the following requirements:

                    1. Retain the core information and important conclusions of the conversation; remove irrelevant, repetitive, or redundant content.
                    2. Maintain the original logical order and context to ensure the compressed content is easy to understand.
                    3. Clearly list any to-do items, decisions, conclusions, or key issues mentioned in the conversation.
                    4. Preserve necessary contextual information to avoid loss or misunderstanding due to compression.
                    5. Use concise and accurate language; do not add information that was not mentioned or make subjective assumptions.
                    6. If the conversation covers multiple topics, organize them into separate sections or bullet points.
                    7. Output the summary in structured Markdown format, including titles and bullet points for easy reference.

                    Please compress and summarize the content of the "Previous Conversation" according to the above requirements.
                    """) + ConversationManager.markdownOutputGuidelines,
                )),
                .user(content: .text(String(localized: "Please summarize the following conversation:"))),
                .user(content: .text(text), name: String(localized: "Previous Conversation")),
            ]

            // The summary's row is changed on the main thread only, as a send changes its rows: the chat view reads it there
            // while it streams.
            Task { @MainActor in
                onConversationCreated(conv.id)
                var summary: Message?
                do {
                    let stream = try await ModelManager.shared.streamingInfer(with: model, input: messageBody)
                    let mess = sess.appendNewMessage(role: .assistant)
                    summary = mess
                    var compressed = ""
                    for try await chunk in stream {
                        switch chunk {
                        case let .text(value):
                            compressed += value
                            mess.update(\.document, to: compressed)
                        case let .reasoning(value): mess.update(\.reasoningContent, to: mess.reasoningContent + value)
                        case .tool, .image: break
                        }
                        sess.notifyMessagesDidChange()
                        sess.save()
                    }
                    // The 6.0 path writes the summary once it is whole (review item 12), not as it streams.
                    sess.engine?.finishFilling(mess)
                    sess.notifyMessagesDidChange()
                    sess.save()
                    await sess.waitUntilOpen()
                    completion(.success(conv.id))
                } catch {
                    // The 6.0 path writes no part of a summary that failed (review item 9 of commit 7): it is dropped before
                    // the error row, which would otherwise end its filling and write it.
                    if let engine = sess.engine, let summary { engine.discard(summary.objectId) }
                    sess.appendNewMessage(role: .assistant) { $0.update(\.document, to: String(localized: "An error occurred during compression: \(error.localizedDescription)")) }
                    sess.notifyMessagesDidChange()
                    sess.save()
                    await sess.waitUntilOpen()
                    completion(.failure(error))
                }
            }
        }
    }

    func menu(forConversation identifier: Conversation.ID?, view: UIView) -> UIMenu? {
        guard let controller = view.parentViewController, let conv = conversation(identifier: identifier) else { return nil }
        // On the 6.0 path the menu does not open the conversation (which would convert it, review item 11): the session
        // when it is open already, the file (or the rows) read for whether it is empty, and a session made only by an
        // action that needs one.
        let cachedSession = ConversationSessionManager.shared.cachedSession(for: conv.id)
        let openedSession: ConversationSession? = usesConversationFile(conv.id) ? cachedSession : ConversationSessionManager.shared.session(for: conv.id)
        func session() -> ConversationSession { openedSession ?? ConversationSessionManager.shared.session(for: conv.id) }
        let chatModel: ModelManager.ModelIdentifier? = openedSession.map(\.models.chat) ?? .defaultModelForConversation
        let isEmpty: Bool = if let openedSession {
            !openedSession.messages.contains { $0.role == .user || $0.role == .assistant }
        } else if let indexed = files.entry(for: conv.id), let hasChat = indexed.hasChatMessages {
            // Read directly from the index without touching the package (step 3, commit 4); not-downloaded
            // conversations keep full actions so rename/favourite/delete work while downloading.
            indexed.isDownloaded ? !hasChat : false
        } else if let shows = FDConvSession.showsMessages(conversationId: conv.id, creation: conv.creation) {
            !shows
        } else if files.known(conv.id) == .described {
            false
        } else {
            !message(within: conv.id).contains { $0.role == .user || $0.role == .assistant }
        }

        func confirmWithModel(title: String.LocalizationValue, message: (String) -> String.LocalizationValue, confirmTitle: String.LocalizationValue, onConfirm: @escaping (ModelManager.ModelIdentifier) -> Void) {
            let model = chatModel
            let name = ModelManager.shared.modelName(identifier: model)
            guard let model, !name.isEmpty else {
                return controller.presentNotice(title: "Model Not Available", message: "Please select a model to generate chat template.")
            }
            controller.presentConfirmation(title: title, message: message(name), confirmTitle: confirmTitle) { onConfirm(model) }
        }

        func deleteAndSelectFirst() {
            ConversationManager.shared.deleteConversation(identifier: conv.id)
            if let first = ConversationManager.shared.conversations.value.values.first?.id { ChatSelection.shared.select(first) }
        }

        // Failed-migration conversations open strictly read-only from `Objects.db`: hide write actions while keeping
        // Export and Delete cleanly available (Ato 5824 L2).
        let isFailedReadOnly = DataAreaMigrationCoordinator.shared.isFailedConversation(conv.id)

        let mainMenu = UIMenu(title: dateFormatter.string(from: conv.creation), options: [.displayInline], children: [
            UIAction(title: String(localized: "Rename"), image: UIImage(systemName: "pencil.tip.crop.circle.badge.arrow.forward")) { _ in
                let initialText = ConversationManager.shared.conversationHasKnownTitle(conv.id) ? conv.title : ""
                let alert = AlertInputViewController(title: "Rename", message: "Set a new title for the conversation. Leave empty to keep unchanged. This will disable auto-renaming.", placeholder: "Title", text: initialText) { text in
                    guard !text.isEmpty else { return }
                    ConversationManager.shared.editConversation(identifier: conv.id) {
                        $0.update(\.title, to: text)
                        $0.update(\.shouldAutoRename, to: false)
                    }
                }
                controller.present(alert, animated: true)
            },
            UIAction(title: String(localized: "Pick New Icon"), image: UIImage(systemName: "person.crop.circle.badge.plus")) { _ in
                controller.present(EmojiPickerViewController(sourceView: view) { emoji in
                    ConversationManager.shared.editConversation(identifier: conv.id) {
                        $0.update(\.icon, to: ConversationIcon.data(emoji: emoji.emoji))
                        $0.update(\.shouldAutoRename, to: false)
                    }
                }, animated: true)
            },
        ])

        let exportSpecs: [(String, String.LocalizationValue, String, ExportFormat, String)] = [
            (String(localized: "Export Plain Text"), "Export Plain Text", "doc.plaintext", .plainText, "txt"),
            (String(localized: "Export Markdown"), "Export Markdown", "doc.richtext", .markdown, "md"),
        ]
        let exportDocumentMenu = UIMenu(title: String(localized: "Export Document"), image: UIImage(systemName: "doc"), children: exportSpecs.map { title, exportTitle, icon, format, ext in
            UIAction(title: title, image: UIImage(systemName: icon)) { _ in
                ConversationManager.shared.exportConversation(identifier: conv.id, exportFormat: format) { result in
                    if case let .success(content) = result {
                        DisposableExporter(data: Data(content.utf8), name: "Exported-\(Int(Date().timeIntervalSince1970))", pathExtension: ext, title: exportTitle).run(anchor: view, mode: .file)
                    } else { Indicator.present(title: "Export Failed", preset: .error, referencingView: view) }
                }
            }
        })

        let saveImageMenu = UIMenu(title: String(localized: "Save Image"), image: UIImage(systemName: "text.below.photo"), children: ConversationCaptureView.LayoutPreset.allCases.map { preset in
            UIAction(title: preset.displayName, image: UIImage(systemName: "text.below.photo")) { _ in
                let shown = session()
                let captureView = ConversationCaptureView(session: shown, preset: preset)
                Indicator.progress(title: "Rendering Content", controller: controller) { completion in
                    // The 6.0 path (step 3, commit 3.5): its file opens off the main thread; drawn once it is open.
                    await shown.waitUntilOpen()
                    if let error = await MainActor.run(body: { shown.engine?.openFailureError(domain: "ConversationManager") }) {
                        throw error
                    }
                    let image = await withCheckedContinuation { cont in Task { @MainActor in captureView.capture(controller: controller) { cont.resume(returning: $0) } } }
                    guard let png = image?.pngData() else { throw NSError() }
                    let exporter = DisposableExporter(data: png, name: "Exported-\(Int(Date().timeIntervalSince1970))-\(Int(preset.rawValue))".sanitizedFileName, pathExtension: "png", title: "Export Image")
                    await completion { exporter.run(anchor: view) }
                }
            }
        })

        let canGenerateTitle = chatModel.map { ModelManager.shared.modelCapabilities(identifier: $0).contains(.tool) } ?? false
        let automationMenu = UIMenu(title: String(localized: "Automation"), options: [.displayInline], children: [
            UIAction(title: String(localized: "Generate New Title"), image: UIImage(systemName: "arrow.clockwise"), attributes: canGenerateTitle ? [] : [.disabled]) { _ in
                Indicator.progress(title: "Generating New Title", controller: controller) { completion in
                    let opened = await MainActor.run { ConversationSessionManager.shared.session(for: conv.id) }
                    // The 6.0 path (step 3, commit 3.5): its file opens off the main thread; read once it is open.
                    await opened.waitUntilOpen()
                    if let error = await MainActor.run(body: { opened.engine?.openFailureError(domain: "ConversationManager") }) {
                        throw error
                    }
                    let metadata = await opened.generateConversationMetadata()
                    await completion {
                        if let metadata { ConversationManager.shared.applyMetadata(metadata, to: conv.id, isAutomatic: false) }
                        else { Indicator.present(title: "Unable to generate title", preset: .error, referencingView: view) }
                    }
                }
            },
        ])

        var managementGroup: [UIMenuElement] = [
            UIAction(title: conv.isFavorite ? String(localized: "Unfavorite") : String(localized: "Favorite"), image: UIImage(systemName: conv.isFavorite ? "star.slash" : "star")) { _ in
                ConversationManager.shared.editConversation(identifier: conv.id) { $0.update(\.isFavorite, to: !conv.isFavorite) }
            },
        ]

        if !isEmpty {
            managementGroup.append(UIMenu(options: [.displayInline], children: [saveImageMenu, exportDocumentMenu]))
            managementGroup.append(UIMenu(options: [.displayInline], children: [
                UIAction(title: String(localized: "Compress to New Chat"), image: UIImage(systemName: "arrow.down.doc")) { _ in
                    confirmWithModel(title: "Compress to New Chat", message: { "This will use \($0) compress the current conversation into a short summary and create a new chat with it. The original conversation will remain unchanged." }, confirmTitle: "Compress") { model in
                        Indicator.progress(title: "Compressing", controller: controller) { completion in
                            let result = await withCheckedContinuation { cont in
                                ConversationManager.shared.compressConversation(identifier: conv.id, model: model) { ChatSelection.shared.select($0, options: [.collapseSidebar]) } completion: { cont.resume(returning: $0) }
                            }
                            _ = try result.get()
                            await completion { Indicator.present(title: "Conversation Compressed", preset: .done, referencingView: view) }
                        }
                    }
                },
                UIAction(title: String(localized: "Generate Chat Template"), image: UIImage(systemName: "wind"), attributes: ChatTemplateManager.modelSupportsToolCalls(chatModel) ? [] : [.disabled]) { _ in
                    confirmWithModel(title: "Generate Chat Template", message: { "This will extract your requests from the current conversation using \($0) and save it as a template for later use. This may take some time." }, confirmTitle: "Generate") { model in
                        Indicator.progress(title: "Generating Template", controller: controller) { completion in
                            let result = await withCheckedContinuation { cont in ChatTemplateManager.shared.createTemplateFromConversation(conv, model: model) { cont.resume(returning: $0) } }
                            let template = try result.get()
                            await completion {
                                ChatTemplateManager.shared.addTemplate(template)
                                controller.presentConfirmation(title: "Template Generated", message: "Template \(template.name) has been successfully generated and saved.", cancelTitle: "OK", confirmTitle: "Edit") {
                                    let setting = SettingController()
                                    SettingController.setNextEntryPage(.chatTemplateEditor(templateIdentifier: template.id))
                                    controller.present(setting, animated: true)
                                }
                            }
                        }
                    }
                },
                UIAction(title: String(localized: "Duplicate"), image: UIImage(systemName: "doc.on.doc")) { _ in
                    if let id = ConversationManager.shared.duplicateConversation(identifier: conv.id) { ChatSelection.shared.select(id, options: [.collapseSidebar]) }
                },
            ]))
        }

        if isEmpty {
            managementGroup.append(UIAction(title: String(localized: "Delete"), image: UIImage(systemName: "trash"), attributes: .destructive) { _ in deleteAndSelectFirst() })
        } else {
            var deleteChildren: [UIMenuElement] = []
            if !conv.icon.isEmpty {
                deleteChildren.append(UIAction(title: String(localized: "Delete Icon"), image: UIImage(systemName: "trash"), attributes: .destructive) { _ in
                    ConversationManager.shared.editConversation(identifier: conv.id) { $0.update(\.icon, to: .init()) }
                })
            }
            deleteChildren.append(UIAction(title: String(localized: "Delete Conversation"), image: UIImage(systemName: "trash"), attributes: .destructive) { _ in deleteAndSelectFirst() })
            managementGroup.append(UIMenu(title: String(localized: "Delete"), options: [.displayInline], children: deleteChildren))
        }

        if isFailedReadOnly {
            var readOnlyChildren: [UIMenuElement] = []
            if !isEmpty {
                readOnlyChildren.append(UIMenu(title: dateFormatter.string(from: conv.creation), options: [.displayInline], children: [saveImageMenu, exportDocumentMenu]))
            }
            readOnlyChildren.append(UIMenu(options: [.displayInline], children: [
                UIAction(title: String(localized: "Delete Conversation"), image: UIImage(systemName: "trash"), attributes: .destructive) { _ in deleteAndSelectFirst() },
            ]))
            return UIMenu(options: [.displayInline], children: readOnlyChildren)
        }

        let management = UIMenu(title: String(localized: "Other"), image: UIImage(systemName: "ellipsis.circle"), options: managementGroup.count <= 3 ? .displayInline : [], children: managementGroup)
        var finalChildren: [UIMenuElement] = []
        if let running = openedSession ?? cachedSession, running.currentTask != nil {
            finalChildren.append(UIMenu(options: [.displayInline], children: [
                UIAction(title: String(localized: "Terminate"), image: UIImage(systemName: "stop.circle"), attributes: [.destructive]) { _ in running.cancelCurrentTask {} },
            ]))
        }
        finalChildren.append(mainMenu)
        if !isEmpty { finalChildren.append(automationMenu) }
        if !management.children.isEmpty { finalChildren.append(management) }
        return UIMenu(options: [.displayInline], children: finalChildren)
    }
}

enum RewriteAction: String, CaseIterable, Hashable {
    case summarize, moreDetails, makeProfessional, makeFriendly, listKeyPointes, drawTable

    private var descriptor: (title: String, icon: String, prompt: String) {
        switch self {
        case .summarize: (String(localized: "Summarize"), "text.quote", String(localized: "Please summarize the following content in a concise and clear manner."))
        case .moreDetails: (String(localized: "Add More Details"), "plus.square", String(localized: "Please add more details and expand on the following content to provide additional information and context."))
        case .makeProfessional: (String(localized: "Make Professional"), "person.crop.circle.badge.checkmark", String(localized: "Please rewrite the following content in a more professional tone, using formal language and appropriate terminology."))
        case .makeFriendly: (String(localized: "Make Friendly"), "person.crop.circle.badge.questionmark", String(localized: "Please rewrite the following content in a more friendly and approachable tone, making it easy to understand and engaging."))
        case .listKeyPointes: (String(localized: "List Key Points"), "list.bullet", String(localized: "Please list the key points from the following content in bullet points or a numbered list for clarity."))
        case .drawTable: (String(localized: "Draw Table"), "tablecells", String(localized: "Please organize the following content into a table, clearly labeling each column and row for easy reference."))
        }
    }

    var title: String { descriptor.title }
    var icon: UIImage? { UIImage(systemName: descriptor.icon) }
    var prompt: String { descriptor.prompt }

    func send(to session: ConversationSession, message: Message.ID, bindView: MessageListView) {
        guard let model = session.models.chat else {
            bindView.parentViewController?.presentNotice(title: "Model Not Available", message: "Please select a model to rewrite this message.")
            return
        }
        guard let controller = bindView.parentViewController, let message = session.message(for: message) else { return assertionFailure() }
        let messageBody: [ChatRequestBody.Message] = [
            .system(content: .text(prompt + ConversationManager.markdownOutputGuidelines)),
            .user(content: .text(String(localized: "Please rewrite accordingly"))),
            .user(content: .text(message.document), name: String(localized: "Original Message")),
        ]
        Indicator.progress(title: "Rewriting Message", controller: controller) { completionHandler in
            let original = message.document
            let stream = try await ModelManager.shared.streamingInfer(with: model, input: messageBody, failsOnCollectedErrors: true)
            var rewritten = ""
            do {
                rewritten = try await Self.show(stream, in: message, of: session)
                guard rewritten.nilIfEmpty != nil else { throw NSError.localized(String(localized: "No response from model."), domain: "Inference Service") }
            } catch {
                await Self.change(in: session) {
                    message.update(\.document, to: original)
                    session.notifyMessagesDidChange(scrolling: false)
                }
                if session.engine == nil { session.save() }
                throw error
            }
            if let engine = session.engine {
                // The 6.0 path (review item 9): the rewritten text is an edit of the message (a context_edit record);
                // what streamed in was only shown.
                let id = message.objectId
                await MainActor.run { _ = message.update(\.document, to: original) }
                await completionHandler { engine.applyRewrite(id, text: rewritten) }
                return
            }
            session.save()
            await completionHandler { session.notifyMessagesDidChange(scrolling: false) }
        }
    }

    /// Shows the rewritten text in the message's row as it streams in, and returns it whole.
    static func show(_ stream: AsyncThrowingStream<ChatResponseChunk, Error>, in message: Message, of session: ConversationSession) async throws -> String {
        var rewritten = ""
        for try await resp in stream {
            var shown: String?
            if case let .text(value) = resp {
                rewritten += value
                shown = rewritten
            }
            await change(in: session) {
                if let shown { message.update(\.document, to: shown) }
                session.notifyMessagesDidChange(scrolling: false)
            }
        }
        return rewritten
    }

    /// Changes the row being rewritten. On the 6.0 path its rows change on the main thread only, where the message list
    /// copies them (review of commit 8, M1): a row changed here, off it, while the list copies it is the crash of a
    /// streaming reply of commit 7 (A2). Today's path changes it where the rewrite runs, as today.
    private static func change(in session: ConversationSession, _ body: @escaping () -> Void) async {
        if session.engine != nil { await MainActor.run { body() } } else { body() }
    }
}
