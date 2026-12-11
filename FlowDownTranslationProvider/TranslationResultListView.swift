import Foundation
import ListViewKit
import Litext
import LitextAnimation
import MarkdownParser
import MarkdownView
import QuartzCore
import UIKit

@MainActor
final class TranslationResultListContainerView: UIView {
    struct Snapshot: Equatable {
        let revision: Int, isStructured: Bool, isTranslating: Bool, plainText: String, segments: [TranslationSegment]
    }

    enum Entry: Identifiable, Hashable {
        case plain(revision: Int, text: String, isStreaming: Bool)
        case segment(id: UUID, input: String, translated: String, showsSeparator: Bool, isStreaming: Bool)
        case loading, empty
        var id: String {
            switch self {
            case let .plain(revision, _, _): "p-\(revision)"
            case let .segment(id, _, _, _, _): "s-\(id.uuidString)"
            case .loading: "loading"
            case .empty: "empty"
            }
        }
    }

    private struct ContentKey: Hashable { let text: String, isSecondary: Bool, isStreaming: Bool }
    private struct HeightKey: Hashable { let content: ContentKey, widthHalfPoints: Int }

    @MainActor
    private final class DisplayLinkProxy: NSObject {
        weak var owner: TranslationResultListContainerView?
        init(owner: TranslationResultListContainerView) { self.owner = owner }
        @objc func tick(_ link: CADisplayLink) {
            link.invalidate()
            owner?.displayLink = nil
            owner?.flushPendingUpdate()
        }
    }

