import AlertController
import Combine
import ListViewKit
import Litext
import MarkdownView
import SnapKit
import Storage
import UIKit

final class MessageListView: UIView, UIScrollViewDelegate {
    static let rowHorizontalPadding: CGFloat = 20
    static let rowReadableWidth: CGFloat = 730
    static let rowSpacing: CGFloat = 16

    let listView = RetainingListView()
    var contentSize: CGSize { listView.contentSize }
    var entries: [Entry] { listView.content }

    private let updateQueue = DispatchQueue(label: "MessageListView.UpdateQueue", qos: .userInteractive)
    private var isFirstLoad = true
    private let autoScrollTolerance: CGFloat = 2
    private var isAutoScrollingToBottom = true
    private(set) var pendingFocusMessageID: Message.ID? { didSet { readingPosition = nil } }
    /// Where the conversation was read before its session was replaced (its data area changed): the row at the top of the
    /// list, and how much of it was above. Gone with `pendingFocusMessageID`.
    private var readingPosition: (row: Entry.ID, above: CGFloat)?
    private var viewCancellables = Set<AnyCancellable>()
    private var sessionScopedCancellables = Set<AnyCancellable>()

    var session: ConversationSession! {
        didSet {
            isFirstLoad = true
            pendingFocusMessageID = nil
            if oldValue?.id == session.id { readingPosition = currentReadingPosition() }
            alpha = 0
            sessionScopedCancellables.removeAll()
            updateQueue.async { [weak self] in
                guard let self else { return }
                pendingThoughtFlush?.cancel()
                pendingThoughtFlush = nil
                inlineStepsUpstream.reset()
                wasExecuting = false
            }
            let sessionID = session.id
            Publishers.CombineLatest(
                Publishers.CombineLatest4(
                    session.messagesDidChange,
                    session.activityText.removeDuplicates(),
                    ConversationSessionManager.shared.executingSessionsPublisher.map { $0.contains(sessionID) }.removeDuplicates(),
                    InlineActivityStepsSetting.publisher,
                ),
                session.loadState.removeDuplicates(),
            )
            .receive(on: updateQueue)
            .sink { [weak self] values, loadState in
                let (v1, v2, isExecuting, showsSteps) = values
                self?.updateFromUpstreamPublisher(v1.0, v1.1, isLoading: v2, isExecuting: isExecuting, showsSteps: showsSteps, loadState: loadState)
            }
            .store(in: &sessionScopedCancellables)
            session.userDidSendMessage.sink { [weak self] _ in
                guard let self else { return }
                pendingFocusMessageID = nil
                isAutoScrollingToBottom = true
            }.store(in: &sessionScopedCancellables)
        }
    }

    var contentSafeAreaInsets: UIEdgeInsets = .zero { didSet { setNeedsLayout() } }
    var scrollIndicatorInsets: UIEdgeInsets = .zero { didSet { setNeedsLayout() } }

    static func listRowInsets(for width: CGFloat) -> UIEdgeInsets { listRowInsets(for: width, contentWidth: MessageContentWidth.current) }
    static func listRowInsets(for width: CGFloat, contentWidth: MessageContentWidth) -> UIEdgeInsets {
        let side = contentWidth == .compact ? max(rowHorizontalPadding, ((width - rowReadableWidth) / 2).rounded(.down)) : rowHorizontalPadding
        return UIEdgeInsets(top: 0, left: side, bottom: rowSpacing, right: side)
    }

    var theme: MarkdownTheme = ChatMarkdownView.chatTheme(from: .default) {
        didSet {
            guard oldValue != theme else { return }
            markdownSizingViewPool.removeAll()
            listView.reloadData()
        }
    }

    #if !targetEnvironment(macCatalyst)
        var onPullToNewConversationUpdate: ((PullToNewConversation.Update) -> Void)?
        var onPullToNewConversation: (() -> Void)?
        private var pullToNewConversation = PullToNewConversation()
        private var lastPullUpdate = PullToNewConversation.Update.hidden
        var pullOverscroll: CGFloat { listView.minimumContentOffset.y - listView.contentOffset.y }

        private func reportPull(_ update: PullToNewConversation.Update) {
            guard update != lastPullUpdate else { return }
            lastPullUpdate = update
            onPullToNewConversationUpdate?(update)
        }
        func cancelPullToNewConversation() {
            pullToNewConversation.cancel()
            reportPull(.hidden)
        }
    #endif

    weak var openTrace: TraceController?
    private(set) lazy var messageMenuHost: MenuHost = MenuHost.makeMessageHost(for: self)
    var lastContextMenuReference: (id: Message.ID, view: WeakViewBox)?
    private(set) lazy var markdownSizingViewPool = MarkdownSizingViewPool()

