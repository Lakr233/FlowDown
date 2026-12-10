import Foundation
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

    func makeUIView(context _: Context) -> TranslationResultListContainerView { TranslationResultListContainerView() }
    func updateUIView(_ uiView: TranslationResultListContainerView, context _: Context) {
        uiView.update(revision: revision, isStructured: isStructured, plainText: plainText, segments: segments, isTranslating: isTranslating)
    }
}

@MainActor
final class TranslationResultListContainerView: UIView {
    enum Entry: Identifiable, Hashable {
        case plain(revision: Int, text: String, isStreaming: Bool)
        case segment(id: UUID, input: String, translated: String, showsSeparator: Bool)
        case loading, empty

        var id: String {
            switch self {
            case let .plain(revision, _, _): "p-\(revision)"
            case let .segment(id, _, _, _): "s-\(id.uuidString)"
            case .loading: "loading"
            case .empty: "empty"
            }
        }
    }

    private struct CacheKey: Hashable {
        let text: String
        let isSecondary, isStreaming: Bool
    }

    private let listView = ListView<Entry>()
    private var primaryTheme = TranslationMarkdownView.primaryTheme()
    private var secondaryTheme = TranslationMarkdownView.secondaryTheme()
    private var contentCache: [CacheKey: MarkdownContent] = [:]
    private let primarySizingView = TranslationMarkdownView()
    private let secondarySizingView = TranslationMarkdownView()
    private var lastAppliedEntries: [Entry] = []

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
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
            self.primaryTheme = TranslationMarkdownView.primaryTheme()
            self.secondaryTheme = TranslationMarkdownView.secondaryTheme()
            self.primarySizingView.theme = self.primaryTheme
            self.secondarySizingView.theme = self.secondaryTheme
            self.contentCache.removeAll()
            self.listView.reloadData()
        }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        if listView.frame != bounds { listView.frame = bounds }
    }

    func update(revision: Int, isStructured: Bool, plainText: String, segments: [TranslationSegment], isTranslating: Bool) {
        var entries: [Entry] = if isStructured {
            segments.enumerated().map { .segment(id: $1.id, input: $1.input, translated: $1.translated, showsSeparator: $0 < segments.count - 1) }
        } else {
            plainText.isEmpty ? [] : [.plain(revision: revision, text: plainText, isStreaming: isTranslating)]
        }
        if isTranslating { entries.append(.loading) } else if entries.isEmpty { entries.append(.empty) }
        guard entries != lastAppliedEntries else { return }
        let previousIDs = lastAppliedEntries.map(\.id)
        lastAppliedEntries = entries
        listView.apply(entries, animated: !previousIDs.isEmpty && previousIDs != entries.map(\.id) && !UIAccessibility.isReduceMotionEnabled)
    }

    private func markdownContent(for text: String, isSecondary: Bool, isStreaming: Bool) -> MarkdownContent {
        let key = CacheKey(text: text, isSecondary: isSecondary, isStreaming: isStreaming)
        if let cached = contentCache[key] { return cached }
        if contentCache.count > 128 { contentCache.removeAll() }
        let theme = isSecondary ? secondaryTheme : primaryTheme
        let parsed = MarkdownParser().parse(text, isStreaming: isStreaming)
        let content = MarkdownContent(blocks: parsed.document, rendered: parsed.renderedContent(theme: theme), highlightMaps: parsed.highlightMaps(theme: theme))
        contentCache[key] = content
        return content
    }

    private func measureHeight(text: String, isSecondary: Bool, isStreaming: Bool, width: CGFloat) -> CGFloat {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, width > 0 else { return 0 }
        let sizingView = isSecondary ? secondarySizingView : primarySizingView
        sizingView.setContentImmediately(markdownContent(for: text, isSecondary: isSecondary, isStreaming: isStreaming))
        return ceil(sizingView.boundingSize(for: width).height)
    }

    private func registerRows() {
        let inset = TranslationRowView.horizontalInset
        listView.rows {
            ListRow(TranslationPlainRowView.self)
                .when { if case .plain = $0 { true } else { false } }
                .height { [weak self] entry, context in
                    guard let self, case let .plain(_, text, isStreaming) = entry else { return 0 }
                    return measureHeight(text: text, isSecondary: false, isStreaming: isStreaming, width: max(1, context.width - inset * 2))
                        + TranslationPlainRowView.verticalInset * 2
                }
                .configure { [weak self] row, entry, _ in
                    guard let self, case let .plain(revision, text, isStreaming) = entry else { return }
                    row.configure(markdownContent(for: text, isSecondary: false, isStreaming: isStreaming), theme: primaryTheme, id: "translation-plain-\(revision)", isStreaming: isStreaming, scrollView: listView)
                }

            ListRow(TranslationSegmentRowView.self)
                .when { if case .segment = $0 { true } else { false } }
                .height { [weak self] entry, context in
                    guard let self, case let .segment(_, input, translated, showsSeparator) = entry else { return 0 }
                    let width = max(1, context.width - inset * 2)
                    return TranslationSegmentRowView.totalHeight(
                        sourceHeight: measureHeight(text: input, isSecondary: true, isStreaming: false, width: width),
                        translatedHeight: measureHeight(text: translated, isSecondary: false, isStreaming: false, width: width),
                        showsSeparator: showsSeparator,
                    )
                }
                .configure { [weak self] row, entry, _ in
                    guard let self, case let .segment(id, input, translated, showsSeparator) = entry else { return }
                    let source = input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : markdownContent(for: input, isSecondary: true, isStreaming: false)
                    row.configure(id: id, source: source, translated: markdownContent(for: translated, isSecondary: false, isStreaming: false), themes: (secondaryTheme, primaryTheme), showsSeparator: showsSeparator, scrollView: listView)
                }

            ListRow(TranslationLoadingRowView.self).when { $0 == .loading }.height { _, _ in 44 }
                .configure { row, _, _ in row.startAnimating() }
            ListRow(TranslationEmptyRowView.self).when { $0 == .empty }.height { _, _ in 64 }
                .configure { row, _, _ in row.configure(text: String(localized: "(Empty Content)")) }
        }
    }
}

