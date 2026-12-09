//
//  ChatView.swift
//  FlowDown
//
//  Created by 秋星桥 on 1/20/25.
//

import Combine
import ConfigurableKit
import GlyphixTextFx
import SnapKit
import Storage
import UIKit

class ChatView: UIView {
    var conversationIdentifier: Conversation.ID?
    var cancellables: Set<AnyCancellable> = .init()
    /// Follows the tool call waiting in the conversation on screen.
    private var toolApprovalCancellable: AnyCancellable?

    let handlerColor: UIColor = .init {
        switch $0.userInterfaceStyle {
        case .light:
            .white
        default:
            .gray.withAlphaComponent(0.1)
        }
    }

    #if !targetEnvironment(macCatalyst)
        let escapeButton = FloatingIconButton(systemName: "sidebar.left").with {
            $0.accessibilityLabel = String(localized: "Toggle Sidebar")
        }

        /// The soft edge under the title row, from the top of the screen to
        /// `FloatingChrome.topEdgeTail` past the bottom of the header buttons
        /// (`FloatingChrome.topEdgeHeight`), full strength down to
        /// `FloatingChrome.topEdgeHoldAboveButtonTop` above the buttons' top
        /// (`FloatingChrome.topEdgeStyle`).
        /// Absent where `FloatingChrome.usesSystemScrollEdge` (never, today):
        /// there the message list's own scroll edge effect is the edge
        /// (`topEdgeElements`).
        let topEdgeBlur: ProgressiveBlurView? = FloatingChrome.usesSystemScrollEdge ? nil : ProgressiveBlurView()
        /// The page's own background over `topEdgeBlur`, in its frame and
        /// faded with its frost (`FloatingChrome.topEdgeTintOpacity`).
        let topEdgeTint: EdgeTintView? = FloatingChrome.usesSystemScrollEdge ? nil : EdgeTintView()
        /// Where `FloatingChrome.usesSystemScrollEdge`: holds the sidebar
        /// button and the title bar, so the system runs the list's soft top
        /// edge under them.
        private let topEdgeElements: FloatingChromeElementContainer? =
            FloatingChrome.usesSystemScrollEdge ? FloatingChromeElementContainer() : nil
        private var topEdgeInteraction: UIInteraction?
        /// Follows the offset of the message list on screen, which fades
        /// the top edge in as it scrolls (`updateTopEdgeVisibility`).
        private var topEdgeOffsetObservations: [NSKeyValueObservation] = []
        /// How far the list scrolls past its resting place before the top
        /// edge is at full strength; at rest it is not there at all, so the
        /// first message is never blurred.
        private static let topEdgeFadeDistance: CGFloat = 24
        /// The soft edge above the input: full strength at the input card's
        /// centre line, fading out 28 pt above the card.
        let bottomEdgeBlur = ProgressiveBlurView().with {
            $0.edge = .bottom
        }
        /// From the input card's centre line to the bottom of the screen, the
        /// page's own background: what scrolls there is covered, not blurred
        /// (designer, Colo, 2026-11-10).
        let bottomEdgeFill = UIView().with {
            $0.backgroundColor = .background
            $0.isUserInteractionEnabled = false
        }

        /// One line under the title bar while the list is pulled past its
        /// top (#257): "Pull down for new conversation", then "Release for
        /// new conversation" past the threshold. Above the top soft edge, so
        /// the blur never covers it.
        let pullHintLabel = UILabel().with {
            $0.font = .preferredFont(forTextStyle: .footnote)
            $0.adjustsFontForContentSizeCategory = true
            $0.textColor = .secondaryLabel
            $0.textAlignment = .center
            $0.numberOfLines = 1
            $0.alpha = 0
            $0.isUserInteractionEnabled = false
        }
        private var pullHintState: PullToNewConversation.Hint?
        private var pullHintOverscroll: CGFloat = 0
        private let pullHaptic = UIImpactFeedbackGenerator(style: .light)
    #endif

    let editor = RichEditorView()
    /// Keeps the input to the reading width; off while the content width is
    /// relaxed (`MessageContentWidth`).
    private var editorReadableWidthConstraint: Constraint?
    #if !targetEnvironment(macCatalyst)
        /// The input's bottom on the safe area, lowered so its model row
        /// stands `FloatingChrome.bottomRowInset` above the bottom edge.
        private var editorBottomConstraint: Constraint?
    #endif
    #if targetEnvironment(macCatalyst)
        let editorBackgroundView = UIView().with {
            $0.backgroundColor = .background
            let sep = SeparatorView()
            $0.addSubview(sep)
            sep.snp.makeConstraints { make in
                make.left.top.right.equalToSuperview()
                make.height.equalTo(1)
            }
        }
    #else
        /// No band or divider behind the input any more: the bottom edge
        /// blurs what scrolls behind it, and the input card keeps its own
        /// surface. Kept, clear, as the layout reference the insets read.
        let editorBackgroundView = UIView().with {
            $0.backgroundColor = .clear
            $0.isUserInteractionEnabled = false
        }
    #endif

