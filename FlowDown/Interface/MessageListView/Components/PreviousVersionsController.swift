//
//  PreviousVersionsController.swift
//  FlowDown
//

import MarkdownParser
import MarkdownView
import UIKit

/// Lists earlier versions of an assistant reply from newest to oldest, each
/// rendered with the conversation's Markdown theme and offering Copy and
/// Use This Version actions.
final class PreviousVersionsController: UIViewController {
    private let versions: [AssistantReplyVersion]
    private let theme: MarkdownTheme
    private let onRestore: (String) -> Void

    private let scrollView = UIScrollView()
    private let cacheNoticeLabel: UILabel = {
        let label = UILabel()
        label.text = String(localized: "Switching to a previous version invalidates the inference cache for this conversation.")
        label.font = .preferredFont(forTextStyle: .footnote)
        label.textColor = .secondaryLabel
        label.numberOfLines = 0
        return label
    }()
    private var cards: [VersionCardView] = []
    private var lastLaidOutWidth: CGFloat = 0

    private static let outerPadding: CGFloat = 16
    private static let noticeHorizontalInset: CGFloat = 4
    private static let noticeBottomSpacing: CGFloat = 12
    private static let cardSpacing: CGFloat = 14

    private static let timestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter
    }()

    init(
        versions: [AssistantReplyVersion],
        theme: MarkdownTheme,
        onRestore: @escaping (String) -> Void,
    ) {
        self.versions = versions
        self.theme = theme
        self.onRestore = onRestore
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(versions:theme:onRestore:)")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Previous Versions")
        view.backgroundColor = .systemGroupedBackground

        scrollView.alwaysBounceVertical = true
        view.addSubview(scrollView)
        setContentScrollView(scrollView)
        scrollView.addSubview(cacheNoticeLabel)

        for version in versions {
            let card = VersionCardView(
                version: version,
                timestamp: Self.timestampFormatter.string(from: version.createdAt),
                theme: theme,
                onCopy: { [weak self] text in
                    guard let self else { return }
                    UIPasteboard.general.string = text
                    Indicator.present(
                        title: "Copied",
                        preset: .done,
                        referencingView: view,
                    )
                },
                onRestore: { [weak self] versionID in
                    guard let self else { return }
                    onRestore(versionID)
                    dismiss(animated: true)
                },
                onLayoutInvalidated: { [weak self] in
                    self?.relayoutCards(force: true)
                },
            )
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
        guard width > 0 else { return }
        if !force, abs(width - lastLaidOutWidth) < 0.5 {
            return
        }
        lastLaidOutWidth = width

        let readable = view.readableContentGuide.layoutFrame
        let cardX = max(Self.outerPadding, readable.minX)
        let cardWidth = max(0, min(width - Self.outerPadding * 2, readable.width))
        guard cardWidth > 0 else { return }

        var y = Self.outerPadding
        let noticeWidth = max(0, cardWidth - Self.noticeHorizontalInset * 2)
        let noticeHeight = ceil(cacheNoticeLabel.sizeThatFits(CGSize(width: noticeWidth, height: .greatestFiniteMagnitude)).height)
        cacheNoticeLabel.frame = CGRect(
            x: cardX + Self.noticeHorizontalInset,
            y: y,
            width: noticeWidth,
            height: noticeHeight,
        )
        y += noticeHeight + Self.noticeBottomSpacing

        for card in cards {
            let height = card.height(forWidth: cardWidth)
            card.frame = CGRect(x: cardX, y: y, width: cardWidth, height: height)
            card.setNeedsLayout()
            card.layoutIfNeeded()
            y += height + Self.cardSpacing
        }
        scrollView.contentSize = CGSize(
            width: width,
            height: max(y - Self.cardSpacing + Self.outerPadding, Self.outerPadding * 2),
        )
    }
}

private final class VersionCardView: UIView {
    private let version: AssistantReplyVersion
    private let theme: MarkdownTheme
    private let onCopy: (String) -> Void
    private let onRestore: (String) -> Void
    private let onLayoutInvalidated: () -> Void