@MainActor
private final class TranslationMarkdownView: MarkdownStreamView {
    private enum InlineDecorationCacheKey: Hashable { case identity }
    static let revealDuration: TimeInterval = 0.35
    static let reveal = LTXFadeInAnimator.Configuration(duration: revealDuration, stagger: LTXStaggerSchedule(interval: 0.02, maxTotalDelay: 0.2), curve: .linear, maxBatches: 32)
    private var appliedContent: MarkdownContent?
    override var inlineDecorationCacheKey: AnyHashable? { AnyHashable(InlineDecorationCacheKey.identity) }
    convenience init() { self.init(viewProvider: ReusableViewProvider()) }

    override init(viewProvider: ReusableViewProvider) {
        super.init(viewProvider: viewProvider)
        theme = Self.primaryTheme(from: theme)
        throttleInterval = 1 / 60
        animator = LTXFadeInAnimator(configuration: Self.reveal)
        contextViewFadeDuration = Self.revealDuration
        defersLayoutDuringContentUpdate = true
        textLabelView.tiledDrawing = .init()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("Use init(viewProvider:)") }

    func apply(_ content: MarkdownContent?, theme: MarkdownTheme, isStreaming: Bool = false, forceImmediate: Bool, scrollView: UIScrollView?) {
        trackedScrollView = scrollView
        guard let content else {
            isHidden = true
            appliedContent = nil
            reset()
            return
        }
        isHidden = false
        if forceImmediate || content !== appliedContent {
            appliedContent = content
            if forceImmediate || !isStreaming {
                setContentImmediately(content, theme: theme)
            } else {
                if self.theme != theme { self.theme = theme }
                setContent(content)
            }
        } else if self.theme != theme {
            self.theme = theme
        }
    }

    static func primaryTheme(from base: MarkdownTheme? = nil) -> MarkdownTheme {
        let base = base ?? .default
        var theme = base
        theme.colors.selectionBackground = nil
        theme.spacings.paragraph = 12
        theme.spacings.list = 0
        theme.colors.codeBackground = UIColor { traits in
            let resolved = base.colors.codeBackground.resolvedColor(with: traits)
            return resolved.withAlphaComponent(resolved.cgColor.alpha * 0.5)
        }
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
            if let style = (text.attribute(.paragraphStyle, at: last.location, effectiveRange: nil) as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle {
                style.paragraphSpacing = 0
                text.addAttribute(.paragraphStyle, value: style, range: last)
            }
        }
        super.applyDocument(text, newContextViews: newContextViews, animated: animated)
    }
}

@MainActor
private class TranslationRowView: ListRowView {
    static let horizontalInset: CGFloat = 16
    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
    }
    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

@MainActor
private final class TranslationPlainRowView: TranslationRowView {
    static let verticalInset: CGFloat = 8
    private let markdownView = TranslationMarkdownView()
    private var currentIdentity: String?

    override init(frame: CGRect) {
        super.init(frame: frame)
        addSubview(markdownView)
    }