    let sessionManager = ConversationSessionManager.shared
    private var messageListViews: [Conversation.ID: MessageListView] = [:]
    var currentMessageListView: MessageListView? {
        guard let id = conversationIdentifier else {
            return nil
        }
        if let listView = messageListViews[id] {
            return listView
        }

        // If the message list view is not found, create a new one.
        let listView = MessageListView()
        listView.session = sessionManager.session(for: id)
        #if !targetEnvironment(macCatalyst)
            listView.onPullToNewConversationUpdate = { [weak self, weak listView] update in
                guard let self, let listView, listView === currentMessageListView else { return }
                updatePullHint(update)
            }
            listView.onPullToNewConversation = { [weak self, weak listView] in
                guard let self, let listView, listView === currentMessageListView else { return }
                pullDidRequestNewConversation(from: listView)
            }
        #endif
        messageListViews[id] = listView
        return listView
    }

    let title = TitleBar()

    var onCreateNewChat: (() -> Void)?
    var onSuggestNewChat: ((Conversation.ID) -> Void)?

    init() {
        super.init(frame: .zero)

        #if !targetEnvironment(macCatalyst)
            // Message lists go in below the bottom edge (`listAnchorView`).
            addSubview(bottomEdgeBlur)
            addSubview(bottomEdgeFill)
        #endif
        addSubview(editorBackgroundView)
        addSubview(editor)

        #if !targetEnvironment(macCatalyst)
            let escapeButtonGlass = escapeButton.wrappedInFloatingButtonSurface()
            if let topEdgeElements {
                addSubview(pullHintLabel)
                addSubview(topEdgeElements)
                topEdgeElements.addSubview(title)
                topEdgeElements.addSubview(escapeButtonGlass)
                topEdgeInteraction = FloatingChrome.addTopEdgeElements(in: topEdgeElements, over: nil)
            } else {
                if let topEdgeBlur {
                    addSubview(topEdgeBlur)
                }
                if let topEdgeTint {
                    addSubview(topEdgeTint)
                }
                addSubview(pullHintLabel)
                addSubview(escapeButtonGlass)
                addSubview(title)
                bringSubviewToFront(escapeButtonGlass)
            }
        #else
            addSubview(title)
        #endif

        editor.handlerColor = handlerColor
        #if !targetEnvironment(macCatalyst)
            // The card is filled with the page's own background, so its
            // top half (over the fading blur) and bottom half (over the solid
            // edge) read as one surface (designer, Colo, 2026-11-10).
            editor.cardFillColor = .background
        #endif
        editor.delegate = self
        editor.toolApproval.onDecision = { [weak self] request, decision in
            guard let self, let conversationIdentifier else { return }
            sessionManager.session(for: conversationIdentifier).toolApprovalGate.resolve(request.id, with: decision)
        }
        editor.snp.makeConstraints { make in
            #if targetEnvironment(macCatalyst)
                make.bottom.equalToSuperview()
                make.centerX.equalToSuperview()
                editorReadableWidthConstraint = make.width.lessThanOrEqualTo(Self.editorReadableWidth).constraint
                make.width.lessThanOrEqualToSuperview()
                make.width.equalToSuperview().priority(.low)
            #else
                // Kept between the side insets too: an iPhone Duo keeps the
                // clock and the camera in a column along one side. Lowered
                // into the bottom safe area in `layoutSubviews`.
                editorBottomConstraint = make.bottom.equalTo(safeAreaLayoutGuide).constraint
                make.centerX.equalTo(safeAreaLayoutGuide)
                editorReadableWidthConstraint = make.width.lessThanOrEqualTo(Self.editorReadableWidth).constraint
                make.width.lessThanOrEqualTo(safeAreaLayoutGuide)
                make.width.equalTo(safeAreaLayoutGuide).priority(.low)
            #endif
        }

        updateEditorWidth(for: MessageContentWidth.current)
        MessageContentWidth.didChange
            .sink { [weak self] contentWidth in
                self?.updateEditorWidth(for: contentWidth)
            }
            .store(in: &cancellables)

        editorBackgroundView.snp.makeConstraints { make in
            make.left.right.equalToSuperview()
            #if targetEnvironment(macCatalyst)
                make.bottom.equalToSuperview()
            #else
                make.bottom.equalToSuperview().offset(128)
            #endif
            make.top.equalTo(editor.snp.top).offset(-4) // for visual
        }

        editor.quickSettingBar.terminateAction = { [weak self] in
            guard let self, let conversationIdentifier else { return }
            sessionManager.session(for: conversationIdentifier).cancelCurrentTask {}
        }

        sessionManager.executingSessionsPublisher
            .ensureMainThread()
            .sink { [weak self] executingSessions in
                guard let self, let conversationID = conversationIdentifier else { return }
                let isExecuting = executingSessions.contains(conversationID)
                editor.setProcessingMode(isExecuting)
            }
            .store(in: &cancellables)

        #if !targetEnvironment(macCatalyst)
            // 44 pt, centred on the same line the 40 pt button was (safe
            // area + 30), so the title row and the header keep their height.
            escapeButtonGlass.snp.makeConstraints { make in
                make.top.equalTo(safeAreaLayoutGuide).inset(8)
                make.leading.equalTo(safeAreaLayoutGuide).inset(FloatingChrome.edgeInset)
                make.width.height.equalTo(FloatingChrome.buttonSize)
            }
            // The title bar's frame, with or without the container.
            topEdgeElements?.snp.makeConstraints { make in
                make.left.top.right.equalToSuperview()
                make.bottom.equalTo(escapeButtonGlass).offset(8)
            }
            title.snp.makeConstraints { make in
                make.left.top.right.equalToSuperview()
                make.bottom.equalTo(escapeButtonGlass).offset(8)
            }
        #else
            setupTitleLayout()
        #endif

        title.onCreateNewChat = { [weak self] in
            self?.onCreateNewChat?()
        }
        title.onSuggestSelection = { [weak self] id in
            self?.onSuggestNewChat?(id)
        }

        editor.heightPublisher
            .ensureMainThread()
            .sink { [weak self] _ in
                self?.setNeedsLayout()
            }
            .store(in: &cancellables)

        ConversationManager.removeAllEditorObjectsPublisher
            .ensureMainThread()
            .sink { [weak self] _ in
                let id = self?.conversationIdentifier
                self?.prepareForReuse()
                guard let id else { return }
                self?.use(conversation: id)
            }
            .store(in: &cancellables)

        ModelManager.shared.modelChangedPublisher
            .ensureMainThread()
            .sink { [weak self] _ in
                self?.editor.updateModelinfoFile()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: NSNotification.Name("RefreshRichEditor"))
            .ensureMainThread()
            .sink { [weak self] notification in
                guard let self,
                      let conversationID = notification.object as? Conversation.ID,
                      conversationID == conversationIdentifier
                else { return }
                editor.restoreEditorStatusIfPossible()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: NSNotification.Name("TriggerSendMessage"))
            .ensureMainThread()
            .sink { [weak self] notification in
                guard let self,
                      let conversationID = notification.object as? Conversation.ID,
                      conversationID == conversationIdentifier
                else { return }
                _ = ShortcutPendingSendCoordinator.shared.consumePendingSend(for: conversationID)
                editor.submitValues()
            }
            .store(in: &cancellables)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError()
    }

