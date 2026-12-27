import MarkdownParser
import MarkdownView
import UIKit

final class PreviousVersionsController: UIViewController {
    private static let outerPadding: CGFloat = 16
    private static let noticeHorizontalInset: CGFloat = 4
    private static let noticeBottomSpacing: CGFloat = 12
    private static let cardSpacing: CGFloat = 14
    private static let timestampFormatter = DateFormatter().with { $0.dateFormat = "yyyy-MM-dd HH:mm" }

    private let versions: [AssistantReplyVersion]
    private let theme: MarkdownTheme
    private let attachmentsForVersion: ((String) -> [AttachmentsBar.Item])?
    private let attachmentMenuContext: MessageAttachmentMenuContext?
    private var attachmentsByVersion: [String: [AttachmentsBar.Item]] = [:]
    private let onRestore: (String) -> Void
    private let scrollView = UIScrollView().with { $0.alwaysBounceVertical = true }
    private let cacheNoticeLabel = UILabel.chatLabel(
        text: String(localized: "Switching to a previous version invalidates the inference cache for this conversation."),
        font: .preferredFont(forTextStyle: .footnote), color: .secondaryLabel, lines: 0,
    )
    private var cards: [VersionCardView] = []
    private var lastLaidOutWidth: CGFloat = 0

    init(
        versions: [AssistantReplyVersion], theme: MarkdownTheme,
        attachmentsForVersion: ((String) -> [AttachmentsBar.Item])? = nil,
        attachmentMenuContext: MessageAttachmentMenuContext? = nil,
        onRestore: @escaping (String) -> Void,
    ) {
        self.versions = versions
        self.theme = theme
        self.attachmentsForVersion = attachmentsForVersion
        self.attachmentMenuContext = attachmentMenuContext
        self.onRestore = onRestore
        super.init(nibName: nil, bundle: nil)
    }
    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    func updateAttachments(_ map: [String: [AttachmentsBar.Item]]) {
        attachmentsByVersion.merge(map) { _, new in new }
        guard isViewLoaded else { return }
        for card in cards {
            if let items = attachmentsByVersion[card.versionID] {
                card.updateAttachments(items)
            }
        }
        relayoutCards(force: true)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Previous Versions")
        view.backgroundColor = .systemGroupedBackground
        view.addSubview(scrollView)
        setContentScrollView(scrollView)
        scrollView.addSubview(cacheNoticeLabel)
        for version in versions {
            let items = attachmentsByVersion[version.id] ?? attachmentsForVersion?(version.id) ?? []
            let card = VersionCardView(
                version: version, timestamp: Self.timestampFormatter.string(from: version.createdAt),
                theme: theme, attachments: items,
                onCopy: { [weak self] text in
                    guard let self else { return }
                    UIPasteboard.general.string = text
                    Indicator.present(title: "Copied", preset: .done, referencingView: view)
                },
                onRestore: { [weak self] id in
                    self?.onRestore(id)
                    self?.dismiss(animated: true)
                },
                onLayoutInvalidated: { [weak self] in self?.relayoutCards(force: true) },
            )
            if var context = attachmentMenuContext {
                context.messageID = version.id
                context.viewControllerProvider = { [weak self] in self }
                card.attachmentMenuContext = context
            }
            scrollView.addSubview(card)
            cards.append(card)
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        scrollView.frame = view.bounds
        relayoutCards(force: false)
    }

    private func relayoutCards(force: Bool) {
        let width = view.bounds.width
        guard width > 0, force || abs(width - lastLaidOutWidth) >= 0.5 else { return }
        lastLaidOutWidth = width
        let readable = view.readableContentGuide.layoutFrame
        let cardX = max(Self.outerPadding, readable.minX)
        let cardWidth = max(0, min(width - Self.outerPadding * 2, readable.width))
        guard cardWidth > 0 else { return }

        var y = Self.outerPadding
        let noticeWidth = max(0, cardWidth - Self.noticeHorizontalInset * 2)
        let noticeHeight = ceil(cacheNoticeLabel.sizeThatFits(CGSize(width: noticeWidth, height: .greatestFiniteMagnitude)).height)
        cacheNoticeLabel.frame = CGRect(x: cardX + Self.noticeHorizontalInset, y: y, width: noticeWidth, height: noticeHeight)
        y += noticeHeight + Self.noticeBottomSpacing
        for card in cards {
            let height = card.height(forWidth: cardWidth)
            card.frame = CGRect(x: cardX, y: y, width: cardWidth, height: height)
            card.setNeedsLayout()
            card.layoutIfNeeded()
            y += height + Self.cardSpacing
        }
        scrollView.contentSize = CGSize(width: width, height: max(y - Self.cardSpacing + Self.outerPadding, Self.outerPadding * 2))
    }
}

private final class VersionCardView: UIView {
    private static let padding: CGFloat = 16
    private static let sectionSpacing: CGFloat = 10
    private static let actionRowHeight: CGFloat = 36
    private static let attachmentPreviewHeightLimit: CGFloat = 180

