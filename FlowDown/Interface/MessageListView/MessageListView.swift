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
    private var pendingFocusMessageID: Message.ID?
    private var viewCancellables = Set<AnyCancellable>()
    private var sessionScopedCancellables = Set<AnyCancellable>()

    var session: ConversationSession! {
        didSet {
            isFirstLoad = true
            alpha = 0
            sessionScopedCancellables.removeAll()
            updateQueue.async { [weak self] in
                guard let self else { return }
                pendingThoughtFlush?.cancel()
                pendingThoughtFlush = nil
                inlineStepsUpstream.reset()
            }
            let sessionID = session.id
            Publishers.CombineLatest4(
                session.messagesDidChange,
                session.activityText.removeDuplicates(),
                ConversationSessionManager.shared.executingSessionsPublisher.map { $0.contains(sessionID) }.removeDuplicates(),
                InlineActivityStepsSetting.publisher,
            )
            .receive(on: updateQueue)
            .sink { [weak self] v1, v2, isExecuting, showsSteps in
                self?.updateFromUpstreamPublisher(v1.0, v1.1, isLoading: v2, isExecuting: isExecuting, showsSteps: showsSteps)
            }
            .store(in: &sessionScopedCancellables)
            session.userDidSendMessage.sink { [unowned self] _ in isAutoScrollingToBottom = true }.store(in: &sessionScopedCancellables)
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
    private(set) lazy var markdownSizingViewPool = MarkdownSizingViewPool()
    private(set) lazy var markdownPackageCache = MarkdownPackageCache()
    let toolReasons = ToolReasonCache()
    private var inlineStepsUpstream = InlineStepsUpstream()
    private var pendingThoughtFlush: DispatchWorkItem?

    init() {
        super.init(frame: .zero)
        listView.delegate = self
        registerRows()
        listView.preparedRowHeight = { [weak self] entry, listWidth in
            guard let self, case let .aiContent(_, message) = entry else { return nil }
            return aiRowHeight(for: message, of: entry, inListWidth: listWidth, buildsRow: false)
        }
        listView.preparationRange = .viewports(ahead: 3, behind: 1)
        listView.alwaysBounceVertical = true
        listView.alwaysBounceHorizontal = false
        listView.contentInsetAdjustmentBehavior = .never
        listView.automaticallyAdjustsScrollIndicatorInsets = false
        listView.showsHorizontalScrollIndicator = false
        addSubview(listView)
        listView.snp.makeConstraints { $0.edges.equalToSuperview() }
        listView.gestureRecognizers?.compactMap { $0 as? UIPanGestureRecognizer }.forEach { $0.cancelsTouchesInView = false }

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

    private func updateAutoScrolling() { if isContentOffsetNearBottom() { isAutoScrollingToBottom = true } }
    private func isContentOffsetNearBottom() -> Bool { abs(listView.contentOffset.y - listView.maximumContentOffset.y) <= autoScrollTolerance }

    func handleLinkTapped(_ link: LinkPayload, in _: NSRange, at point: CGPoint) {
        guard parentViewController?.presentedViewController == nil else { return }
        switch link {
        case let .url(url): processLinkTapped(link: url, rawValue: url.absoluteString)
        case let .string(string):
            var candidate = string.trimmingCharacters(in: CharacterSet(charactersIn: #""'“”"#).union(.whitespacesAndNewlines))
            if var comp = URLComponents(string: candidate) {
                comp.path = comp.path.urlEncoded
                if let url = comp.url { candidate = url.absoluteString }
            }
            processLinkTapped(link: URL(string: candidate), rawValue: string)
        }
    }

    private func processLinkTapped(link: URL?, rawValue: String) {
        // In-app flowdown links may only open an existing conversation; anything else is turned away with a notice.
        if let link, FlowDownLinkRouter.openInApp(link, referencingView: self) { return }
        if let link, let scheme = link.scheme, ["http", "https"].contains(scheme) {
            parentViewController?.presentSimpleAlert(
                title: "Open Link", message: "Do you want to open this link in your default browser?\n\n\(link.absoluteString)",
                cancel: "Cancel", confirm: "Open",
            ) { UIApplication.shared.open(link) }
        } else {
            parentViewController?.presentSimpleAlert(
                title: "Unable to open link.", message: "We are unable to process the link you tapped, either it is invalid or not supported.",
                cancel: "Dismiss", confirm: "Copy Content",
            ) { UIPasteboard.general.string = rawValue }
        }
    }

    /// Scrolls to the row showing `messageID`, waiting for the first load when the list is still empty.
    func focus(onMessage messageID: Message.ID) {
        pendingFocusMessageID = messageID
        DispatchQueue.main.async { [weak self] in
            // The first load scrolls to the pending message itself instead of landing on the end.
            guard let self, !isFirstLoad, alpha > 0 else { return }
            scrollToPendingFocus(animated: true)
            pendingFocusMessageID = nil
        }
    }

    @discardableResult
    private func scrollToPendingFocus(animated: Bool) -> Bool {
        guard let messageID = pendingFocusMessageID,
              let index = Self.entryIndex(showing: messageID, entryIDs: listView.content.map(\.id), messageOrder: session.messages.map(\.objectId))
        else { return false }
        layoutIfNeeded()
        isAutoScrollingToBottom = false
        let top = listView.rectForRow(at: index).minY - listView.contentInset.top - Self.rowSpacing
        let offset = CGPoint(x: listView.contentOffset.x, y: min(max(top, listView.minimumContentOffset.y), listView.maximumContentOffset.y))
        listView.setContentOffset(offset, animated: animated)
        return true
    }

    /// The row showing a message, or the nearest earlier one when the message is folded away or has no row of its own.
    static func entryIndex(showing messageID: Message.ID, entryIDs: [String], messageOrder: [Message.ID]) -> Int? {
        func index(of id: Message.ID) -> Int? {
            let contentIDs: Set = ["UserContent.\(id)", "AiContent.\(id)", "Error.\(id)"]
            return entryIDs.firstIndex { contentIDs.contains($0) } ?? entryIDs.firstIndex(of: "Activity.\(id)")
        }
        if let direct = index(of: messageID) { return direct }
        guard let position = messageOrder.firstIndex(of: messageID) else { return nil }
        return messageOrder[..<position].reversed().lazy.compactMap(index(of:)).first
    }

    func updateList(animated: Bool = false) {
        let isExecuting = ConversationSessionManager.shared.isSessionExecuting(session.id)
        listView.apply(entries(from: session.messages, isExecuting: isExecuting, showsSteps: InlineActivityStepsSetting.isEnabled()), animated: animated)
    }

    func updateFromUpstreamPublisher(_ messages: [Message], _ scrolling: Bool, isLoading: String?, isExecuting: Bool, showsSteps: Bool = false) {
        assert(!Thread.isMainThread)
        var entries = entries(from: messages, isExecuting: isExecuting, showsSteps: showsSteps)
        if showsSteps {
            let shown = inlineStepsUpstream.receive(.init(entries: entries, scrolling: scrolling, isLoading: isLoading), now: CACurrentMediaTime())
            entries = shown.entries
            if let wait = shown.wait { scheduleThoughtFlush(after: wait) }
        } else {
            inlineStepsUpstream.clear()
        }
        present(entries, scrolling: scrolling, isLoading: isLoading)
    }

    private func present(_ entries: [Entry], scrolling: Bool, isLoading: String?) {
        assert(!Thread.isMainThread)
        var entries = entries
        for case let .aiContent(_, message) in entries { _ = markdownPackageCache.package(for: message, theme: theme) }
        let endsInRunningSummary = if case let .activity(summary)? = entries.last { summary.isRunning } else { false }
        if let isLoading, !endsInRunningSummary { entries.append(.activityReporting(isLoading)) }
        let shouldScroll = scrolling && isAutoScrollingToBottom
        Task { @MainActor [weak self] in
            guard let self else { return }
            if isFirstLoad || alpha == 0 {
                isFirstLoad = false
                listView.apply(entries)
                if !scrollToPendingFocus(animated: false) { listView.landOnEnd() }
                try? await Task.sleep(for: .seconds(0.1))
                UIView.animate(withDuration: 0.25) { self.alpha = 1 }
                pendingFocusMessageID = nil
            } else {
                listView.apply(entries, animated: true)
                updateOpenTrace()
                if shouldScroll { listView.scroll(to: listView.maximumContentOffset) }
            }
        }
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