    func focusEditor() {
        editor.focus()
    }

    /// The input card at its widest while the content width is compact: the message rows' readable width (`MessageListView.rowReadableWidth`)
    /// and the card's 10 pt gap each side.
    static let editorReadableWidth: CGFloat = 750

    /// The input keeps to the reading width, or spans the chat like the
    /// messages above it.
    private func updateEditorWidth(for contentWidth: MessageContentWidth) {
        switch contentWidth {
        case .compact: editorReadableWidthConstraint?.activate()
        case .relaxed: editorReadableWidthConstraint?.deactivate()
        }
        setNeedsLayout()
    }

    func prepareForReuse() {
        #if !targetEnvironment(macCatalyst)
            currentMessageListView?.cancelPullToNewConversation()
        #endif
        if let conversationIdentifier, sessionManager.isSessionExecuting(conversationIdentifier) {
            // A running stream keeps updating this list view, so it stays in
            // the view hierarchy and is only hidden.
            currentMessageListView?.isHidden = true
        } else {
            // Removes the current message list view from the superview.
            currentMessageListView?.removeFromSuperview()
        }
        conversationIdentifier = nil
        toolApprovalCancellable = nil
        editor.showToolApproval(nil)
        editor.prepareForReuse()
    }

    func setupTitleLayout(_ height: CGFloat? = nil) {
        title.snp.remakeConstraints { make in
            make.left.top.right.equalToSuperview()
            if let height {
                make.height.equalTo(height).priority(.high)
            }
        }
    }

