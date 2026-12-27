import AlertController
import ListViewKit
import Litext
import MarkdownView
import Storage
import UIKit

extension MessageListView {
    private func makeRow<Row: MessageListRowView, Payload>(
        _ type: Row.Type,
        match: @escaping @MainActor (Entry) -> Payload?,
        height: @escaping @MainActor (MessageListView, Payload, CGFloat) -> CGFloat,
        configure: @escaping @MainActor (MessageListView, Row, Payload) -> Void,
    ) -> ListRow<Entry, Row> {
        ListRow(type)
            .when { match($0) != nil }
            .height { [weak self] entry, context in
                guard let self, let payload = match(entry) else { return 0 }
                return rowHeight(inListWidth: context.width) { height(self, payload, $0) }
            }
            .configure { [weak self] row, entry, _ in
                guard let self, let payload = match(entry) else { return }
                prepare(row, for: entry)
                configure(self, row, payload)
            }
    }

    func registerRows() {
        listView.rows {
            makeRow(
                UserMessageView.self,
                match: { if case let .userContent(_, message, attachments) = $0 { (message, attachments) } else { nil } },
                height: { list, p, w in
                    UserMessageView.height(for: p.0, attachments: p.1, containerWidth: w, theme: list.theme, attachmentHeightLimit: list.attachmentPreviewHeightLimit, displayScale: list.attachmentDisplayScale)
                },
                configure: { list, row, p in
                    list.applyAttachmentLimits(to: row)
                    row.attachmentMenuContext = list.attachmentMenuContext(for: p.0.id)
                    row.show(p.0, attachments: p.1)
                },
            )
            makeRow(
                ActivitySummaryView.self,
                match: { if case let .activity(summary) = $0 { summary } else { nil } },
                height: { list, s, w in ActivitySummaryView.height(for: s, font: list.theme.fonts.body, stepFont: list.theme.fonts.footnote, width: w) },
                configure: { list, row, s in
                    row.show(s)
                    row.onOpenTrace = { [weak list] in list?.presentTrace(for: s.id) }
                },
            )
            makeRow(
                ToolAttachmentsView.self,
                match: { if case let .toolAttachments(id, attachments) = $0 { (id, attachments) } else { nil } },
                height: { list, p, w in
                    ToolAttachmentsView.height(for: p.1, containerWidth: w, attachmentHeightLimit: list.attachmentPreviewHeightLimit, displayScale: list.attachmentDisplayScale)
                },
                configure: { list, row, p in
                    list.applyAttachmentLimits(to: row)
                    row.attachmentMenuContext = list.attachmentMenuContext(for: p.0)
                    row.show(p.1, for: p.0)
                },
            )
            makeRow(
                ErrorMessageView.self,
                match: { if case let .error(_, message, description) = $0, message.notice == nil { description } else { nil } },
                height: { list, _, _ in ErrorMessageView.height(font: list.theme.fonts.body) },
                configure: { list, row, description in
                    row.show(description)
                    row.onOpenDetails = { [weak list] view, rect in list?.presentErrorDetails(description, from: view, at: rect) }
                },
            )
            makeRow(
                SubscriptionNoticeView.self,
                match: { if case let .error(_, message, _) = $0 { message.notice } else { nil } },
                height: { list, notice, width in SubscriptionNoticeView.height(for: notice, theme: list.theme, width: width) },
                configure: { list, row, notice in
                    row.show(notice)
                    row.onAction = { [weak list] in if let controller = list?.parentViewController { notice.act(from: controller) } }
                },
            )
            ListRow(AiMessageView.self)
                .when { if case .aiContent = $0 { true } else { false } }
                .height { [weak self] entry, context in
                    guard let self, case let .aiContent(_, message, attachments) = entry else { return 0 }
                    return aiRowHeight(for: message, attachments: attachments, of: entry, inListWidth: context.width, buildsRow: context.willMount)
                }
                .prepare { [weak self] entry, context in
                    guard let self, case let .aiContent(_, message, attachments) = entry else { return false }
                    return prepareAiRow(for: message, attachments: attachments, of: entry, inListWidth: context.width)
                }
                .configure { [weak self] row, entry, _ in
                    guard let self, case let .aiContent(messageID, message, attachments) = entry else { return }
                    prepare(row, for: entry)
                    applyAttachmentLimits(to: row)
                    row.attachmentMenuContext = attachmentMenuContext(for: messageID)
                    let package = message.content.isEmpty ? nil : markdownPackageCache.package(for: message, theme: theme)
                    row.setMarkdownPackage(package, for: messageID, isStreaming: message.isStreaming)
                    row.setAttachments(attachments.items, for: messageID)
                    row.setPreviousVersionCount(message.previousVersionCount, isStreaming: message.isStreaming)
                    row.onOpenPreviousVersions = { [weak self] in self?.presentPreviousVersions(for: messageID) }
                    row.markdownView.linkHandler = { [weak self, weak row] link, range, location in
                        if let self, let row { handleLinkTapped(link, in: range, at: row.convert(location, to: self)) }
                    }
                    row.markdownView.codePreviewHandler = { [weak self] lang, code in
                        self?.presentAndReturnDetailCodeController(code: code, language: lang, title: String(localized: "Code Viewer"))
                    }
                }
            makeRow(
                AiMessageView.self,
                match: { if case let .previousVersions(id, count) = $0 { (id, count) } else { nil } },
                height: { list, p, _ in AiMessageView.previousVersionsFooterHeight(count: p.1, isStreaming: false, font: list.theme.fonts.body) },
                configure: { list, row, p in
                    row.setMarkdownPackage(nil, for: p.0, isStreaming: false)
                    row.setPreviousVersionCount(p.1, isStreaming: false)
                    row.onOpenPreviousVersions = { [weak list] in list?.presentPreviousVersions(for: p.0) }
                },
            )
            makeRow(
                HintMessageView.self,
                match: { if case let .hint(_, content) = $0 { content } else { nil } },
                height: { list, content, width in HintMessageView.height(for: content, font: list.theme.fonts.footnote, width: width) },
                configure: { _, row, content in row.text = content },
            )
            makeRow(
                ActivityReportingView.self,
                match: { if case let .activityReporting(content) = $0 { content } else { nil } },
                height: { list, _, _ in ActivityReportingView.height(font: list.theme.fonts.body) },
                configure: { _, row, content in row.text = content },
            )
        }
    }

