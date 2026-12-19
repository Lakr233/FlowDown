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
                    row.attachmentHeightLimit = list.attachmentPreviewHeightLimit
                    row.displayScale = list.attachmentDisplayScale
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
                    row.attachmentHeightLimit = list.attachmentPreviewHeightLimit
                    row.displayScale = list.attachmentDisplayScale
                    row.show(p.1, for: p.0)
                },
            )
            makeRow(
                ErrorMessageView.self,
                match: { if case let .error(_, _, description) = $0 { description } else { nil } },
                height: { list, _, _ in ErrorMessageView.height(font: list.theme.fonts.body) },
                configure: { list, row, description in
                    row.show(description)
                    row.onOpenDetails = { [weak list] view, rect in list?.presentErrorDetails(description, from: view, at: rect) }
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
                    row.attachmentHeightLimit = attachmentPreviewHeightLimit
                    row.displayScale = attachmentDisplayScale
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
        row.attachmentHeightLimit = attachmentPreviewHeightLimit
        row.displayScale = attachmentDisplayScale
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

    private var attachmentPreviewHeightLimit: CGFloat { max(120, ((window?.windowScene?.screen.bounds.height ?? 800) * 0.3).rounded()) }
    private var attachmentDisplayScale: CGFloat { window?.windowScene?.screen.scale ?? traitCollection.displayScale }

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
        switch entry {
        case let .userContent(id, rep, _), let .aiContent(id, rep, _), let .error(id, rep, _):
            buildMenu(for: id, representation: rep, referenceView: referenceView)
        case .toolAttachments:
            buildToolAttachmentsMenu(referenceView: referenceView)
        default: nil
        }
    }

    private func buildToolAttachmentsMenu(referenceView: UIView?) -> UIMenu {
        UIMenu(children: [
            UIAction(title: String(localized: "Copy as Image"), image: UIImage(systemName: "text.below.photo")) { [weak self] _ in
                guard let self, let rowView = referenceView else { return }
                UIPasteboard.general.image = Self.image(ofRow: rowView)
                Indicator.present(title: "Copied", preset: .done, referencingView: self)
            },
        ])
    }

    private func presentErrorDetails(_ details: String, from sourceView: UIView, at sourceRect: CGRect) {
        guard let parentViewController, parentViewController.presentedViewController == nil else { return }
        parentViewController.present(ErrorDetailController(details: details, sourceView: sourceView, sourceRect: sourceRect), animated: true)
    }

    private func presentPreviousVersions(for messageID: Message.ID) {
        guard let message = session.message(for: messageID) else { return }
        let versions = session.previousVersions(of: message)
        guard !versions.isEmpty else { return }
        let controller = PreviousVersionsController(versions: versions, theme: theme) { [weak self] in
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
            let close = UIBarButtonItem(image: UIImage(systemName: "xmark"), primaryAction: UIAction { [weak controller] _ in
                controller?.navigationController?.dismiss(animated: true)
            })
            close.accessibilityLabel = String(localized: "Close")
            controller.navigationItem.leftBarButtonItem = close
        }
        #if targetEnvironment(macCatalyst)
            let nav = UINavigationController(rootViewController: controller)
            if fixedSize { nav.view.backgroundColor = .background }
            let holder = AlertBaseController(rootViewController: nav, preferredWidth: 555, preferredHeight: 555)
            holder.shouldDismissWhenTappedAround = true
            holder.shouldDismissWhenEscapeKeyPressed = true
        #else
            let holder = FadeBarNavigationController(rootViewController: controller)
            if fixedSize {
                holder.preferredContentSize = CGSize(width: 555, height: 555 - holder.navigationBar.frame.height)
                holder.modalTransitionStyle = .coverVertical
                holder.view.backgroundColor = .background
            }
            holder.modalPresentationStyle = .formSheet
        #endif
        parentViewController?.present(holder, animated: true)
    }

    private func buildMenu(for messageIdentifier: Message.ID, representation: MessageRepresentation, referenceView: UIView?) -> UIMenu {
        func action(_ title: String, icon: String, destructive: Bool = false, handler: @escaping () -> Void) -> UIAction {
            UIAction(title: title, image: UIImage(systemName: icon), attributes: destructive ? .destructive : []) { _ in handler() }
        }
        var retryActions: [UIAction] = []
        if let message = session.message(for: messageIdentifier) {
            if (message.role == .user || message.role == .assistant), session.nearestUserMessage(beforeOrEqual: messageIdentifier) != nil {
                retryActions.append(action(String(localized: "Retry"), icon: "arrow.clockwise") { [weak self] in
                    self?.session.retry(byClearAfter: messageIdentifier)
                })
            }
            if message.role == .user {
                var editor: RichEditorView?
                window?.walkDescendants { view in
                    guard let found = view as? RichEditorView else { return false }
                    editor = found
                    return true
                }
                if let editor {
                    retryActions.append(action(String(localized: "Redo (Edit)"), icon: "arrow.clockwise") { [weak self] in
                        guard let self else { return }
                        let attachments = session.attachments(for: messageIdentifier).compactMap(\.editorAttachment).map {
                            RichEditorView.Object.Attachment(type: $0.type, name: $0.name, previewImage: $0.previewImage, imageRepresentation: $0.imageRepresentation, textRepresentation: $0.textRepresentation, storageSuffix: $0.storageSuffix)
                        }
                        editor.refill(withText: message.document, attachments: attachments)
                        session.noteResending(messageIdentifier)
                        session.deleteCurrentAndAfter(messageIdentifier: messageIdentifier)
                        Task { @MainActor in editor.focus() }
                    })
                }
            }
        }
        let hasText = !representation.content.isEmpty
        var topLevel: [UIMenuElement] = [
            UIMenu(options: [.displayInline], children: retryActions),
        ]
        if hasText {
            let rewriteActions = RewriteAction.allCases.map { rewrite in
                UIAction(title: rewrite.title, image: rewrite.icon) { [weak self] _ in
                    if let self { rewrite.send(to: session, message: messageIdentifier, bindView: self) }
                }
            }
            topLevel.append(UIMenu(options: [.displayInline], children: [
                action(String(localized: "Copy"), icon: "doc.on.doc") {
                    UIPasteboard.general.string = representation.content
                    Indicator.present(title: "Copied", preset: .done, referencingView: self)
                },
                action(String(localized: "View Raw"), icon: "eye") { [weak self] in
                    self?.presentAndReturnDetailCodeController(code: .init(string: representation.content), language: "markdown", title: String(localized: "Raw Content"))
                },
            ]))
            topLevel.append(UIMenu(title: String(localized: "Rewrite"), image: UIImage(systemName: "arrow.uturn.left"), children: rewriteActions))
        }
        var moreSections: [UIMenuElement] = [
            UIMenu(title: String(localized: "More"), options: [.displayInline], children: [
                action(String(localized: "Copy as Image"), icon: "text.below.photo") { [weak self] in
                    guard let self, let rowView = referenceView else { return }
                    UIPasteboard.general.image = Self.image(ofRow: rowView)
                    Indicator.present(title: "Copied", preset: .done, referencingView: self)
                },
            ]),
        ]
        if hasText {
            moreSections.append(UIMenu(options: [.displayInline], children: [
                action(String(localized: "Edit"), icon: "pencil") { [weak self] in
                    let viewer = self?.presentAndReturnDetailCodeController(code: .init(string: representation.content), language: "markdown", title: String(localized: "Edit"))
                    guard let viewer = viewer as? CodeEditorController else {
                        assertionFailure()
                        return
                    }
                    viewer.collectEditedContent { [weak self] text in
                        Logger.ui.infoFile("edited \(messageIdentifier) content: \(text)")
                        self?.session?.update(messageIdentifier: messageIdentifier, content: text)
                    }
                },
                action(String(localized: "Share"), icon: "doc.on.doc") { [weak self] in
                    guard let self else { return }
                    DisposableExporter(data: Data(representation.content.utf8), pathExtension: "txt").run(anchor: referenceView ?? self, mode: .text)
                },
            ]))
        }
        moreSections.append(UIMenu(options: [.displayInline], children: [
            action(String(localized: "Delete"), icon: "trash", destructive: true) { [weak self] in
                self?.session.delete(messageIdentifier: messageIdentifier)
            },
            action(String(localized: "Delete w/ After"), icon: "trash", destructive: true) { [weak self] in
                self?.session?.deleteCurrentAndAfter(messageIdentifier: messageIdentifier)
            },
        ]))
        topLevel.append(UIMenu(title: String(localized: "More"), image: UIImage(systemName: "ellipsis.circle"), children: moreSections))
        return UIMenu(children: topLevel)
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