    func use(conversation: Conversation.ID, completion: (() -> Void)? = nil) {
        if conversationIdentifier == conversation {
            if ShortcutPendingSendCoordinator.shared.consumePendingSend(for: conversation) {
                editor.restoreEditorStatusIfPossible()
                editor.submitValues()
            }
            completion?()
            return
        }
        conversationIdentifier = conversation

        // dont do it here, stream may still alive
        // ConversationSessionManager.shared.resolvePendingRefresh(for: conversation)

        if let listView = currentMessageListView {
            #if !targetEnvironment(macCatalyst)
                // Top: the system's soft edge under the header on iOS 26
                // and later, ours before. Bottom: always ours, so the
                // system's is off there; both together band.
                FloatingChrome.configureTopEdge(of: listView.listView)
                FloatingChrome.retarget(topEdgeInteraction, to: listView.listView)
                FloatingChrome.hideSystemBottomEdge(of: listView.listView)
            #endif
            // A list view kept attached while hidden already has its constraints.
            if listView.superview !== self {
                insertSubview(listView, belowSubview: listAnchorView)
                listView.snp.makeConstraints { make in
                    #if targetEnvironment(macCatalyst)
                        make.edges.equalToSuperview()
                    #else
                        // Scrolls under the title bar and the editor, but
                        // stays out of the side insets.
                        make.top.bottom.equalToSuperview()
                        make.left.right.equalTo(safeAreaLayoutGuide)
                    #endif
                }
            }
            listView.isHidden = false
            #if !targetEnvironment(macCatalyst)
                observeTopEdgeOffset(of: listView.listView)
            #endif
        }

        for key in messageListViews.keys {
            if key != conversation {
                messageListViews[key]?.isHidden = true
            }
        }

        editor.use(identifier: conversation)
        title.use(identifier: conversation)

        // Conversations left on the default name (from before titles fell back
        // to the first message) take it on when opened. Deferred: the write
        // republishes the conversation list while this view is mid-switch.
        let openedSession = sessionManager.session(for: conversation)
        DispatchQueue.main.async {
            openedSession.applyFallbackTitleIfNeeded()
        }

        let isExecuting = sessionManager.isSessionExecuting(conversation)
        editor.setProcessingMode(isExecuting, animated: false)
        updateCurrentMessageListInsets()

        toolApprovalCancellable = sessionManager.session(for: conversation).toolApprovalGate.pendingRequest
            .ensureMainThread()
            .sink { [weak self] request in
                self?.editor.showToolApproval(request)
            }

        offloadModelsToSession(modelIdentifier: modelIdentifier())
        removeUnusedListViews()
        Task { @MainActor [weak self] in
            if let self,
               conversationIdentifier == conversation,
               ShortcutPendingSendCoordinator.shared.consumePendingSend(for: conversation)
            {
                editor.submitValues()
            }
            completion?()
        }
    }

    /// The view message lists are inserted below: under the soft edges and
    /// the header on iOS, under the editor's band on the Mac.
    private var listAnchorView: UIView {
        #if targetEnvironment(macCatalyst)
            editorBackgroundView
        #else
            bottomEdgeBlur
        #endif
    }

    override func layoutSubviews() {
        #if !targetEnvironment(macCatalyst)
            // Before the pass, so the input stands at its new place in it.
            // The input keeps `spacing` below its model row; the row itself
            // stands `bottomRowInset` above the bottom edge: 8 pt above the
            // Home indicator, or the side margin above the keyboard, which
            // leaves no bottom safe area.
            let safeBottom = safeAreaInsets.bottom
            let rowInset = FloatingChrome.bottomRowInset(of: self, margin: editor.spacing)
            let editorOffset = safeBottom + editor.spacing - rowInset
            if let editorBottomConstraint,
               editorBottomConstraint.layoutConstraints.first?.constant != editorOffset
            {
                editorBottomConstraint.update(offset: editorOffset)
            }
        #endif
        super.layoutSubviews()
        #if !targetEnvironment(macCatalyst)
            // The title bar is one level down with `topEdgeElements`; its frame
            // is read below, so it is laid out first.
            topEdgeElements?.layoutIfNeeded()
        #endif
        updateCurrentMessageListInsets()
        #if !targetEnvironment(macCatalyst)
            layoutEdgeBlurs()
            // The insets just set move where the list rests.
            updateTopEdgeVisibility()
            if pullHintState != nil {
                layoutPullHint(overscroll: pullHintOverscroll)
            }
        #endif
    }

    #if !targetEnvironment(macCatalyst)
        /// The input's place and any visible pull hint follow the safe area
        /// (`layoutSubviews`).
        override func safeAreaInsetsDidChange() {
            super.safeAreaInsetsDidChange()
            setNeedsLayout()
        }

        private func observeTopEdgeOffset(of scrollView: UIScrollView) {
            topEdgeOffsetObservations = []
            guard topEdgeBlur != nil || topEdgeTint != nil else { return }
            // The inset too: the list sets it in its own layout pass, which
            // moves where it rests.
            topEdgeOffsetObservations = [
                scrollView.observe(\.contentOffset) { [weak self] _, _ in
                    // Called on the main thread, like every scroll.
                    MainActor.assumeIsolated { self?.updateTopEdgeVisibility() }
                },
                scrollView.observe(\.contentInset) { [weak self] _, _ in
                    MainActor.assumeIsolated { self?.updateTopEdgeVisibility() }
                },
            ]
            updateTopEdgeVisibility()
        }