    let versionID: String
    private let hasText: Bool
    private let onLayoutInvalidated: () -> Void
    private let timestampLabel = UILabel.chatLabel(font: .preferredFont(forTextStyle: .footnote), color: .secondaryLabel)
    private var thoughtsToggleButton: UIButton?
    private var thoughtsLabel: UILabel?
    private var showsThoughts = false
    private let markdownView = ChatMarkdownView()
    private let attachmentsView = MessageAttachmentsView().with {
        $0.alignment = .leading
        $0.previewHeightLimit = VersionCardView.attachmentPreviewHeightLimit
        $0.isHidden = true
    }
    private var attachments: [AttachmentsBar.Item] = []
    var attachmentMenuContext: MessageAttachmentMenuContext? {
        get { attachmentsView.menuContext }
        set { attachmentsView.menuContext = newValue }
    }
    private var previewDataSource: Any?
    private let separatorView = UIView().with { $0.backgroundColor = .separator }
    private var copyButton: UIButton!
    private var restoreButton: UIButton!

    init(
        version: AssistantReplyVersion, timestamp: String, theme: MarkdownTheme, attachments: [AttachmentsBar.Item],
        onCopy: @escaping (String) -> Void, onRestore: @escaping (String) -> Void, onLayoutInvalidated: @escaping () -> Void,
    ) {
        versionID = version.id
        hasText = !version.document.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        self.onLayoutInvalidated = onLayoutInvalidated
        super.init(frame: .zero)
        backgroundColor = .secondarySystemGroupedBackground
        layer.cornerRadius = 14
        layer.cornerCurve = .continuous
        timestampLabel.text = timestamp
        addSubview(timestampLabel)

        let trimmedThoughts = version.reasoningContent.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedThoughts.isEmpty {
            let toggle = makePlainButton(title: String(localized: "Thoughts"), textStyle: .footnote, insets: .zero, color: .secondaryLabel, systemImage: "chevron.right") { [weak self] in
                self?.toggleThoughts()
            }
            toggle.contentHorizontalAlignment = .leading
            let label = UILabel.chatLabel(text: trimmedThoughts, font: .preferredFont(forTextStyle: .footnote), color: .secondaryLabel, lines: 0).with { $0.isHidden = true }
            thoughtsToggleButton = toggle
            thoughtsLabel = label
            [toggle, label].forEach(addSubview)
        }

        if hasText {
            markdownView.theme = theme
            markdownView.isStreaming = false
            let parsed = MarkdownParser().parse(version.document, isStreaming: false)
            markdownView.setContentImmediately(MarkdownContent(repairing: parsed, theme: theme))
            markdownView.linkHandler = { [weak self] link, _, _ in
                guard let self else { return }
                MarkdownLinkTapHandler.handle(link, from: self, dismissingOnOpen: parentViewController)
            }
        } else {
            markdownView.isHidden = true
        }
        attachmentsView.onPreview = { [weak self] item in
            guard let self else { return }
            AttachmentsBar.presentMessageAttachmentPreview(for: item, context: attachmentMenuContext, from: self, runsPage: true) { [weak self] in
                if let ds = $0 { self?.previewDataSource = ds }
            }
        }
        copyButton = makePlainButton(title: String(localized: "Copy"), textStyle: .subheadline, insets: .init(top: 6, leading: 0, bottom: 6, trailing: 12), color: .secondaryLabel) {
            onCopy(version.document)
        }
        copyButton.isHidden = !hasText
        restoreButton = makePlainButton(title: String(localized: "Use This Version"), textStyle: .subheadline, insets: .init(top: 6, leading: 12, bottom: 6, trailing: 0)) {
            onRestore(version.id)
        }
        [markdownView, attachmentsView, separatorView, copyButton!, restoreButton!].forEach(addSubview)
        updateAttachments(attachments)
    }
    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    func updateAttachments(_ items: [AttachmentsBar.Item]) {
        attachments = items
        attachmentsView.isHidden = items.isEmpty
        attachmentsView.show(items, animated: false)
        setNeedsLayout()
    }