    func configure(_ content: MarkdownContent, theme: MarkdownTheme, id: String, isStreaming: Bool, scrollView: UIScrollView?) {
        let isFirstFill = currentIdentity != id
        currentIdentity = id
        markdownView.streamIdentity = id
        let animates = isStreaming && !UIAccessibility.isReduceMotionEnabled
        markdownView.isStreaming = animates
        markdownView.apply(content, theme: theme, isStreaming: animates, forceImmediate: isFirstFill, scrollView: scrollView)
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        markdownView.frame = CGRect(x: Self.horizontalInset, y: Self.verticalInset, width: max(0, bounds.width - Self.horizontalInset * 2), height: max(0, bounds.height - Self.verticalInset * 2))
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        markdownView.textLabelView.clearSelection()
    }
}

@MainActor
private final class TranslationSegmentRowView: TranslationRowView {
    private static let verticalInset: CGFloat = 10, sourceGap: CGFloat = 6, separatorTop: CGFloat = 12, separatorHeight: CGFloat = 0.5
    private let sourceView = TranslationMarkdownView()
    private let translatedView = TranslationMarkdownView()
    private let separatorView = UIView()
    private var currentSegmentID: UUID?
    private var hasSourceContent = false, showsSeparator = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        sourceView.alpha = 0.78
        for view in [sourceView, translatedView] {
            view.isStreaming = false
            addSubview(view)
        }
        separatorView.backgroundColor = UIColor.separator.withAlphaComponent(0.35)
        addSubview(separatorView)
    }

    static func totalHeight(sourceHeight: CGFloat, translatedHeight: CGFloat, showsSeparator: Bool) -> CGFloat {
        ceil(verticalInset * 2 + (sourceHeight > 0 ? sourceHeight + sourceGap : 0) + translatedHeight + (showsSeparator ? separatorTop + separatorHeight : 0))
    }

    func configure(id: UUID, source: MarkdownContent?, translated: MarkdownContent, themes: (source: MarkdownTheme, translated: MarkdownTheme), showsSeparator: Bool, scrollView: UIScrollView?) {
        let idChanged = currentSegmentID != id
        currentSegmentID = id
        hasSourceContent = source != nil
        self.showsSeparator = showsSeparator
        sourceView.apply(source, theme: themes.source, forceImmediate: idChanged, scrollView: scrollView)
        translatedView.apply(translated, theme: themes.translated, forceImmediate: idChanged, scrollView: scrollView)
        separatorView.isHidden = !showsSeparator
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let width = max(0, bounds.width - Self.horizontalInset * 2)
        var cursorY = Self.verticalInset
        if hasSourceContent {
            let height = ceil(sourceView.boundingSize(for: width).height)
            sourceView.frame = CGRect(x: Self.horizontalInset, y: cursorY, width: width, height: height)
            cursorY += height + Self.sourceGap
        } else {
            sourceView.frame = .zero
        }
        let translatedHeight = ceil(translatedView.boundingSize(for: width).height)
        translatedView.frame = CGRect(x: Self.horizontalInset, y: cursorY, width: width, height: translatedHeight)
        separatorView.frame = showsSeparator
            ? CGRect(x: Self.horizontalInset, y: cursorY + translatedHeight + Self.separatorTop, width: width, height: Self.separatorHeight)
            : .zero
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        sourceView.textLabelView.clearSelection()
        translatedView.textLabelView.clearSelection()
    }
}

@MainActor
private final class TranslationLoadingRowView: TranslationRowView {
    private let indicator = UIActivityIndicatorView(style: .medium)
    override init(frame: CGRect) {
        super.init(frame: frame)
        indicator.hidesWhenStopped = false
        addSubview(indicator)
    }
    func startAnimating() { if !indicator.isAnimating { indicator.startAnimating() } }
    override func layoutSubviews() {
        super.layoutSubviews()
        indicator.sizeToFit()
        indicator.center = CGPoint(x: bounds.midX, y: bounds.midY)
    }
}

@MainActor
private final class TranslationEmptyRowView: TranslationRowView {
    private let label = UILabel()
    override init(frame: CGRect) {
        super.init(frame: frame)
        label.font = .preferredFont(forTextStyle: .body)
        label.textColor = .secondaryLabel
        label.textAlignment = .center
        label.numberOfLines = 0
        addSubview(label)
    }
    func configure(text: String) {
        label.text = text
        setNeedsLayout()
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        label.frame = bounds.insetBy(dx: Self.horizontalInset, dy: 8)
    }
}