        /// The top edge (blur and its tint) is clear while the list rests at
        /// its top, and comes in over the first `topEdgeFadeDistance` of a
        /// scroll up, following the finger rather than animating on its own.
        private func updateTopEdgeVisibility() {
            guard topEdgeBlur != nil || topEdgeTint != nil else { return }
            var alpha: CGFloat = 0
            if let scrollView = currentMessageListView?.listView {
                let scrolled = scrollView.contentOffset.y + scrollView.adjustedContentInset.top
                alpha = min(max(scrolled / Self.topEdgeFadeDistance, 0), 1)
            }
            // Quantised so a scroll past the ramp writes nothing.
            alpha = (alpha * 100).rounded() / 100
            for view in [topEdgeBlur, topEdgeTint].compactMap(\.self) where view.alpha != alpha {
                view.alpha = alpha
            }
        }

        private func layoutEdgeBlurs() {
            // From the top of the screen, ignoring the safe area.
            let button = escapeButton.convert(escapeButton.bounds, to: self)
            if let topEdgeBlur {
                let height = FloatingChrome.topEdgeHeight(buttonBottom: button.maxY)
                let frame = CGRect(x: 0, y: 0, width: bounds.width, height: height)
                topEdgeBlur.frame = frame
                let style = FloatingChrome.topEdgeStyle(height: height, buttonTop: button.minY)
                if topEdgeBlur.style != style { topEdgeBlur.style = style }
                if let topEdgeTint {
                    topEdgeTint.frame = frame
                    topEdgeTint.update(opacity: FloatingChrome.topEdgeTintOpacity, style: style)
                }
            }

            // The input card (or the tool-approval card that stands in for
            // it): solid page background from its centre line down, and above
            // that a blur fading from full at the centre line to nothing
            // `tail` above the card.
            let card = editor.convert(editor.shadowContainer.frame, to: self)
            let edgeTop = max(0, card.minY - FloatingChrome.tail)
            let fillTop = max(edgeTop, card.midY)
            bottomEdgeBlur.frame = CGRect(
                x: 0,
                y: edgeTop,
                width: bounds.width,
                height: fillTop - edgeTop,
            )
            if bottomEdgeBlur.style != FloatingChrome.fullFadeEdgeStyle {
                bottomEdgeBlur.style = FloatingChrome.fullFadeEdgeStyle
            }
            bottomEdgeFill.frame = CGRect(
                x: 0,
                y: fillTop,
                width: bounds.width,
                height: max(0, bounds.height - fillTop),
            )
        }

        // MARK: - Pull down for a new conversation (#257)

        struct PullHintLayout: Equatable {
            var size: CGSize
            var center: CGPoint
            var alpha: CGFloat
        }

        /// Horizontal margin on each side of the pull hint inside the safe area.
        static let pullHintHorizontalMargin: CGFloat = 20

        /// Computes the pull hint's size, center, and opacity inside the
        /// horizontal safe area so asymmetric side insets (such as iPhone Duo's
        /// vertical bar or landscape cutouts) keep it aligned with the title
        /// bar and messages.
        static func pullHintLayout(
            bounds: CGRect,
            safeAreaInsets: UIEdgeInsets,
            titleBottom: CGFloat,
            listTopInset: CGFloat,
            overscroll: CGFloat,
            fittingSize: (CGFloat) -> CGSize,
        ) -> PullHintLayout {
            let safeWidth = max(0, bounds.width - safeAreaInsets.left - safeAreaInsets.right)
            let safeMidX = bounds.minX + safeAreaInsets.left + safeWidth / 2
            let maxWidth = max(0, safeWidth - pullHintHorizontalMargin * 2)
            let gap = listTopInset - titleBottom
            let fitted = fittingSize(maxWidth)
            let size = CGSize(width: min(fitted.width, maxWidth), height: fitted.height)
            let center = CGPoint(x: safeMidX, y: titleBottom + (gap + overscroll) / 2)
            // Comes in over the first part of the pull, once there is room
            // for the line between the title bar and the first message.
            let fadeStart = size.height - gap
            let alpha = min(max((overscroll - fadeStart) / 24, 0), 1)
            return PullHintLayout(size: size, center: center, alpha: alpha)
        }

