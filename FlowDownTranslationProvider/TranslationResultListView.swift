//
//  TranslationResultListView.swift
//  FlowDownTranslationProvider
//

import ListViewKit
import Litext
import LitextAnimation
import MarkdownParser
import MarkdownView
import SwiftUI
import UIKit

@MainActor
struct TranslationResultListView: UIViewRepresentable {
    let revision: Int
    let isStructured: Bool
    let plainText: String
    let segments: [TranslationSegment]
    let isTranslating: Bool

    func makeUIView(context _: Context) -> TranslationResultListContainerView {
        TranslationResultListContainerView()
    }

    func updateUIView(_ uiView: TranslationResultListContainerView, context _: Context) {
        uiView.update(
            revision: revision,
            isStructured: isStructured,
            plainText: plainText,
            segments: segments,
            isTranslating: isTranslating,
        )
    }
}

@MainActor
final class TranslationResultListContainerView: UIView {
    enum Entry: Identifiable, Hashable {
        case plain(revision: Int, text: String, isStreaming: Bool)
        case segment(id: UUID, input: String, translated: String, showsSeparator: Bool)
        case loading
        case empty

        enum Identifier: Hashable {
            case plain(Int)
            case segment(UUID)
            case loading
            case empty
        }

        var id: Identifier {
            switch self {
            case let .plain(revision, _, _): .plain(revision)
            case let .segment(id, _, _, _): .segment(id)
            case .loading: .loading
            case .empty: .empty
            }
        }
    }

    private struct ContentCacheKey: Hashable {
        let text: String
        let isSecondary: Bool
        let isStreaming: Bool
    }

    private let listView = ListView<Entry>()
    private var primaryTheme: MarkdownTheme = TranslationMarkdownView.primaryTheme()
    private var secondaryTheme: MarkdownTheme = TranslationMarkdownView.secondaryTheme()
    private var contentCache: [ContentCacheKey: MarkdownContent] = [:]
    private let primarySizingView = TranslationMarkdownView()
    private let secondarySizingView = TranslationMarkdownView()
    private var lastAppliedEntries: [Entry] = []

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear

        primarySizingView.defersLayoutDuringContentUpdate = true
        secondarySizingView.defersLayoutDuringContentUpdate = true
        primarySizingView.theme = primaryTheme
        secondarySizingView.theme = secondaryTheme

        listView.backgroundColor = .clear
        listView.alwaysBounceVertical = true
        listView.alwaysBounceHorizontal = false
        listView.showsHorizontalScrollIndicator = false
        listView.contentInset = UIEdgeInsets(top: 8, left: 0, bottom: 8, right: 0)
        addSubview(listView)

        registerRows()