    let listView = TranslationListView()
    var entries: [Entry] { listView.content }
    private var primaryTheme = TranslationMarkdownView.makeTheme(), secondaryTheme = TranslationMarkdownView.makeTheme(secondary: true)
    private var contentCache: [ContentKey: MarkdownContent] = [:], heightCache: [HeightKey: CGFloat] = [:]
    private let primarySizingView = TranslationMarkdownView(), secondarySizingView = TranslationMarkdownView()
    private var lastAppliedSnapshot: Snapshot?, pendingSnapshot: Snapshot?, lastAppliedEntries: [Entry] = []
    private nonisolated(unsafe) var displayLink: CADisplayLink?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        (primarySizingView.theme, secondarySizingView.theme) = (primaryTheme, secondaryTheme)
        (listView.backgroundColor, listView.alwaysBounceVertical, listView.alwaysBounceHorizontal, listView.showsHorizontalScrollIndicator) = (.clear, true, false, false)
        (listView.preparationRange, listView.contentInset) = (.viewports(ahead: 2, behind: 1), UIEdgeInsets(top: 8, left: 0, bottom: 8, right: 0))
        addSubview(listView)
        registerRows()
        _ = registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: TranslationResultListContainerView, _) in
            (self.primaryTheme, self.secondaryTheme) = (TranslationMarkdownView.makeTheme(), TranslationMarkdownView.makeTheme(secondary: true))
            (self.primarySizingView.theme, self.secondarySizingView.theme) = (self.primaryTheme, self.secondaryTheme)
            (self.contentCache, self.heightCache) = ([:], [:])
            self.listView.reloadData()
        }
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError("init(coder:) has not been implemented") }
    deinit { displayLink?.invalidate() }
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { stopDisplayLink() } else if pendingSnapshot != nil { flushPendingUpdate() }
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        if listView.frame != bounds { listView.frame = bounds }
    }

    func scheduleUpdate(_ snapshot: Snapshot) {
        pendingSnapshot = snapshot
        if window == nil || lastAppliedSnapshot == nil || snapshot.revision != lastAppliedSnapshot?.revision || snapshot.isTranslating != lastAppliedSnapshot?.isTranslating {
            stopDisplayLink()
            flushPendingUpdate()
        } else if displayLink == nil {
            let link = CADisplayLink(target: DisplayLinkProxy(owner: self), selector: #selector(DisplayLinkProxy.tick(_:)))
            link.add(to: .main, forMode: .common)
            displayLink = link
        }
    }

    func flushPendingUpdate() {
        guard let snapshot = pendingSnapshot else { return }
        pendingSnapshot = nil
        let revisionChanged = lastAppliedSnapshot.map { $0.revision != snapshot.revision } ?? false
        if revisionChanged { (contentCache, heightCache) = ([:], [:]) }
        lastAppliedSnapshot = snapshot

        var entries: [Entry] = if snapshot.isStructured {
            snapshot.segments.enumerated().map { i, seg in
                .segment(id: seg.id, input: seg.input, translated: seg.translated, showsSeparator: i < snapshot.segments.count - 1, isStreaming: snapshot.isTranslating && i == snapshot.segments.count - 1)
            }
        } else {
            snapshot.plainText.isEmpty ? [] : [.plain(revision: snapshot.revision, text: snapshot.plainText, isStreaming: snapshot.isTranslating)]
        }
        if snapshot.isTranslating { entries.append(.loading) } else if entries.isEmpty { entries.append(.empty) }
        guard entries != lastAppliedEntries else { return }

        let previous = lastAppliedEntries
        lastAppliedEntries = entries
        if !revisionChanged, entries.count == previous.count, zip(entries, previous).allSatisfy({ $0.id == $1.id }) {
            for (next, old) in zip(entries, previous) where next != old { listView.update(next) }
            return
        }
        listView.apply(entries, animated: !revisionChanged && !previous.isEmpty && !UIAccessibility.isReduceMotionEnabled)
        if revisionChanged { listView.setContentOffset(CGPoint(x: 0, y: -listView.contentInset.top), animated: false) }
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
    }

    private func markdownContent(for text: String, isSecondary: Bool, isStreaming: Bool) -> MarkdownContent {
        let key = ContentKey(text: text, isSecondary: isSecondary, isStreaming: isStreaming)
        if let cached = contentCache[key] { return cached }
        if contentCache.count >= 256 { contentCache.removeAll() }
        let (theme, parsed) = (isSecondary ? secondaryTheme : primaryTheme, MarkdownParser().parse(text, isStreaming: isStreaming))
        var content: MarkdownContent!
        traitCollection.performAsCurrent { content = MarkdownContent(blocks: parsed.document, rendered: parsed.renderedContent(theme: theme), highlightMaps: parsed.highlightMaps(theme: theme)) }
        contentCache[key] = content
        return content
    }

    private func measureHeight(text: String, isSecondary: Bool, isStreaming: Bool, width: CGFloat) -> CGFloat {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, width > 0 else { return 0 }
        let key = HeightKey(content: ContentKey(text: text, isSecondary: isSecondary, isStreaming: isStreaming), widthHalfPoints: Int((width * 2).rounded()))
        if let cached = heightCache[key] { return cached }
        if heightCache.count >= 512 { heightCache.removeAll() }
        let sizingView = isSecondary ? secondarySizingView : primarySizingView
        sizingView.setContentImmediately(markdownContent(for: text, isSecondary: isSecondary, isStreaming: isStreaming))
        let height = ceil(sizingView.boundingSize(for: width).height)
        heightCache[key] = height
        return height
    }

    private func segmentHeights(_ input: String, _ translated: String, streaming: Bool, width: CGFloat) -> (source: CGFloat, translated: CGFloat) {
        (measureHeight(text: input, isSecondary: true, isStreaming: streaming, width: width), measureHeight(text: translated, isSecondary: false, isStreaming: streaming, width: width))
    }

    private func registerRows() {
        let inset = TranslationRowView.horizontalInset
        listView.rows {
            ListRow(TranslationPlainRowView.self)
                .when { if case .plain = $0 { true } else { false } }
                .height { [weak self] entry, ctx in
                    guard let self, case let .plain(_, text, isStreaming) = entry else { return 0 }
                    return measureHeight(text: text, isSecondary: false, isStreaming: isStreaming, width: max(1, ctx.width - inset * 2)) + TranslationPlainRowView.verticalInset * 2
                }
                .configure { [weak self] row, entry, _ in
                    guard let self, case let .plain(rev, text, isStreaming) = entry else { return }
                    row.configure(markdownContent(for: text, isSecondary: false, isStreaming: isStreaming), theme: primaryTheme, id: "translation-plain-\(rev)", isStreaming: isStreaming, scrollView: listView)
                }
            ListRow(TranslationSegmentRowView.self)
                .when { if case .segment = $0 { true } else { false } }
                .height { [weak self] entry, ctx in
                    guard let self, case let .segment(_, input, translated, sep, streaming) = entry else { return 0 }
                    let h = segmentHeights(input, translated, streaming: streaming, width: max(1, ctx.width - inset * 2))
                    return TranslationSegmentRowView.totalHeight(sourceHeight: h.source, translatedHeight: h.translated, showsSeparator: sep)
                }
                .configure { [weak self] row, entry, ctx in
                    guard let self, case let .segment(id, input, translated, sep, streaming) = entry else { return }
                    let width = max(1, ctx.width - inset * 2)
                    let h = segmentHeights(input, translated, streaming: streaming, width: width)
                    let src = input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : markdownContent(for: input, isSecondary: true, isStreaming: streaming)
                    let dst = translated.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : markdownContent(for: translated, isSecondary: false, isStreaming: streaming)
                    row.configure(id: id, source: src, translated: dst, themes: (secondaryTheme, primaryTheme), metrics: (width, h.source, h.translated), isStreaming: streaming, showsSeparator: sep, scrollView: listView) { [weak self] w in
                        self?.segmentHeights(input, translated, streaming: streaming, width: w) ?? (0, 0)
                    }
                }
            ListRow(TranslationLoadingRowView.self).when { $0 == .loading }.height { _, _ in 44 }.configure { row, _, _ in row.startAnimating() }
            ListRow(TranslationEmptyRowView.self).when { $0 == .empty }.height { _, _ in 64 }.configure { _, _, _ in }
        }
    }
}