    private func makePlainButton(
        title: String, textStyle: UIFont.TextStyle, insets: NSDirectionalEdgeInsets,
        color: UIColor? = nil, systemImage: String? = nil, action: @escaping () -> Void,
    ) -> UIButton {
        var config = UIButton.Configuration.plain()
        config.title = title
        config.contentInsets = insets
        if let color { config.baseForegroundColor = color }
        if let systemImage {
            config.image = UIImage(systemName: systemImage)
            config.imagePlacement = .trailing
            config.imagePadding = 4
            config.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(scale: .small)
        }
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer {
            var out = $0
            out.font = .preferredFont(forTextStyle: textStyle)
            return out
        }
        let button = UIButton(type: .system)
        button.configuration = config
        button.addAction(UIAction { _ in action() }, for: .touchUpInside)
        return button
    }

    func height(forWidth width: CGFloat) -> CGFloat { layoutCard(width: width, apply: false) }
    override func layoutSubviews() {
        super.layoutSubviews()
        _ = layoutCard(width: bounds.width, apply: true)
    }

    private func layoutCard(width: CGFloat, apply: Bool) -> CGFloat {
        let contentWidth = max(0, width - Self.padding * 2)
        guard contentWidth > 0 else { return 0 }
        let fit = CGSize(width: contentWidth, height: .greatestFiniteMagnitude)
        var y = Self.padding
        let timestampHeight = ceil(timestampLabel.sizeThatFits(fit).height)
        if apply { timestampLabel.frame = CGRect(x: Self.padding, y: y, width: contentWidth, height: timestampHeight) }
        y += timestampHeight + Self.sectionSpacing

        if let toggle = thoughtsToggleButton, let label = thoughtsLabel {
            let toggleSize = toggle.sizeThatFits(fit)
            let toggleHeight = max(ceil(toggleSize.height), 22)
            if apply { toggle.frame = CGRect(x: Self.padding, y: y, width: min(contentWidth, ceil(toggleSize.width) + 12), height: toggleHeight) }
            y += toggleHeight
            if showsThoughts {
                y += 6
                let thoughtsHeight = ceil(label.sizeThatFits(fit).height)
                if apply { label.frame = CGRect(x: Self.padding, y: y, width: contentWidth, height: thoughtsHeight) }
                y += thoughtsHeight
            } else if apply {
                label.frame = .zero
            }
            y += Self.sectionSpacing
        }

        if hasText {
            let markdownHeight = ceil(markdownView.boundingSize(for: contentWidth).height)
            if apply { markdownView.frame = CGRect(x: Self.padding, y: y, width: contentWidth, height: markdownHeight) }
            y += markdownHeight
        } else if apply {
            markdownView.frame = .zero
        }
        if !attachments.isEmpty {
            let scale = window?.windowScene?.screen.scale ?? traitCollection.displayScale
            if apply { attachmentsView.displayScale = scale }
            let attHeight = ceil(MessageAttachmentsView.height(
                for: attachments, width: contentWidth,
                maximumPreviewHeight: Self.attachmentPreviewHeightLimit, displayScale: scale,
            ))
            if hasText, attHeight > 0 { y += Self.sectionSpacing }
            if apply {
                attachmentsView.frame = directionalFrame(CGRect(x: Self.padding, y: y, width: contentWidth, height: attHeight))
            }
            y += attHeight
        } else if apply {
            attachmentsView.frame = .zero
        }
        y += 12
        if apply {
            let hairline = 1.0 / (window?.windowScene?.screen.scale ?? traitCollection.displayScale)
            separatorView.frame = CGRect(x: Self.padding, y: y, width: contentWidth, height: hairline)
        }
        y += 9
        if apply {
            let copyWidth = hasText ? min(ceil(copyButton.sizeThatFits(CGSize(width: contentWidth / 2, height: Self.actionRowHeight)).width), contentWidth / 2) : 0
            let restoreWidth = min(ceil(restoreButton.sizeThatFits(CGSize(width: contentWidth, height: Self.actionRowHeight)).width), contentWidth - copyWidth)
            copyButton.frame = hasText ? CGRect(x: Self.padding, y: y, width: copyWidth, height: Self.actionRowHeight) : .zero
            restoreButton.frame = CGRect(x: Self.padding + contentWidth - restoreWidth, y: y, width: restoreWidth, height: Self.actionRowHeight)
        }
        return y + Self.actionRowHeight + 10
    }

    private func toggleThoughts() {
        showsThoughts.toggle()
        thoughtsLabel?.isHidden = !showsThoughts
        if var config = thoughtsToggleButton?.configuration {
            config.image = UIImage(systemName: showsThoughts ? "chevron.down" : "chevron.right")
            thoughtsToggleButton?.configuration = config
        }
        onLayoutInvalidated()
    }
}