        /// Places the hint in the gap the pull opens between the title bar
        /// and the first message, and follows the finger there.
        func updatePullHint(_ update: PullToNewConversation.Update) {
            guard let hint = update.hint else {
                pullHintState = nil
                pullHintOverscroll = 0
                guard pullHintLabel.alpha > 0 else { return }
                UIView.animate(withDuration: 0.2, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                    self.pullHintLabel.alpha = 0
                }
                return
            }
            if pullHintState == nil {
                pullHaptic.prepare()
                pullHintLabel.layer.removeAllAnimations()
            }
            if pullHintState != hint {
                let text = switch hint {
                case .pull: String(localized: "Pull down for new conversation")
                case .release: String(localized: "Release for new conversation")
                }
                if pullHintState == nil {
                    pullHintLabel.text = text
                } else {
                    UIView.transition(with: pullHintLabel, duration: 0.15, options: [.transitionCrossDissolve, .allowUserInteraction]) {
                        self.pullHintLabel.text = text
                    }
                }
                pullHintState = hint
            }
            if update.crossedThreshold {
                pullHaptic.impactOccurred()
                pullHaptic.prepare()
            }

            pullHintOverscroll = update.overscroll
            layoutPullHint(overscroll: update.overscroll)
        }

        private func layoutPullHint(overscroll: CGFloat) {
            let titleBottom = title.convert(title.bounds, to: self).maxY
            let listTopInset = currentMessageListView?.contentSafeAreaInsets.top ?? titleBottom
            let layout = Self.pullHintLayout(
                bounds: bounds,
                safeAreaInsets: safeAreaInsets,
                titleBottom: titleBottom,
                listTopInset: listTopInset,
                overscroll: overscroll,
                fittingSize: { maxWidth in
                    self.pullHintLabel.sizeThatFits(CGSize(width: maxWidth, height: .greatestFiniteMagnitude))
                },
            )
            pullHintLabel.bounds = CGRect(origin: .zero, size: layout.size)
            pullHintLabel.center = layout.center
            pullHintLabel.alpha = layout.alpha
        }

        /// The pull was released past the threshold: open a new conversation
        /// the way the New Conversation button does, or say there is no need.
        private func pullDidRequestNewConversation(from listView: MessageListView) {
            guard let conversationIdentifier else { return }
            let session = sessionManager.session(for: conversationIdentifier)
            if session.messages.allSatisfy({ $0.role == .system }) {
                Indicator.present(title: "Already in a new conversation", referencingView: self)
                return
            }
            // The old list leaves downwards, the way it was pulled, while the
            // new conversation's list fades in under it.
            if let snapshot = listView.snapshotView(afterScreenUpdates: false) {
                snapshot.frame = listView.frame
                snapshot.isUserInteractionEnabled = false
                insertSubview(snapshot, aboveSubview: listView)
                UIView.animate(withDuration: 0.35, delay: 0, options: [.curveEaseOut]) {
                    snapshot.transform = CGAffineTransform(translationX: 0, y: self.bounds.height / 4)
                    snapshot.alpha = 0
                } completion: { _ in
                    snapshot.removeFromSuperview()
                }
            }
            onCreateNewChat?()
        }
    #endif

    private func updateCurrentMessageListInsets() {
        guard let currentMessageListView else { return }
        let visibleEditorTop = min(editor.frame.minY, editorBackgroundView.frame.minY)

        let contentBottom = bounds.height - visibleEditorTop + 16

        currentMessageListView.contentSafeAreaInsets = .init(
            top: title.frame.maxY + 16,
            left: 0,
            bottom: contentBottom,
            right: 0,
        )
        #if targetEnvironment(macCatalyst)
            let indicatorBottom = bounds.height - visibleEditorTop
        #else
            // Ends where the content does, above the input's soft edge: run
            // into it, its end showed through the blur as a grey dot above
            // the input. The Mac's band under the input is solid.
            let indicatorBottom = contentBottom
        #endif
        currentMessageListView.scrollIndicatorInsets = .init(
            top: title.frame.maxY,
            left: 0,
            bottom: indicatorBottom,
            right: 0,
        )
    }

    private func removeUnusedListViews() {
        let conversationIDs: Set<Conversation.ID> = .init(ConversationManager.shared.conversations.value.keys)
        let unusedKeys = messageListViews.keys.filter { !conversationIDs.contains($0) }

        for key in unusedKeys {
            messageListViews.removeValue(forKey: key)?.removeFromSuperview()
        }
    }
}

extension ChatView {
    class TitleBar: UIView {
        let textLabel: GlyphixTextLabel = .init().with {
            #if targetEnvironment(macCatalyst)
                $0.font = .preferredFont(forTextStyle: .body).bold
            #else
                // Plain title: 17 pt semibold, primary colour.
                $0.font = .systemFont(ofSize: 17, weight: .semibold)
            #endif
            $0.isBlurEffectEnabled = false
            $0.textColor = .label
            $0.textAlignment = .center
            $0.translatesAutoresizingMaskIntoConstraints = false
            $0.clipsToBounds = false
        }

        let icon = UIImageView().with {
            $0.contentMode = .scaleAspectFit
            $0.tintColor = .accent
            $0.translatesAutoresizingMaskIntoConstraints = false
        }