        _ = registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: TranslationResultListContainerView, _) in
            self.refreshThemes()
        }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if listView.frame != bounds {
            listView.frame = bounds
        }
    }

    func update(
        revision: Int,
        isStructured: Bool,
        plainText: String,
        segments: [TranslationSegment],
        isTranslating: Bool,
    ) {
        var entries: [Entry] = []

        if isStructured {
            for (index, segment) in segments.enumerated() {
                entries.append(.segment(
                    id: segment.id,
                    input: segment.input,
                    translated: segment.translated,
                    showsSeparator: index < segments.count - 1,
                ))
            }
            if isTranslating {
                entries.append(.loading)
            } else if segments.isEmpty {
                entries.append(.empty)
            }
        } else {
            if !plainText.isEmpty {
                entries.append(.plain(
                    revision: revision,
                    text: plainText,
                    isStreaming: isTranslating,
                ))
            }
            if isTranslating {
                entries.append(.loading)
            } else if plainText.isEmpty {
                entries.append(.empty)
            }
        }

        guard entries != lastAppliedEntries else { return }
        let previousIDs = lastAppliedEntries.map(\.id)
        let nextIDs = entries.map(\.id)
        let structureChanged = !previousIDs.isEmpty && previousIDs != nextIDs
        lastAppliedEntries = entries
        listView.apply(entries, animated: structureChanged && !UIAccessibility.isReduceMotionEnabled)
    }

    private func refreshThemes() {
        primaryTheme = TranslationMarkdownView.primaryTheme()
        secondaryTheme = TranslationMarkdownView.secondaryTheme()
        primarySizingView.defersLayoutDuringContentUpdate = true
        secondarySizingView.defersLayoutDuringContentUpdate = true
        primarySizingView.theme = primaryTheme
        secondarySizingView.theme = secondaryTheme
        contentCache.removeAll()
        listView.reloadData()
    }

    private func markdownContent(
        for text: String,
        isSecondary: Bool,
        isStreaming: Bool,
    ) -> MarkdownContent {
        let key = ContentCacheKey(text: text, isSecondary: isSecondary, isStreaming: isStreaming)
        if let cached = contentCache[key] {
            return cached
        }
        if contentCache.count > 128 {
            contentCache.removeAll()
        }
        let theme = isSecondary ? secondaryTheme : primaryTheme
        let parsed = MarkdownParser().parse(text, isStreaming: isStreaming)
        let content = MarkdownContent(
            blocks: parsed.document,
            rendered: parsed.renderedContent(theme: theme),
            highlightMaps: parsed.highlightMaps(theme: theme),
        )
        contentCache[key] = content
        return content
    }

    private func measureMarkdownHeight(
        text: String,
        isSecondary: Bool,
        isStreaming: Bool,
        width: CGFloat,
    ) -> CGFloat {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, width > 0 else { return 0 }
        let content = markdownContent(for: text, isSecondary: isSecondary, isStreaming: isStreaming)
        let sizingView = isSecondary ? secondarySizingView : primarySizingView
        sizingView.setContentImmediately(content)
        return ceil(sizingView.boundingSize(for: width).height)
    }

    private func registerRows() {
        listView.rows {
            ListRow(TranslationPlainRowView.self)
                .when {
                    if case .plain = $0 { return true }
                    return false
                }
                .height { [weak self] entry, context in
                    guard let self, case let .plain(_, text, isStreaming) = entry else { return 0 }
                    let contentWidth = max(1, context.width - TranslationPlainRowView.horizontalInset * 2)
                    let textHeight = measureMarkdownHeight(
                        text: text,
                        isSecondary: false,
                        isStreaming: isStreaming,
                        width: contentWidth,
                    )
                    return textHeight + TranslationPlainRowView.verticalInset * 2
                }
                .configure { [weak self] row, entry, _ in
                    guard let self, case let .plain(revision, text, isStreaming) = entry else { return }
                    let content = markdownContent(for: text, isSecondary: false, isStreaming: isStreaming)
                    row.configure(
                        content: content,
                        theme: primaryTheme,
                        streamIdentity: "translation-plain-\(revision)",
                        isStreaming: isStreaming,
                        scrollView: listView,
                    )
                }

            ListRow(TranslationSegmentRowView.self)
                .when {
                    if case .segment = $0 { return true }
                    return false
                }
                .height { [weak self] entry, context in
                    guard let self, case let .segment(_, input, translated, showsSeparator) = entry else { return 0 }
                    let contentWidth = max(1, context.width - TranslationSegmentRowView.horizontalInset * 2)
                    let sourceHeight = measureMarkdownHeight(
                        text: input,
                        isSecondary: true,
                        isStreaming: false,
                        width: contentWidth,
                    )
                    let translatedHeight = measureMarkdownHeight(
                        text: translated,
                        isSecondary: false,
                        isStreaming: false,
                        width: contentWidth,
                    )
                    return TranslationSegmentRowView.totalHeight(
                        sourceHeight: sourceHeight,
                        translatedHeight: translatedHeight,
                        showsSeparator: showsSeparator,
                    )
                }
                .configure { [weak self] row, entry, _ in
                    guard let self, case let .segment(id, input, translated, showsSeparator) = entry else { return }
                    let trimmedInput = input.trimmingCharacters(in: .whitespacesAndNewlines)
                    let sourceContent = trimmedInput.isEmpty
                        ? nil
                        : markdownContent(for: input, isSecondary: true, isStreaming: false)
                    let translatedContent = markdownContent(for: translated, isSecondary: false, isStreaming: false)
                    row.configure(
                        segmentID: id,
                        sourceContent: sourceContent,
                        translatedContent: translatedContent,
                        sourceTheme: secondaryTheme,
                        translatedTheme: primaryTheme,
                        showsSeparator: showsSeparator,
                        scrollView: listView,
                    )
                }

            ListRow(TranslationLoadingRowView.self)
                .when {
                    if case .loading = $0 { return true }
                    return false
                }
                .height { _, _ in 44 }
                .configure { row, _, _ in
                    row.startAnimating()
                }

            ListRow(TranslationEmptyRowView.self)
                .when {
                    if case .empty = $0 { return true }
                    return false
                }
                .height { _, _ in 64 }
                .configure { row, _, _ in
                    row.configure(text: String(localized: "(Empty Content)"))
                }
        }
    }
}

// MARK: - Markdown View

@MainActor
private final class TranslationMarkdownView: MarkdownStreamView {
    private enum InlineDecorationCacheKey: Hashable {
        case identity
    }

    static let revealDuration: TimeInterval = 0.35

    override var inlineDecorationCacheKey: AnyHashable? {
        AnyHashable(InlineDecorationCacheKey.identity)
    }