    func aiRowHeight(
        for message: MessageRepresentation, attachments: Attachments = .init(items: []),
        of entry: Entry, inListWidth listWidth: CGFloat, buildsRow: Bool,
    ) -> CGFloat {
        let footer = AiMessageView.previousVersionsFooterHeight(count: message.previousVersionCount, isStreaming: message.isStreaming, font: theme.fonts.body)
        let hasText = !message.content.isEmpty
        return rowHeight(inListWidth: listWidth) { width in
            let textHeight: CGFloat
            if hasText {
                let height = heightOnOwnRow(of: message, attachments: attachments, entry: entry, width: width, buildsRow: buildsRow)
                    ?? markdownSizingViewPool.view(for: message, theme: theme) { markdownPackageCache.package(for: message, theme: theme) }.boundingSize(for: width).height
                textHeight = ceil(height)
            } else {
                textHeight = 0
            }
            let att = AiMessageView.attachmentSectionHeight(
                for: attachments.items, hasText: hasText, width: width,
                attachmentHeightLimit: attachmentPreviewHeightLimit, displayScale: attachmentDisplayScale,
            )
            return textHeight + att.gap + ceil(att.height) + footer
        }
    }

    private func heightOnOwnRow(of message: MessageRepresentation, attachments: Attachments, entry: Entry, width: CGFloat, buildsRow: Bool) -> CGFloat? {
        guard !message.isStreaming, !message.content.isEmpty else { return nil }
        let package = markdownPackageCache.package(for: message, theme: theme)
        if let row = listView.row(for: entry.id) { return (row as? AiMessageView)?.contentHeight(showing: package, width: width) }
        guard buildsRow, let registration = listView.registrationIndex(for: entry) else { return nil }
        let row = makeAiRow(showing: package, attachments: attachments, for: message)
        listView.keep(row, for: entry.id, registration: registration)
        return row.contentHeight(showing: package, width: width)
    }