        let menuButton = EasyMenuButton().with {
            var config = UIButton.Configuration.plain()
            #if targetEnvironment(macCatalyst)
                config.image = UIImage(systemName: "chevron.down")
                $0.tintColor = .gray.withAlphaComponent(0.5)
            #else
                // A floating button: 17 pt medium symbol, primary colour.
                config.image = UIImage(systemName: "chevron.down", withConfiguration: FloatingChrome.iconConfiguration)
                config.baseForegroundColor = .label
                config.contentInsets = .zero
                $0.tintColor = .label
            #endif
            $0.imageView?.contentMode = .scaleAspectFit
            $0.configuration = config
            $0.translatesAutoresizingMaskIntoConstraints = false
            $0.showsMenuAsPrimaryAction = true
        }

        #if targetEnvironment(macCatalyst)
            let bg = UIView().with { $0.backgroundColor = .background }
            let sep = SeparatorView()
        #else
            // No background band and no divider: the chat's top soft edge
            // (`ChatView.topEdgeBlur`) sits under this bar instead.
            let backgroundContainer = ChatHeaderGlassBackgroundContainerView()
        #endif

        var cancellables: Set<AnyCancellable> = .init()

        var onCreateNewChat: (() -> Void)?
        var onSuggestSelection: ((Conversation.ID) -> Void)?