    static let reveal = LTXFadeInAnimator.Configuration(
        duration: revealDuration,
        stagger: LTXStaggerSchedule(interval: 0.02, maxTotalDelay: 0.2),
        curve: .linear,
        maxBatches: 32,
    )

    convenience init() {
        self.init(viewProvider: ReusableViewProvider())
    }

    override init(viewProvider: ReusableViewProvider) {
        super.init(viewProvider: viewProvider)
        theme = Self.primaryTheme(from: theme)
        throttleInterval = 1 / 60
        animator = LTXFadeInAnimator(configuration: Self.reveal)
        contextViewFadeDuration = Self.revealDuration
        textLabelView.tiledDrawing = .init()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(viewProvider:)")
    }

    static func primaryTheme(from base: MarkdownTheme? = nil) -> MarkdownTheme {
        let base = base ?? .default
        var theme = base
        theme.colors.selectionBackground = nil
        theme.spacings.paragraph = 12
        theme.spacings.list = 0
        theme.colors.codeBackground = halved(base.colors.codeBackground)
        return theme
    }

    static func secondaryTheme(from base: MarkdownTheme? = nil) -> MarkdownTheme {
        var theme = primaryTheme(from: base)
        theme.colors.body = .secondaryLabel
        theme.colors.code = .secondaryLabel
        theme.spacings.paragraph = 8
        return theme
    }

    override func applyDocument(_ document: NSAttributedString, newContextViews: [UIView], animated: Bool) {
        let text = NSMutableAttributedString(attributedString: document)
        while text.length > 0, [10, 13].contains((text.string as NSString).character(at: text.length - 1)) {
            text.deleteCharacters(in: NSRange(location: text.length - 1, length: 1))
        }
        if text.length > 0 {
            let last = (text.string as NSString).paragraphRange(for: NSRange(location: text.length - 1, length: 1))
            if let style = (text.attribute(.paragraphStyle, at: last.location, effectiveRange: nil)
                as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle
            {
                style.paragraphSpacing = 0
                text.addAttribute(.paragraphStyle, value: style, range: last)
            }
        }
        super.applyDocument(text, newContextViews: newContextViews, animated: animated)
    }

    private static func halved(_ color: UIColor) -> UIColor {
        UIColor { traits in
            let resolved = color.resolvedColor(with: traits)
            return resolved.withAlphaComponent(resolved.cgColor.alpha * 0.5)
        }
    }
}

// MARK: - List Rows

@MainActor
private final class TranslationPlainRowView: ListRowView {
    static let horizontalInset: CGFloat = 16
    static let verticalInset: CGFloat = 8

    private let markdownView = TranslationMarkdownView()
    private var currentIdentity: String?
    private var currentContent: MarkdownContent?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        markdownView.defersLayoutDuringContentUpdate = true
        addSubview(markdownView)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(
        content: MarkdownContent,
        theme: MarkdownTheme,
        streamIdentity: String,
        isStreaming: Bool,
        scrollView: UIScrollView?,
    ) {
        let isFirstFill = currentIdentity != streamIdentity
        markdownView.streamIdentity = streamIdentity
        markdownView.trackedScrollView = scrollView
        let animates = isStreaming && !UIAccessibility.isReduceMotionEnabled
        markdownView.isStreaming = animates

        if content !== currentContent || isFirstFill {
            currentIdentity = streamIdentity
            currentContent = content
            if isFirstFill || !animates {
                markdownView.setContentImmediately(content, theme: theme)
            } else {
                if markdownView.theme != theme {
                    markdownView.theme = theme
                }
                markdownView.setContent(content)
            }
        } else if markdownView.theme != theme {
            markdownView.theme = theme
        }
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let contentWidth = max(0, bounds.width - Self.horizontalInset * 2)
        let contentHeight = max(0, bounds.height - Self.verticalInset * 2)
        markdownView.frame = CGRect(
            x: Self.horizontalInset,
            y: Self.verticalInset,
            width: contentWidth,
            height: contentHeight,
        )
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        markdownView.textLabelView.clearSelection()
    }
}

@MainActor
private final class TranslationSegmentRowView: ListRowView {
    static let horizontalInset: CGFloat = 16
    static let topInset: CGFloat = 10
    static let bottomInset: CGFloat = 10
    static let sourceTranslatedSpacing: CGFloat = 6
    static let separatorTopSpacing: CGFloat = 12
    static let separatorHeight: CGFloat = 0.5

    private let sourceMarkdownView = TranslationMarkdownView()
    private let translatedMarkdownView = TranslationMarkdownView()
    private let separatorView = UIView()