    private func makeAiRow(showing package: MarkdownContent, attachments: Attachments, for message: MessageRepresentation) -> AiMessageView {
        let row = AiMessageView()
        row.theme = theme
        applyAttachmentLimits(to: row)
        row.setMarkdownPackage(package, for: message.id, isStreaming: false)
        row.setAttachments(attachments.items, for: message.id)
        row.setPreviousVersionCount(message.previousVersionCount, isStreaming: false)
        return row
    }

    func prepareAiRow(
        for message: MessageRepresentation, attachments: Attachments = .init(items: []),
        of entry: Entry, inListWidth listWidth: CGFloat,
    ) -> Bool {
        guard !message.isStreaming, !message.content.isEmpty else { return false }
        let width = max(0, listWidth - MessageListView.listRowInsets(for: listWidth).horizontal)
        guard width > 0 else { return false }
        let package = markdownPackageCache.package(for: message, theme: theme)
        guard let row = listView.row(for: entry.id) else {
            guard let registration = listView.registrationIndex(for: entry) else { return false }
            listView.keep(makeAiRow(showing: package, attachments: attachments, for: message), for: entry.id, registration: registration)
            return true
        }
        guard let row = row as? AiMessageView, row.typesetWidth != width else { return false }
        _ = row.contentHeight(showing: package, width: width)
        return false
    }

    private func rowHeight(inListWidth listWidth: CGFloat, content: (CGFloat) -> CGFloat) -> CGFloat {
        let insets = MessageListView.listRowInsets(for: listWidth)
        let width = max(0, listWidth - insets.horizontal)
        return width > 0 ? content(width) + insets.bottom : 0
    }

    // Render from the layer tree so tiled replies (>4096pt) include all text.
    static func image(ofRow rowView: UIView) -> UIImage {
        UIGraphicsImageRenderer(bounds: rowView.bounds).image { rowView.layer.render(in: $0.cgContext) }
    }

    private func prepare(_ rowView: MessageListRowView, for entry: Entry) {
        rowView.theme = theme
        rowView.contextMenuProvider = { [weak self, weak rowView] pointInRow in
            guard let self, let rowView else { return nil }
            let pointInList = listView.convert(pointInRow, from: rowView.contentView)
            return hasActivatedEventOnLabel(location: pointInList) ? nil : contextMenu(for: entry, referenceView: rowView)
        }
        if session != nil {
            rowView.accessibilityCustomActions = accessibilityCustomActions(for: entry)
        } else {
            rowView.accessibilityCustomActions = nil
        }
    }

    private func hasActivatedEventOnLabel(location: CGPoint) -> Bool {
        var active = false
        listView.walkDescendants { view in
            guard let label = view as? TextLabelView, label.selectionRange != nil else { return false }
            if label.selectionContains(location, from: listView) {
                active = true
                return true
            }
            label.clearSelection()
            return false
        }
        return active
    }

    func contextMenu(for entry: Entry, referenceView: UIView?) -> UIMenu? {
        guard let resolved = MessageMenuExecutor.subjectAndFacts(for: entry, in: self) else {
            return nil
        }
        if let referenceView, let messageID = referenceMessageID(for: entry) {
            lastContextMenuReference = (messageID, WeakViewBox(referenceView))
        }
        messageMenuHost.place = resolved.place
        let plan = MenuPlanner.plan(
            subject: resolved.subject,
            place: resolved.place,
            surface: .contextMenu,
            facts: resolved.facts,
        )
        guard !plan.isEmpty else { return nil }
        return messageMenuHost.makeRenderer(for: resolved.subject).menu(for: plan)
    }

    func accessibilityCustomActions(for entry: Entry) -> [UIAccessibilityCustomAction] {
        guard let resolved = MessageMenuExecutor.subjectAndFacts(for: entry, in: self) else {
            return []
        }
        messageMenuHost.place = resolved.place
        return messageMenuHost.accessibilityCustomActions(
            for: resolved.subject,
            facts: resolved.facts,
        )
    }