    private let timestampLabel = UILabel()
    private let thoughtsToggleButton: UIButton?
    private let thoughtsLabel: UILabel?
    private var showsThoughts = false
    private let markdownView = ChatMarkdownView()
    private let separatorView = UIView()
    private let copyButton = UIButton(type: .system)
    private let restoreButton = UIButton(type: .system)

    private static let padding: CGFloat = 16
    private static let sectionSpacing: CGFloat = 10
    private static let actionRowHeight: CGFloat = 36

    init(
        version: AssistantReplyVersion,
        timestamp: String,
        theme: MarkdownTheme,
        onCopy: @escaping (String) -> Void,
        onRestore: @escaping (String) -> Void,
        onLayoutInvalidated: @escaping () -> Void,
    ) {
        self.version = version
        self.theme = theme
        self.onCopy = onCopy
        self.onRestore = onRestore
        self.onLayoutInvalidated = onLayoutInvalidated

        let trimmedThoughts = version.reasoningContent.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedThoughts.isEmpty {
            let toggle = UIButton(type: .system)
            var config = UIButton.Configuration.plain()
            config.contentInsets = .zero
            config.title = String(localized: "Thoughts")
            config.image = UIImage(systemName: "chevron.right")
            config.imagePlacement = .trailing
            config.imagePadding = 4
            config.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(scale: .small)
            config.baseForegroundColor = .secondaryLabel
            config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
                var out = incoming
                out.font = .preferredFont(forTextStyle: .footnote)
                return out
            }
            toggle.configuration = config
            toggle.contentHorizontalAlignment = .leading
            thoughtsToggleButton = toggle

            let label = UILabel()
            label.numberOfLines = 0
            label.font = .preferredFont(forTextStyle: .footnote)
            label.textColor = .secondaryLabel
            label.text = trimmedThoughts
            label.isHidden = true
            thoughtsLabel = label
        } else {
            thoughtsToggleButton = nil
            thoughtsLabel = nil
        }

        super.init(frame: .zero)

        backgroundColor = .secondarySystemGroupedBackground
        layer.cornerRadius = 14
        layer.cornerCurve = .continuous

        timestampLabel.font = .preferredFont(forTextStyle: .footnote)
        timestampLabel.textColor = .secondaryLabel
        timestampLabel.text = timestamp
        addSubview(timestampLabel)

