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
        let messages = session.conversationMessages.map { m in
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

    @MainActor
    func menu(forConversation identifier: Conversation.ID?, view: UIView) -> UIMenu? {
        guard let controller = view.parentViewController,
              let conv = conversation(identifier: identifier)
        else { return nil }
        let host = MenuHost.makeConversationHost(
            viewController: controller,
            place: MenuPlace(screen: .sidebarRow),
            anchorViewProvider: { [weak view] in view },
        )
        let subject = MenuSubject.conversation(MenuConversationRef.from(conversation: conv))
        let facts = MenuFacts.forConversation(conv)
        let plan = MenuPlanner.plan(
            subject: subject,
            place: host.place,
            surface: .contextMenu,
            facts: facts,
        )
        guard !plan.isEmpty else { return nil }
        let renderer = MenuRenderer(
            deferredFactory: host.deferredFactory,
            imageProvider: host.imageProvider,
            perform: { item in
                host.execute(item, subject: subject)
            },
        )
        return renderer.menu(for: plan)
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
    var symbolName: String { descriptor.icon }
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