    func findRichEditor() -> RichEditorView? {
        if let chatView = ancestor(of: ChatView.self) {
            return chatView.editor
        }
        var editor: RichEditorView?
        window?.walkDescendants { view in
            guard let found = view as? RichEditorView else { return false }
            editor = found
            return true
        }
        return editor
    }

    func resolvedReferenceView(for messageID: Message.ID, entryID: String) -> UIView? {
        if let cached = lastContextMenuReference, cached.id == messageID, let view = cached.view.view {
            return view
        }
        return listView.rowView(for: entryID)
    }

    func attachmentMenuContext(for messageID: Message.ID) -> MessageAttachmentMenuContext {
        let isReadOnly = MessageMenuExecutor.isSessionReadOnly(session)
        let conversationID = session?.id ?? ""
        return MessageAttachmentMenuContext(
            messageID: messageID,
            conversationID: conversationID,
            isFailedMigrationReadOnly: isReadOnly,
            onAddToInput: { [weak self] item in
                guard let self,
                      !MessageMenuExecutor.isSessionReadOnly(session),
                      let editor = findRichEditor()
                else { return }
                if item.type == .text, item.isTruncated {
                    let expectedStorageID = editor.storage.id
                    Task { @MainActor [weak self, weak editor] in
                        guard let self, let editor,
                              editor.storage.id == expectedStorageID,
                              !MessageMenuExecutor.isSessionReadOnly(session)
                        else { return }
                        let resolution: FDConvSession.ConversationFileResolution = if let engine = session?.engine {
                            await engine.resolveConversationFile(for: item)
                        } else {
                            .missing
                        }
                        guard editor.storage.id == expectedStorageID,
                              !MessageMenuExecutor.isSessionReadOnly(session)
                        else { return }
                        switch resolution {
                        case let .available(url):
                            let staged = await Task.detached(priority: .userInitiated) {
                                try? LargeTextAttachmentStaging.stageCopy(of: url, preferredName: item.name)
                            }.value
                            guard editor.storage.id == expectedStorageID,
                                  !MessageMenuExecutor.isSessionReadOnly(session)
                            else {
                                LargeTextAttachmentStaging.removeIfUnreferenced(staged)
                                return
                            }
                            if editor.importMessageAttachment(item, preStagedFileName: staged, skipSyncOriginalLookup: true) != nil {
                                Indicator.present(title: "Added", preset: .done, referencingView: self)
                            } else {
                                LargeTextAttachmentStaging.removeIfUnreferenced(staged)
                            }
                        case .notDownloaded:
                            parentViewController?.presentSimpleAlert(
                                title: "Downloading Conversation",
                                message: "This conversation is downloading from iCloud. Please try again shortly.",
                            )
                        case .missing:
                            let staged = await Task.detached(priority: .userInitiated) { () -> String? in
                                guard let existing = LargeTextAttachmentStaging.existingFileURL(for: item.stagedFileName) else { return nil }
                                return try? LargeTextAttachmentStaging.stageCopy(of: existing, preferredName: item.name)
                            }.value
                            guard editor.storage.id == expectedStorageID,
                                  !MessageMenuExecutor.isSessionReadOnly(session)
                            else {
                                LargeTextAttachmentStaging.removeIfUnreferenced(staged)
                                return
                            }
                            if editor.importMessageAttachment(item, preStagedFileName: staged, skipSyncOriginalLookup: true) != nil {
                                Indicator.present(title: "Added", preset: .done, referencingView: self)
                            } else {
                                LargeTextAttachmentStaging.removeIfUnreferenced(staged)
                            }
                        }
                    }
                    return
                }
                if editor.importMessageAttachment(item) != nil {
                    Indicator.present(title: "Added", preset: .done, referencingView: self)
                }
            },
            findFile: { [weak self] in await self?.session?.engine?.lookAgain(for: $0, of: messageID) ?? .here(nil) },
            resolveConversationFile: { [weak self] in await self?.session?.engine?.resolveConversationFile(for: $0) ?? .missing },
            viewControllerProvider: { [weak self] in self?.parentViewController },
        )
    }