    final class WeakViewBox {
        weak var view: UIView?
        init(_ view: UIView) { self.view = view }
    }
    let markdownPackageCache = MarkdownPackageCache()
    let toolReasons = ToolReasonCache()
    /// How high the pictures of a row may be. The height kept free for a row and the row on the screen go by the same number,
    /// also after the screen has turned: `setAttachmentLimits` hands a new one to both.
    private(set) var attachmentPreviewHeightLimit: CGFloat = 240
    private(set) lazy var attachmentDisplayScale: CGFloat = traitCollection.displayScale
    private var inlineStepsUpstream = InlineStepsUpstream()
    private var pendingThoughtFlush: DispatchWorkItem?
    /// The session's `loadState` as last received (read and written on `updateQueue` only).
    private var latestLoadState: ConversationSession.LoadState = .loaded
    /// Tracks execution transitions on `updateQueue` so finishing a turn scrolls newly revealed written-file cards into view.
    private var wasExecuting = false

    /// Why the conversation's rows are not shown yet, as a row of its own (Ato 6170): nothing while it opens (never a
    /// reply's "Thinking…" row), a line while it downloads or opens slowly. A file that cannot be opened shows its reason
    /// in the session's red error row (`FDConvSession.rebuild`).
    static func loadNotice(for state: ConversationSession.LoadState) -> Entry? {
        switch state {
        case .loading, .loaded, .failed: nil
        case .loadingSlowly: .hint("Load.slow", String(localized: "Opening this conversation is taking longer than usual. It will appear here when it is ready."))
        case .downloading: .hint("Load.downloading", String(localized: "This conversation is still downloading from iCloud. It will appear here when the download finishes."))
        case let .downloadFailed(reason):
            .hint("Load.downloadFailed", String(localized: "This conversation could not be downloaded from iCloud: \(downloadFailureReason(reason)). FlowDown keeps trying, and it will appear here when the download finishes."))
        }
    }

    /// iCloud's reason without its closing full stop, so the notice reads as one sentence.
    static func downloadFailureReason(_ reason: String) -> String {
        var trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = trimmed.last, ".。".contains(last) { trimmed.removeLast() }
        return trimmed.isEmpty ? reason : trimmed
    }