        if let thoughtsToggleButton, let thoughtsLabel {
            thoughtsToggleButton.addTarget(self, action: #selector(toggleThoughts), for: .touchUpInside)
            addSubview(thoughtsToggleButton)
            addSubview(thoughtsLabel)
        }

        markdownView.theme = theme
        markdownView.isStreaming = false
        let parsed = MarkdownParser().parse(version.document, isStreaming: false)
        markdownView.setContentImmediately(MarkdownContent(repairing: parsed, theme: theme))
        addSubview(markdownView)

        separatorView.backgroundColor = .separator
        addSubview(separatorView)

        var copyConfig = UIButton.Configuration.plain()
        copyConfig.title = String(localized: "Copy")
        copyConfig.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 12)
        copyConfig.baseForegroundColor = .secondaryLabel
        copyConfig.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var out = incoming
            out.font = .preferredFont(forTextStyle: .subheadline)
            return out
        }
        copyButton.configuration = copyConfig
        copyButton.addTarget(self, action: #selector(handleCopy), for: .touchUpInside)
        addSubview(copyButton)

        var restoreConfig = UIButton.Configuration.plain()
        restoreConfig.title = String(localized: "Use This Version")
        restoreConfig.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 0)
        restoreConfig.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var out = incoming
            out.font = .preferredFont(forTextStyle: .subheadline)
            return out
        }
        restoreButton.configuration = restoreConfig
        restoreButton.addTarget(self, action: #selector(handleRestore), for: .touchUpInside)
        addSubview(restoreButton)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(version:timestamp:theme:onCopy:onRestore:onLayoutInvalidated:)")
    }

    func height(forWidth width: CGFloat) -> CGFloat {
        let contentWidth = max(0, width - Self.padding * 2)
        guard contentWidth > 0 else { return 0 }

        var y = Self.padding
        let timestampHeight = ceil(timestampLabel.sizeThatFits(CGSize(width: contentWidth, height: .greatestFiniteMagnitude)).height)
        y += timestampHeight + Self.sectionSpacing

        if let thoughtsToggleButton, let thoughtsLabel {
            let toggleHeight = ceil(thoughtsToggleButton.sizeThatFits(CGSize(width: contentWidth, height: .greatestFiniteMagnitude)).height)
            y += max(toggleHeight, 22)
            if showsThoughts {
                let thoughtsHeight = ceil(thoughtsLabel.sizeThatFits(CGSize(width: contentWidth, height: .greatestFiniteMagnitude)).height)
                y += 6 + thoughtsHeight
            }
            y += Self.sectionSpacing
        }

        let markdownHeight = ceil(markdownView.boundingSize(for: contentWidth).height)
        y += markdownHeight + 12

        // Hairline + action bar + bottom padding
        y += 1 + 8 + Self.actionRowHeight + 10
        return y
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let width = bounds.width
        let contentWidth = max(0, width - Self.padding * 2)
        guard contentWidth > 0 else { return }

        var y = Self.padding
        let timestampHeight = ceil(timestampLabel.sizeThatFits(CGSize(width: contentWidth, height: .greatestFiniteMagnitude)).height)
        timestampLabel.frame = CGRect(x: Self.padding, y: y, width: contentWidth, height: timestampHeight)
        y += timestampHeight + Self.sectionSpacing

        if let thoughtsToggleButton, let thoughtsLabel {
            let toggleSize = thoughtsToggleButton.sizeThatFits(CGSize(width: contentWidth, height: .greatestFiniteMagnitude))
            let toggleHeight = max(ceil(toggleSize.height), 22)
            thoughtsToggleButton.frame = CGRect(x: Self.padding, y: y, width: min(contentWidth, ceil(toggleSize.width) + 12), height: toggleHeight)
            y += toggleHeight
            if showsThoughts {
                y += 6
                let thoughtsHeight = ceil(thoughtsLabel.sizeThatFits(CGSize(width: contentWidth, height: .greatestFiniteMagnitude)).height)
                thoughtsLabel.frame = CGRect(x: Self.padding, y: y, width: contentWidth, height: thoughtsHeight)
                y += thoughtsHeight
            } else {
                thoughtsLabel.frame = .zero
            }
            y += Self.sectionSpacing
        }

        let markdownHeight = ceil(markdownView.boundingSize(for: contentWidth).height)
        markdownView.frame = CGRect(x: Self.padding, y: y, width: contentWidth, height: markdownHeight)
        y += markdownHeight + 12

        let hairline = 1.0 / (window?.windowScene?.screen.scale ?? traitCollection.displayScale)
        separatorView.frame = CGRect(x: Self.padding, y: y, width: contentWidth, height: hairline)
        y += 1 + 8

        let copyWidth = ceil(copyButton.sizeThatFits(CGSize(width: contentWidth / 2, height: Self.actionRowHeight)).width)
        let restoreWidth = ceil(restoreButton.sizeThatFits(CGSize(width: contentWidth, height: Self.actionRowHeight)).width)
        copyButton.frame = CGRect(x: Self.padding, y: y, width: min(copyWidth, contentWidth / 2), height: Self.actionRowHeight)
        restoreButton.frame = CGRect(
            x: Self.padding + contentWidth - min(restoreWidth, contentWidth - copyButton.frame.width),
            y: y,
            width: min(restoreWidth, contentWidth - copyButton.frame.width),
            height: Self.actionRowHeight,
        )
    }

    @objc private func toggleThoughts() {
        showsThoughts.toggle()
        thoughtsLabel?.isHidden = !showsThoughts
        if var config = thoughtsToggleButton?.configuration {
            config.image = UIImage(systemName: showsThoughts ? "chevron.down" : "chevron.right")
            thoughtsToggleButton?.configuration = config
        }
        onLayoutInvalidated()
    }

    @objc private func handleCopy() {
        onCopy(version.document)
    }

    @objc private func handleRestore() {
        onRestore(version.id)
    }
}