    private func referenceMessageID(for entry: Entry) -> Message.ID? {
        switch entry {
        case let .userContent(id, _, _), let .aiContent(id, _, _), let .error(id, _, _), let .toolAttachments(id, _):
            return id
        default:
            return nil
        }
    }

    private func presentErrorDetails(_ details: String, from sourceView: UIView, at sourceRect: CGRect) {
        guard let parentViewController, parentViewController.presentedViewController == nil else { return }
        parentViewController.present(ErrorDetailController(details: details, sourceView: sourceView, sourceRect: sourceRect), animated: true)
    }

    private func presentPreviousVersions(for messageID: Message.ID) {
        guard let message = session.message(for: messageID) else { return }
        let versions = session.previousVersions(of: message)
        guard !versions.isEmpty else { return }
        // A look at what was there: its menus change nothing, so they do not add to the input either.
        var context = attachmentMenuContext(for: messageID)
        context.onAddToInput = nil
        context.findFile = { [weak self] in await self?.session?.engine?.lookAgain(for: $0, inVersionsOf: messageID) ?? .here(nil) }
        let controller = PreviousVersionsController(versions: versions, theme: theme, attachmentMenuContext: context) { [weak self] in
            self?.session.restorePreviousVersion(id: $0, for: messageID)
        }
        let initial = session.versionAttachments(for: messageID) { [weak controller] loaded in
            controller?.updateAttachments(loaded)
        }
        if !initial.isEmpty { controller.updateAttachments(initial) }
        presentModal(controller, closeButton: true)
    }

    private func presentTrace(for summaryID: String) {
        guard let summary = currentSummary(withID: summaryID) else { return }
        let controller = TraceController(summary: summary) { [weak self] id in
            guard let self, let message = session.message(for: id) else { return nil }
            return session.decodeToolRequestFromToolMessage(message)?.args
        }
        openTrace = controller
        presentModal(controller, closeButton: true)
    }

    private func currentSummary(withID id: String) -> ActivitySummary? {
        for case let .activity(summary) in entries where summary.id == id { return summary }
        return nil
    }

    func updateOpenTrace() {
        if let openTrace, let summary = currentSummary(withID: openTrace.summaryID) { openTrace.show(summary) }
    }

    private func presentModal(_ controller: UIViewController, closeButton: Bool = false, fixedSize: Bool = false) {
        if closeButton {
            let close = UIBarButtonItem.duoItem(
                title: String(localized: "Close"),
                symbol: "xmark",
                accessibilityLabel: String(localized: "Close"),
                priority: .high,
                primaryAction: UIAction { [weak controller] _ in
                    controller?.navigationController?.dismiss(animated: true)
                },
            )
            controller.navigationItem.leftBarButtonItem = close
        }
        parentViewController?.presentOnTop(Self.modalHolder(for: controller, fixedSize: fixedSize), animated: true)
    }

    static func modalHolder(for controller: UIViewController, fixedSize: Bool) -> UIViewController {
        #if targetEnvironment(macCatalyst)
            let nav = UINavigationController(rootViewController: controller)
            if fixedSize { nav.view.backgroundColor = .background }
            let holder = AlertBaseController(rootViewController: nav, preferredWidth: 555, preferredHeight: 555)
            holder.shouldDismissWhenTappedAround = true
            holder.shouldDismissWhenEscapeKeyPressed = true
        #else
            let holder = FadeBarNavigationController(rootViewController: controller)
            if fixedSize {
                holder.pinnedPreferredContentSize = CGSize(width: 555, height: 555)
                holder.modalTransitionStyle = .coverVertical
                holder.view.backgroundColor = .background
            }
            holder.modalPresentationStyle = .formSheet
        #endif
        return holder
    }

    @discardableResult
    func presentAndReturnDetailCodeController(code: NSAttributedString, language: String?, title: String) -> UIViewController {
        let controller: UIViewController = language?.lowercased() == "html"
            ? HTMLPreviewController(content: code.string)
            : CodeEditorController(language: language, text: code.string).with { $0.title = title }
        presentModal(controller, fixedSize: true)
        return controller
    }
}