    init() {
        super.init(frame: .zero)
        listView.delegate = self
        registerRows()
        listView.preparedRowHeight = { [weak self] entry, listWidth in
            guard let self, case let .aiContent(_, message, attachments) = entry else { return nil }
            return aiRowHeight(for: message, attachments: attachments, of: entry, inListWidth: listWidth, buildsRow: false)
        }
        listView.preparationRange = .viewports(ahead: 3, behind: 1)
        listView.alwaysBounceVertical = true
        listView.alwaysBounceHorizontal = false
        listView.contentInsetAdjustmentBehavior = .never
        listView.automaticallyAdjustsScrollIndicatorInsets = false
        listView.showsHorizontalScrollIndicator = false
        addSubview(listView)
        listView.snp.makeConstraints { $0.edges.equalToSuperview() }

        MarkdownTheme.fontScaleDidChange.ensureMainThread().sink { [weak self] _ in
            guard let self else { return }
            theme = ChatMarkdownView.chatTheme(from: .default)
            updateList()
        }.store(in: &viewCancellables)
        MessageContentWidth.didChange.sink { [weak self] _ in
            self?.listView.reloadData()
            self?.setNeedsLayout()
        }.store(in: &viewCancellables)
    }
    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    override func layoutSubviews() {
        let wasNearBottom = isContentOffsetNearBottom()
        updateAttachmentLimits()
        super.layoutSubviews()
        listView.contentInset = contentSafeAreaInsets
        listView.scrollIndicatorInsets = scrollIndicatorInsets
        if isAutoScrollingToBottom || wasNearBottom {
            // Re-measure rows at the new width before reading maximumContentOffset.
            listView.layoutIfNeeded()
            let targetOffset = listView.maximumContentOffset
            if abs(listView.contentOffset.y - targetOffset.y) > autoScrollTolerance { listView.scroll(to: targetOffset) }
            if wasNearBottom { isAutoScrollingToBottom = true }
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        setNeedsLayout()
    }

    private func updateAttachmentLimits() {
        // Out of a window the list keeps what it had.
        guard let screen = window?.windowScene?.screen else { return }
        setAttachmentLimits(height: max(120, (screen.bounds.height * 0.3).rounded()), displayScale: screen.scale)
    }

    func setAttachmentLimits(height: CGFloat, displayScale: CGFloat) {
        guard height != attachmentPreviewHeightLimit || displayScale != attachmentDisplayScale else { return }
        attachmentPreviewHeightLimit = height
        attachmentDisplayScale = displayScale
        for case let row as AttachmentRowView in listView.mountedAndRetainedRows { applyAttachmentLimits(to: row) }
        listView.invalidateLayout()
    }

    func applyAttachmentLimits(to row: AttachmentRowView) {
        row.attachmentHeightLimit = attachmentPreviewHeightLimit
        row.displayScale = attachmentDisplayScale
    }

    private func updateAutoScrolling() { if isContentOffsetNearBottom() { isAutoScrollingToBottom = true } }
    private func isContentOffsetNearBottom() -> Bool { abs(listView.contentOffset.y - listView.maximumContentOffset.y) <= autoScrollTolerance }

    func handleLinkTapped(_ link: LinkPayload, in _: NSRange, at _: CGPoint) {
        MarkdownLinkTapHandler.handle(link, from: self)
    }

    /// Scrolls to the row showing `messageID`, waiting for the first load (or until rows finish loading) when the
    /// target row is not rendered yet (step 3, commit 3.6; Ato 5757 M6).
    func focus(onMessage messageID: Message.ID) {
        pendingFocusMessageID = messageID
        DispatchQueue.main.async { [weak self] in
            // The first load scrolls to the pending message itself instead of landing on the end.
            guard let self, !isFirstLoad, alpha > 0 else { return }
            if scrollToPendingFocus(animated: true) { pendingFocusMessageID = nil }
        }
    }

    @discardableResult
    private func scrollToPendingFocus(animated: Bool) -> Bool {
        if let readingPosition { return scroll(to: readingPosition) }
        guard let messageID = pendingFocusMessageID,
              let index = Self.entryIndex(showing: messageID, entryIDs: listView.content.map(\.id), messageOrder: session.messages.map(\.objectId))
        else { return false }
        layoutIfNeeded()
        isAutoScrollingToBottom = false
        // The list measures the rows around the target before jumping, so a far-off row lands where it really is.
        listView.scrollToRow(at: index, at: .top, animated: animated)
        return true
    }

    /// Nothing while the list follows its end.
    private func currentReadingPosition() -> (row: Entry.ID, above: CGFloat)? {
        guard !isAutoScrollingToBottom else { return nil }
        let top = listView.contentOffset.y
        guard let index = entries.indices.first(where: { listView.rectForRow(at: $0).maxY > top }) else { return nil }
        return (entries[index].id, top - listView.rectForRow(at: index).minY)
    }

    private func scroll(to position: (row: Entry.ID, above: CGFloat)) -> Bool {
        guard let index = entries.firstIndex(where: { $0.id == position.row }) else { return false }
        // A list that was laid out before its rows came counts as being at its end.
        isAutoScrollingToBottom = false
        layoutIfNeeded()
        // Measures the rows around it first.
        listView.scrollToRow(at: index, at: .top, animated: false)
        let offset = listView.rectForRow(at: index).minY + position.above
        listView.setContentOffset(CGPoint(x: listView.contentOffset.x, y: min(offset, listView.maximumContentOffset.y)), animated: false)
        return true
    }

    /// The row showing a message, or the nearest earlier one when the message is folded away or has no row of its own.
    static func entryIndex(showing messageID: Message.ID, entryIDs: [String], messageOrder: [Message.ID]) -> Int? {
        func index(of id: Message.ID) -> Int? {
            let contentIDs: Set = ["UserContent.\(id)", "AiContent.\(id)", "Error.\(id)", "ToolAttachments.\(id)"]
            return entryIDs.firstIndex { contentIDs.contains($0) } ?? entryIDs.firstIndex(of: "Activity.\(id)")
        }
        if let direct = index(of: messageID) { return direct }
        guard let position = messageOrder.firstIndex(of: messageID) else { return nil }
        return messageOrder[..<position].reversed().lazy.compactMap(index(of:)).first
    }

    func updateList(animated: Bool = false) {
        let isExecuting = ConversationSessionManager.shared.isSessionExecuting(session.id)
        var entries = entries(from: session.messages, isExecuting: isExecuting, showsSteps: InlineActivityStepsSetting.isEnabled())
        if let notice = Self.loadNotice(for: session.loadState.value) { entries.append(notice) }
        listView.apply(entries, animated: animated)
    }

    func updateFromUpstreamPublisher(
        _ messages: [Message], _ scrolling: Bool, isLoading: String?, isExecuting: Bool, showsSteps: Bool = false,
        loadState: ConversationSession.LoadState = .loaded,
    ) {
        assert(!Thread.isMainThread)
        let didFinishExecuting = wasExecuting && !isExecuting
        wasExecuting = isExecuting
        let effectiveScrolling = scrolling || didFinishExecuting
        latestLoadState = loadState
        var entries = entries(from: messages, isExecuting: isExecuting, showsSteps: showsSteps)
        if showsSteps {
            let shown = inlineStepsUpstream.receive(.init(entries: entries, scrolling: effectiveScrolling, isLoading: isLoading), now: CACurrentMediaTime())
            entries = shown.entries
            if let wait = shown.wait { scheduleThoughtFlush(after: wait) }
        } else {
            inlineStepsUpstream.clear()
        }
        present(entries, scrolling: effectiveScrolling, isLoading: isLoading)
    }

    private func present(_ entries: [Entry], scrolling: Bool, isLoading: String?) {
        assert(!Thread.isMainThread)
        var entries = entries
        for case let .aiContent(_, message, _) in entries where !message.content.isEmpty {
            _ = markdownPackageCache.package(for: message, theme: theme)
        }
        if Self.shouldShowActivityReporting(isLoading: isLoading, entries: entries), let isLoading {
            entries.append(.activityReporting(isLoading))
        }
        if let notice = Self.loadNotice(for: latestLoadState) { entries.append(notice) }
        Task { @MainActor [weak self] in
            guard let self else { return }
            if isFirstLoad || alpha == 0 {
                isFirstLoad = false
                listView.apply(entries)
                if !scrollToPendingFocus(animated: false) { listView.landOnEnd() }
                try? await Task.sleep(for: .seconds(0.1))
                // Rows measured during the pause can move the target; settle on it again before fading in.
                if scrollToPendingFocus(animated: false) { pendingFocusMessageID = nil }
                UIView.animate(withDuration: 0.25) { self.alpha = 1 }
            } else {
                listView.apply(entries, animated: true)
                updateOpenTrace()
                if scrollToPendingFocus(animated: true) {
                    pendingFocusMessageID = nil
                } else if scrolling && isAutoScrollingToBottom {
                    listView.layoutIfNeeded()
                    listView.scroll(to: listView.maximumContentOffset)
                }
            }
        }
    }

    /// Whether the list already says at its end what the reply is at. The cards of files a call returned may follow.
    static func endsInRunningSummary(_ entries: [Entry]) -> Bool {
        let last = entries.last { if case .toolAttachments = $0 { false } else { true } }
        return if case let .activity(summary)? = last { summary.isRunning } else { false }
    }

    /// Explicit non-empty activity text (such as `"Compacting context…"`) always shows even after a running summary,
    /// while a blank loading indicator is suppressed when the running summary already reports progress.
    static func shouldShowActivityReporting(isLoading: String?, entries: [Entry]) -> Bool {
        guard let isLoading else { return false }
        return !isLoading.isEmpty || !endsInRunningSummary(entries)
    }

    private func scheduleThoughtFlush(after wait: TimeInterval) {
        guard pendingThoughtFlush == nil else { return }
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            pendingThoughtFlush = nil
            guard let flushed = inlineStepsUpstream.flush(now: CACurrentMediaTime()) else { return }
            if let wait = flushed.wait { scheduleThoughtFlush(after: wait) }
            present(flushed.entries, scrolling: flushed.snapshot.scrolling, isLoading: flushed.snapshot.isLoading)
        }
        pendingThoughtFlush = item
        updateQueue.asyncAfter(deadline: .now() + wait, execute: item)
    }

    func scrollViewWillBeginDragging(_: UIScrollView) {
        pendingFocusMessageID = nil
        isAutoScrollingToBottom = false
        #if !targetEnvironment(macCatalyst)
            pullToNewConversation.beginDragging(overscroll: pullOverscroll)
        #endif
    }
    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        #if !targetEnvironment(macCatalyst)
            reportPull(pullToNewConversation.update(overscroll: pullOverscroll, isTracking: scrollView.isTracking && scrollView.isDragging))
        #endif
    }
    func scrollViewWillEndDragging(_: UIScrollView, withVelocity _: CGPoint, targetContentOffset _: UnsafeMutablePointer<CGPoint>) {
        #if !targetEnvironment(macCatalyst)
            let triggers = pullToNewConversation.endDragging(overscroll: pullOverscroll)
            reportPull(.hidden)
            if triggers { DispatchQueue.main.async { [weak self] in self?.onPullToNewConversation?() } }
        #endif
    }
    func scrollViewDidEndDecelerating(_: UIScrollView) { updateAutoScrolling() }
    func scrollViewDidEndDragging(_: UIScrollView, willDecelerate decelerate: Bool) { if !decelerate { updateAutoScrolling() } }
}