        init() {
            super.init(frame: .zero)
            translatesAutoresizingMaskIntoConstraints = false

            snp.makeConstraints { make in
                make.height.equalTo(40).priority(.low)
            }

            #if targetEnvironment(macCatalyst)
                addSubview(bg)
                bg.snp.makeConstraints { make in
                    make.left.bottom.right.equalToSuperview()
                    make.top.equalToSuperview().offset(-128)
                }
                addSubview(sep)
                sep.snp.makeConstraints { make in
                    make.left.right.equalToSuperview()
                    make.bottom.equalToSuperview()
                    make.height.equalTo(1)
                }

                addSubview(icon)
                addSubview(textLabel)
                addSubview(menuButton)

                icon.snp.makeConstraints { make in
                    make.centerY.equalToSuperview()
                    make.left.equalToSuperview().inset(20)
                    make.width.height.equalTo(24)
                }
                textLabel.snp.makeConstraints { make in
                    make.center.equalToSuperview()
                    make.top.greaterThanOrEqualToSuperview()
                    make.bottom.lessThanOrEqualToSuperview()
                    make.left.greaterThanOrEqualTo(icon.snp.right).offset(8)
                    make.right.lessThanOrEqualTo(menuButton.snp.left).offset(-8)
                }
                menuButton.snp.makeConstraints { make in
                    make.centerY.equalToSuperview()
                    make.right.equalToSuperview().inset(20)
                    make.width.height.equalTo(18)
                }
            #else
                clipsToBounds = false

                addSubview(backgroundContainer)

                backgroundContainer.contentView.addSubview(icon)
                backgroundContainer.contentView.addSubview(textLabel)

                let menuButtonGlass = menuButton.wrappedInFloatingButtonSurface()
                backgroundContainer.contentView.addSubview(menuButtonGlass)

                menuButtonGlass.snp.makeConstraints { make in
                    make.centerY.equalToSuperview()
                    make.right.equalToSuperview().inset(FloatingChrome.edgeInset)
                    make.width.height.equalTo(FloatingChrome.buttonSize)
                }

                icon.snp.makeConstraints { make in
                    make.centerY.equalToSuperview()
                    make.left.equalToSuperview().inset(20)
                    make.width.height.equalTo(24)
                }
                textLabel.snp.makeConstraints { make in
                    make.centerX.equalToSuperview()
                    make.centerY.equalToSuperview()
                    make.top.greaterThanOrEqualToSuperview()
                    make.bottom.lessThanOrEqualToSuperview()
                    // 8 pt clear of the buttons on both sides: the sidebar
                    // button's 44 pt circle stands 16 pt in on the left.
                    make.left.greaterThanOrEqualTo(icon.snp.right).offset(8)
                    make.left.greaterThanOrEqualToSuperview()
                        .inset(FloatingChrome.edgeInset + FloatingChrome.buttonSize + 8)
                    make.right.lessThanOrEqualTo(menuButtonGlass.snp.left).offset(-8)
                }

                icon.alpha = 0
            #endif

            menuButton.menu = UIMenu(children: [
                UIDeferredMenuElement.uncached { [weak self] completion in
                    completion(self?.buildMenu()?.children ?? [])
                },
            ])

            ConversationManager.shared.conversations
                .ensureMainThread()
                .sink { [weak self] _ in
                    self?.use(identifier: self?.conv)
                }
                .store(in: &cancellables)

            #if !targetEnvironment(macCatalyst)
                _ = registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: TitleBar, _: UITraitCollection) in
                    view.updateBackgroundInterfaceStyle()
                }
                updateBackgroundInterfaceStyle()
            #endif
        }

        @available(*, unavailable)
        required init?(coder _: NSCoder) {
            fatalError()
        }

        #if !targetEnvironment(macCatalyst)
            override func layoutSubviews() {
                super.layoutSubviews()

                // The bar's background spans the whole width; its controls
                // stay inside the safe area on every side.
                let insets = safeAreaInsets
                backgroundContainer.frame = CGRect(
                    x: insets.left,
                    y: insets.top,
                    width: max(0, bounds.width - insets.left - insets.right),
                    height: max(0, bounds.height - insets.top),
                )
            }

            override func safeAreaInsetsDidChange() {
                super.safeAreaInsetsDidChange()
                setNeedsLayout()
            }
        #endif

        deinit {
            cancellables.forEach { $0.cancel() }
            cancellables.removeAll()
        }

        #if !targetEnvironment(macCatalyst)
            override func didMoveToWindow() {
                super.didMoveToWindow()
                updateBackgroundInterfaceStyle()
            }
        #endif

        private var conv: Conversation.ID?

        #if !targetEnvironment(macCatalyst)
            private func updateBackgroundInterfaceStyle() {
                backgroundContainer.update(isDark: traitCollection.userInterfaceStyle == .dark)
            }

            /// The export renders this bar on its own plain ground
            /// (`ConversationCaptureView`); the bar itself has no band left
            /// to hide, only the glass container.
            func setDecorativeBackgroundHidden(_ isHidden: Bool) {
                backgroundContainer.setVisualEffectEnabled(!isHidden)
            }
        #else
            func setDecorativeBackgroundHidden(_ isHidden: Bool) {
                bg.isHidden = isHidden
                sep.isHidden = isHidden
            }
        #endif

        func use(identifier: Conversation.ID?) {
            conv = identifier
            let conversation = ConversationManager.shared.conversation(identifier: identifier)
            icon.image = conversation?.interfaceImage
            doWithAnimation {
                self.textLabel.text = conversation?.title ?? String(localized: "Untitled")
            }
        }

        private func buildMenu() -> UIMenu? {
            guard let conv else { return nil }
            // The menu only opens from this button, so anything it presents
            // (the icon picker popover, a share sheet) points back at it
            // rather than at the middle of the full-width title bar.
            guard let convMenu = ConversationManager.shared.menu(
                forConversation: conv,
                view: menuButton,
            ) else { return nil }

            #if targetEnvironment(macCatalyst)
                // On Catalyst, only show conversation menu (new chat button is handled by sidebar)
                if let mainController = parentViewController as? MainController,
                   mainController.isSidebarCollapsed
                {
                    return UIMenu(children: [
                        convMenu,
                        UIAction(title: String(localized: "Show Sidebar"), image: UIImage(systemName: "sidebar.left")) { _ in
                            mainController.openSidebar()
                        },
                    ])
                } else {
                    return convMenu
                }
            #else
                // On iOS, show both new chat options and conversation menu
                let mainMenu = UIDeferredMenuElement.uncached { [weak self] completion in
                    guard let self else {
                        completion([])
                        return
                    }

                    let templates = ChatTemplateManager.shared.templates
                    var newChatOptions: [UIMenuElement] = []

                    newChatOptions.append(UIAction(
                        title: String(localized: "Start New Chat"),
                        image: UIImage(systemName: "plus"),
                    ) { [weak self] _ in
                        self?.onCreateNewChat?()
                    })

                    if !templates.isEmpty {
                        var templatesMenuActions: [UIAction] = []
                        for template in templates.values {
                            templatesMenuActions.append(UIAction(
                                title: template.name,
                                image: UIImage(data: template.avatar),
                            ) { [weak self] _ in
                                let convId = ChatTemplateManager.shared.createConversationFromTemplate(template)
                                self?.onSuggestSelection?(convId)
                            })
                        }
                        newChatOptions.append(UIMenu(
                            title: String(localized: "Choose Template"),
                            image: UIImage(systemName: "folder"),
                            children: templatesMenuActions,
                        ))
                    }

                    completion([
                        UIMenu(
                            title: String(localized: "New Conversation"),
                            options: [.displayInline],
                            children: newChatOptions,
                        ),
                        convMenu,
                    ])
                }
                return .init(children: [mainMenu])
            #endif
        }
    }
}

extension ChatView.TitleBar {
    class EasyMenuButton: UIButton {
        open var easyHitInsets: UIEdgeInsets = .init(top: -16, left: -16, bottom: -16, right: -16)

        override open func point(inside point: CGPoint, with _: UIEvent?) -> Bool {
            bounds.inset(by: easyHitInsets).contains(point)
        }
    }
}