    private var currentSegmentID: UUID?
    private var currentSourceContent: MarkdownContent?
    private var currentTranslatedContent: MarkdownContent?
    private var hasSourceContent = false
    private var showsSeparator = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear

        sourceMarkdownView.alpha = 0.78
        sourceMarkdownView.isStreaming = false
        sourceMarkdownView.defersLayoutDuringContentUpdate = true
        translatedMarkdownView.isStreaming = false
        translatedMarkdownView.defersLayoutDuringContentUpdate = true

        separatorView.backgroundColor = UIColor.separator.withAlphaComponent(0.35)

        addSubview(sourceMarkdownView)
        addSubview(translatedMarkdownView)
        addSubview(separatorView)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    static func totalHeight(
        sourceHeight: CGFloat,
        translatedHeight: CGFloat,
        showsSeparator: Bool,
    ) -> CGFloat {
        var height = topInset
        if sourceHeight > 0 {
            height += sourceHeight + sourceTranslatedSpacing
        }
        height += translatedHeight
        if showsSeparator {
            height += separatorTopSpacing + separatorHeight + bottomInset
        } else {
            height += bottomInset
        }
        return ceil(height)
    }

    func configure(
        segmentID: UUID,
        sourceContent: MarkdownContent?,
        translatedContent: MarkdownContent,
        sourceTheme: MarkdownTheme,
        translatedTheme: MarkdownTheme,
        showsSeparator: Bool,
        scrollView: UIScrollView?,
    ) {
        sourceMarkdownView.trackedScrollView = scrollView
        translatedMarkdownView.trackedScrollView = scrollView

        let idChanged = currentSegmentID != segmentID
        currentSegmentID = segmentID
        hasSourceContent = sourceContent != nil
        self.showsSeparator = showsSeparator

        if let sourceContent {
            sourceMarkdownView.isHidden = false
            if idChanged || currentSourceContent !== sourceContent {
                currentSourceContent = sourceContent
                sourceMarkdownView.setContentImmediately(sourceContent, theme: sourceTheme)
            } else if sourceMarkdownView.theme != sourceTheme {
                sourceMarkdownView.theme = sourceTheme
            }
        } else {
            sourceMarkdownView.isHidden = true
            currentSourceContent = nil
            sourceMarkdownView.reset()
        }

        if idChanged || currentTranslatedContent !== translatedContent {
            currentTranslatedContent = translatedContent
            translatedMarkdownView.setContentImmediately(translatedContent, theme: translatedTheme)
        } else if translatedMarkdownView.theme != translatedTheme {
            translatedMarkdownView.theme = translatedTheme
        }

        separatorView.isHidden = !showsSeparator
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let contentWidth = max(0, bounds.width - Self.horizontalInset * 2)
        var cursorY = Self.topInset

        if hasSourceContent {
            let sourceHeight = ceil(sourceMarkdownView.boundingSize(for: contentWidth).height)
            sourceMarkdownView.frame = CGRect(
                x: Self.horizontalInset,
                y: cursorY,
                width: contentWidth,
                height: sourceHeight,
            )
            cursorY += sourceHeight + Self.sourceTranslatedSpacing
        } else {
            sourceMarkdownView.frame = .zero
        }

        let translatedHeight = ceil(translatedMarkdownView.boundingSize(for: contentWidth).height)
        translatedMarkdownView.frame = CGRect(
            x: Self.horizontalInset,
            y: cursorY,
            width: contentWidth,
            height: translatedHeight,
        )
        cursorY += translatedHeight

        if showsSeparator {
            separatorView.frame = CGRect(
                x: Self.horizontalInset,
                y: cursorY + Self.separatorTopSpacing,
                width: contentWidth,
                height: Self.separatorHeight,
            )
        } else {
            separatorView.frame = .zero
        }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        sourceMarkdownView.textLabelView.clearSelection()
        translatedMarkdownView.textLabelView.clearSelection()
    }
}

@MainActor
private final class TranslationLoadingRowView: ListRowView {
    private let indicator = UIActivityIndicatorView(style: .medium)

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        indicator.hidesWhenStopped = false
        addSubview(indicator)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func startAnimating() {
        if !indicator.isAnimating {
            indicator.startAnimating()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        indicator.sizeToFit()
        indicator.center = CGPoint(x: bounds.midX, y: bounds.midY)
    }
}

@MainActor
private final class TranslationEmptyRowView: ListRowView {
    private let label = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        label.font = .preferredFont(forTextStyle: .body)
        label.textColor = .secondaryLabel
        label.textAlignment = .center
        label.numberOfLines = 0
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(text: String) {
        label.text = text
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        label.frame = bounds.insetBy(dx: 16, dy: 8)
    }
}