@MainActor
final class TranslationListView: ListView<TranslationResultListContainerView.Entry> {
    typealias Entry = TranslationResultListContainerView.Entry
    private var retained: [(id: Entry.ID, view: ListRowView, registration: Int)] = []
    private var recyclingID: Entry.ID?, mountingID: Entry.ID?

    override func recycleRow(with identifier: Entry.ID) -> ListRowView? {
        recyclingID = identifier
        defer { recyclingID = nil }
        return super.recycleRow(with: identifier)
    }
    override func enqueueReusableRowView(_ view: ListRowView, forRegistrationAt registrationIndex: Int) {
        guard let id = recyclingID else { return super.enqueueReusableRowView(view, forRegistrationAt: registrationIndex) }
        retained.removeAll { $0.id == id }
        retained.append((id, view, registrationIndex))
        while retained.count > 64 {
            let evicted = retained.removeFirst()
            super.enqueueReusableRowView(evicted.view, forRegistrationAt: evicted.registration)
        }
    }
    override func mountRowView(at index: Int) {
        mountingID = content[index].id
        defer { mountingID = nil }
        super.mountRowView(at: index)
    }
    override func dequeueReusableRowView(forRegistrationAt registrationIndex: Int) -> ListRowView? {
        guard let id = mountingID, let idx = retained.firstIndex(where: { $0.id == id && $0.registration == registrationIndex }) else {
            return super.dequeueReusableRowView(forRegistrationAt: registrationIndex)
        }
        return retained.remove(at: idx).view
    }
    override func apply(_ newItems: [Entry], animated: Bool = false) {
        super.apply(newItems, animated: animated)
        let activeIDs = Set(newItems.map(\.id))
        retained.removeAll { !activeIDs.contains($0.id) }
    }
    override func reloadData() {
        retained.removeAll()
        super.reloadData()
    }
    override func layoutContent() {
        super.layoutContent()
        for case let row as TranslationRowView in visibleRowViews { row.updateTilesAfterListLayout() }
    }
}

@MainActor
private final class TranslationMarkdownView: MarkdownStreamView {
    private enum InlineDecorationCacheKey: Hashable { case identity }
    static let revealDuration: TimeInterval = 0.35
    static let reveal = LTXFadeInAnimator.Configuration(duration: revealDuration, stagger: LTXStaggerSchedule(interval: 0.02, maxTotalDelay: 0.2), curve: .linear, maxBatches: 32)
    private var appliedContent: MarkdownContent?, finishesStreamWhenStill = false, revealObservation: NSKeyValueObservation?
    override var inlineDecorationCacheKey: AnyHashable? { AnyHashable(InlineDecorationCacheKey.identity) }

    convenience init() { self.init(viewProvider: ReusableViewProvider()) }
    override init(viewProvider: ReusableViewProvider) {
        super.init(viewProvider: viewProvider)
        (theme, throttleInterval, animator, contextViewFadeDuration, defersLayoutDuringContentUpdate, textLabelView.tiledDrawing) = (Self.makeTheme(), 1 / 60, LTXFadeInAnimator(configuration: Self.reveal), Self.revealDuration, true, .init())
        revealObservation = streamLabel.observe(\.isAnimating) { [weak self] _, _ in
            DispatchQueue.main.async { [weak self] in
                guard let self, finishesStreamWhenStill, !streamLabel.isAnimating else { return }
                (finishesStreamWhenStill, isStreaming) = (false, false)
            }
        }
    }
    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError("Use init(viewProvider:)") }

    func apply(_ content: MarkdownContent?, theme: MarkdownTheme, identity: String, isStreaming: Bool, isFirstFill: Bool, scrollView: UIScrollView?) {
        (trackedScrollView, streamIdentity) = (scrollView, identity)
        guard let content else {
            (finishesStreamWhenStill, self.isStreaming, isHidden, appliedContent) = (false, false, true, nil)
            return reset()
        }
        isHidden = false
        let animates = !UIAccessibility.isReduceMotionEnabled
        if !isStreaming, animates, !isFirstFill, self.isStreaming { finishesStreamWhenStill = true }
        else { (finishesStreamWhenStill, self.isStreaming) = (false, isStreaming && animates) }
        if isFirstFill || content !== appliedContent {
            appliedContent = content
            if isFirstFill || !self.isStreaming { setContentImmediately(content, theme: theme) }
            else {
                if self.theme != theme { self.theme = theme }
                setContent(content)
            }
        } else if self.theme != theme { self.theme = theme }
        if finishesStreamWhenStill, !streamLabel.isAnimating { (finishesStreamWhenStill, self.isStreaming) = (false, false) }
    }

    func updateTilesAfterListLayout() {
        if let tiles = textLabelView.tiledDrawing, textLabelView.bounds.height > tiles.threshold { textLabelView.setNeedsLayout() }
    }

    static func makeTheme(secondary: Bool = false) -> MarkdownTheme {
        var theme = MarkdownTheme.default
        let baseCodeBackground = theme.colors.codeBackground
        (theme.colors.selectionBackground, theme.spacings.paragraph, theme.spacings.list) = (nil, secondary ? 8 : 12, 0)
        theme.colors.codeBackground = UIColor {
            let resolved = baseCodeBackground.resolvedColor(with: $0)
            return resolved.withAlphaComponent(resolved.cgColor.alpha * 0.5)
        }
        if secondary { (theme.colors.body, theme.colors.code) = (.secondaryLabel, .secondaryLabel) }
        return theme
    }

    override func applyDocument(_ document: NSAttributedString, newContextViews: [UIView], animated: Bool) {
        let text = NSMutableAttributedString(attributedString: document)
        while text.length > 0, [10, 13].contains((text.string as NSString).character(at: text.length - 1)) { text.deleteCharacters(in: NSRange(location: text.length - 1, length: 1)) }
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
    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func updateTilesAfterListLayout() {}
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
        markdownView.apply(content, theme: theme, identity: id, isStreaming: isStreaming, isFirstFill: isFirstFill, scrollView: scrollView)
        setNeedsLayout()
    }
    override func updateTilesAfterListLayout() { markdownView.updateTilesAfterListLayout() }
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
    private let sourceView = TranslationMarkdownView(), translatedView = TranslationMarkdownView(), separatorView = UIView()
    private var currentSegmentID: UUID?
    private var metrics: (width: CGFloat, source: CGFloat, translated: CGFloat) = (0, 0, 0)
    private var measureForWidth: ((CGFloat) -> (source: CGFloat, translated: CGFloat))?
    override init(frame: CGRect) {
        super.init(frame: frame)
        sourceView.alpha = 0.78
        separatorView.backgroundColor = UIColor { UIColor.separator.resolvedColor(with: $0).withAlphaComponent(0.35) }
        [sourceView, translatedView, separatorView].forEach(addSubview)
    }
    static func totalHeight(sourceHeight: CGFloat, translatedHeight: CGFloat, showsSeparator: Bool) -> CGFloat {
        let body = sourceHeight > 0 && translatedHeight > 0 ? sourceHeight + sourceGap + translatedHeight : sourceHeight + translatedHeight
        return ceil(verticalInset * 2 + body + (showsSeparator ? separatorTop + separatorHeight : 0))
    }
    func configure(id: UUID, source: MarkdownContent?, translated: MarkdownContent?, themes: (source: MarkdownTheme, translated: MarkdownTheme), metrics: (width: CGFloat, source: CGFloat, translated: CGFloat), isStreaming: Bool, showsSeparator: Bool, scrollView: UIScrollView?, measureForWidth: @escaping (CGFloat) -> (source: CGFloat, translated: CGFloat)) {
        let idChanged = currentSegmentID != id
        (currentSegmentID, self.metrics, self.measureForWidth, separatorView.isHidden) = (id, metrics, measureForWidth, !showsSeparator)
        sourceView.apply(source, theme: themes.source, identity: "translation-segment-source-\(id.uuidString)", isStreaming: isStreaming, isFirstFill: idChanged, scrollView: scrollView)
        translatedView.apply(translated, theme: themes.translated, identity: "translation-segment-translated-\(id.uuidString)", isStreaming: isStreaming, isFirstFill: idChanged, scrollView: scrollView)
        setNeedsLayout()
    }
    override func updateTilesAfterListLayout() {
        sourceView.updateTilesAfterListLayout()
        translatedView.updateTilesAfterListLayout()
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        let width = max(0, bounds.width - Self.horizontalInset * 2)
        if width > 0, abs(width - metrics.width) > 0.5, let measured = measureForWidth?(width) { metrics = (width, measured.source, measured.translated) }
        let hasSource = !sourceView.isHidden && metrics.source > 0, hasTranslated = !translatedView.isHidden && metrics.translated > 0
        var y = Self.verticalInset
        sourceView.frame = hasSource ? CGRect(x: Self.horizontalInset, y: y, width: width, height: metrics.source) : .zero
        if hasSource { y += metrics.source + (hasTranslated ? Self.sourceGap : 0) }
        translatedView.frame = hasTranslated ? CGRect(x: Self.horizontalInset, y: y, width: width, height: metrics.translated) : .zero
        if hasTranslated { y += metrics.translated }
        separatorView.frame = separatorView.isHidden ? .zero : CGRect(x: Self.horizontalInset, y: y + Self.separatorTop, width: width, height: Self.separatorHeight)
    }
    override func prepareForReuse() {
        super.prepareForReuse()
        measureForWidth = nil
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
        indicator.center = CGPoint(x: bounds.midX, y: bounds.midY)
    }
}

@MainActor
private final class TranslationEmptyRowView: TranslationRowView {
    private let label = UILabel()
    override init(frame: CGRect) {
        super.init(frame: frame)
        (label.font, label.textColor, label.textAlignment, label.numberOfLines, label.text) = (.preferredFont(forTextStyle: .body), .secondaryLabel, .center, 0, String(localized: "(Empty Content)"))
        addSubview(label)
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        label.frame = bounds.insetBy(dx: Self.horizontalInset, dy: 8)
    }
}
