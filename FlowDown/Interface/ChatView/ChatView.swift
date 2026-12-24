import Combine
import ConfigurableKit
import SnapKit
import Storage
import UIKit

class ChatView: UIView {
    static let editorReadableWidth: CGFloat = 750

    var conversationIdentifier: Conversation.ID?
    var cancellables = Set<AnyCancellable>()
    private var toolApprovalCancellable: AnyCancellable?
    private var readOnlyFallbackCancellable: AnyCancellable?
    let handlerColor = UIColor { $0.userInterfaceStyle == .light ? .white : .gray.withAlphaComponent(0.1) }

    #if !targetEnvironment(macCatalyst)
        private static let topEdgeFadeDistance: CGFloat = 24
        static let pullHintHorizontalMargin: CGFloat = 20
        let escapeButton = FloatingIconButton(systemName: "sidebar.left").with { $0.accessibilityLabel = String(localized: "Toggle Sidebar") }
        let topEdgeBlur: ProgressiveBlurView? = ProgressiveBlurView()
        let topEdgeTint: EdgeTintView? = EdgeTintView()
        private var topEdgeOffsetObservations: [NSKeyValueObservation] = []
        let bottomEdgeBlur = ProgressiveBlurView().with { $0.edge = .bottom }
        let bottomEdgeFill = UIView().with {
            $0.backgroundColor = .background
            $0.isUserInteractionEnabled = false
        }
        let pullHintLabel = UILabel.chatLabel(font: .preferredFont(forTextStyle: .footnote), color: .secondaryLabel, alignment: .center, dynamicType: true).with {
            $0.alpha = 0
            $0.isUserInteractionEnabled = false
        }
        private var pullHintState: PullToNewConversation.Hint?
        private var pullHintOverscroll: CGFloat = 0
        private let pullHaptic = UIImpactFeedbackGenerator(style: .light)
        private var editorBottomConstraint: Constraint?
    #endif

    let editor = RichEditorView()
    private var editorReadableWidthConstraint: Constraint?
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
        let editorBackgroundView = UIView().with {
            $0.backgroundColor = .clear
            $0.isUserInteractionEnabled = false
        }
    #endif

    let sessionManager = ConversationSessionManager.shared
    private var messageListViews: [Conversation.ID: MessageListView] = [:]
    var currentMessageListView: MessageListView? {
        guard let id = conversationIdentifier else { return nil }
        if let listView = messageListViews[id] { return listView }
        let listView = MessageListView()
        listView.session = sessionManager.session(for: id)
        #if !targetEnvironment(macCatalyst)
            listView.onPullToNewConversationUpdate = { [weak self, weak listView] update in
                if let self, let listView, listView === currentMessageListView { updatePullHint(update) }
            }
            listView.onPullToNewConversation = { [weak self, weak listView] in
                if let self, let listView, listView === currentMessageListView { pullDidRequestNewConversation(from: listView) }
            }
        #endif
        messageListViews[id] = listView
        return listView
    }

    let title = TitleBar()
    /// Read-only notice shown beneath `title` when a 5.x conversation failed migration (step 3, commit 7).
    let migrationReadOnlyBanner = MigrationReadOnlyBannerView().with {
        $0.isHidden = true
    }
    /// While the launch is finding out which chats there are.
    private let listingIndicator = UIActivityIndicatorView(style: .medium)
    var onCreateNewChat: (() -> Void)?
    var onSuggestNewChat: ((Conversation.ID) -> Void)?

    init() {
        super.init(frame: .zero)
        #if !targetEnvironment(macCatalyst)
            let escapeButtonGlass = escapeButton.wrappedInFloatingButtonSurface()
            ([bottomEdgeBlur, bottomEdgeFill, editorBackgroundView, editor] + [topEdgeBlur, topEdgeTint].compactMap(\.self) + [pullHintLabel, title, migrationReadOnlyBanner, escapeButtonGlass]).forEach(addSubview)
            editor.cardFillColor = .background
            let editorBounds: ConstraintRelatableTarget = safeAreaLayoutGuide
        #else
            [editorBackgroundView, editor, title, migrationReadOnlyBanner].forEach(addSubview)
            let editorBounds: ConstraintRelatableTarget = self
        #endif

        addSubview(listingIndicator)
        listingIndicator.snp.makeConstraints { $0.center.equalToSuperview() }
        editor.handlerColor = handlerColor
        editor.delegate = self
        addInteraction(UIDropInteraction(delegate: self))
        editor.toolApproval.onDecision = { [weak self] request, decision in
            if let self, let id = conversationIdentifier { sessionManager.session(for: id).toolApprovalGate.resolve(request.id, with: decision) }
        }
        editor.quickSettingBar.terminateAction = { [weak self] in
            if let self, let id = conversationIdentifier { sessionManager.session(for: id).cancelCurrentTask {} }
        }
        editor.snp.makeConstraints { make in
            #if targetEnvironment(macCatalyst)
                make.bottom.equalToSuperview()
            #else
                editorBottomConstraint = make.bottom.equalTo(safeAreaLayoutGuide).constraint
            #endif
            make.centerX.equalTo(editorBounds)
            editorReadableWidthConstraint = make.width.lessThanOrEqualTo(Self.editorReadableWidth).constraint
            make.width.lessThanOrEqualTo(editorBounds)
            make.width.equalTo(editorBounds).priority(.low)
        }
        editorBackgroundView.snp.makeConstraints { make in
            make.left.right.equalToSuperview()
            #if targetEnvironment(macCatalyst)
                make.bottom.equalToSuperview()
            #else
                make.bottom.equalToSuperview().offset(128)
            #endif
            make.top.equalTo(editor.snp.top).offset(-4)
        }
        #if !targetEnvironment(macCatalyst)
            escapeButtonGlass.snp.makeConstraints { make in
                make.top.equalTo(safeAreaLayoutGuide).inset(8)
                make.leading.equalTo(safeAreaLayoutGuide).inset(FloatingChrome.edgeInset)
                make.size.equalTo(FloatingChrome.buttonSize)
            }
            title.snp.makeConstraints { make in
                make.left.top.right.equalToSuperview()
                make.bottom.equalTo(escapeButtonGlass).offset(8)
            }
        #else
            setupTitleLayout()
        #endif

        migrationReadOnlyBanner.snp.makeConstraints { make in
            make.top.equalTo(title.snp.bottom).offset(8)
            make.left.right.equalTo(safeAreaLayoutGuide).inset(16)
        }

        title.onCreateNewChat = { [weak self] in self?.onCreateNewChat?() }
        title.onSuggestSelection = { [weak self] in self?.onSuggestNewChat?($0) }
        updateEditorWidth(for: MessageContentWidth.current)
        MessageContentWidth.didChange.sink { [weak self] in self?.updateEditorWidth(for: $0) }.store(in: &cancellables)
        onMain(sessionManager.executingSessionsPublisher) { [weak self] sessions in
            if let self, let id = conversationIdentifier { editor.setProcessingMode(sessions.contains(id)) }
        }
        onMain(editor.heightPublisher) { [weak self] _ in self?.setNeedsLayout() }
        onMain(ConversationManager.removeAllEditorObjectsPublisher) { [weak self] _ in
            let id = self?.conversationIdentifier
            self?.prepareForReuse()
            if let id { self?.use(conversation: id) }
        }
        onMain(ModelManager.shared.modelChangedPublisher) { [weak self] _ in self?.editor.updateModelinfoFile() }
        onMain(LaunchLoadCoordinator.shared.finishedParts) { [weak self] parts in
            guard let self else { return }
            editor.quickSettingBar.isModelLoaded = parts.contains(.models)
            editor.quickSettingBar.areToolsLoaded = parts.contains(.tools)
            editor.updateModelinfoFile(postUpdate: false)
        }
        onMain(DataAreaMigrationCoordinator.shared.failedItems) { [weak self] _ in self?.handleFailedItemsUpdated() }
        observeConversationNotification("RefreshRichEditor") { [weak self] _ in self?.editor.restoreEditorStatusIfPossible() }
        observeConversationNotification("TriggerSendMessage") { [weak self] _ in self?.submitPendingSend() }
        editor.onPhotosLoaded = { [weak self] in
            // After what was chosen together with the photo, such as the rest of a folder.
            self?.editor.importQueue.enqueue { [weak self] in self?.submitPendingSend() }
        }
    }
    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    /// Sends what a Shortcut asked to send in the open conversation. While a photo loads there it stays pending.
    private func submitPendingSend(restoresDraft: Bool = false) {
        guard let id = conversationIdentifier, editor.attachmentsBar.loadingIDs.isEmpty,
              ShortcutPendingSendCoordinator.shared.consumePendingSend(for: id)
        else { return }
        if restoresDraft { editor.restoreEditorStatusIfPossible() }
        editor.submitValues()
    }

    private func onMain<P: Publisher>(_ publisher: P, _ block: @escaping (P.Output) -> Void) where P.Failure == Never {
        publisher.ensureMainThread().sink(receiveValue: block).store(in: &cancellables)
    }

    private func observeConversationNotification(_ name: String, handler: @escaping (Conversation.ID) -> Void) {
        onMain(NotificationCenter.default.publisher(for: NSNotification.Name(name))) { [weak self] notification in
            if let self, let id = notification.object as? Conversation.ID, id == conversationIdentifier { handler(id) }
        }
    }

    var isReadOnlyMigrationFallback: Bool {
        guard let id = conversationIdentifier else { return false }
        if DataAreaMigrationCoordinator.shared.isFailedConversation(id) { return true }
        return sessionManager.cachedSession(for: id)?.isReadOnlyMigrationFallback ?? false
    }

    func focusEditor() {
        // Over the migration page the keyboard would cover its only button.
        guard !isReadOnlyMigrationFallback, MigrationFlow.presentedEntry == nil else { return }
        editor.focus()
    }

    func updateReadOnlyMigrationState() {
        let readOnly = isReadOnlyMigrationFallback
        let wasHidden = migrationReadOnlyBanner.isHidden
        migrationReadOnlyBanner.isHidden = !readOnly
        // What is written while no chat is there yet would belong to none.
        let isListing = conversationIdentifier == nil && ConversationManager.shared.isListingConversationFiles
        if isListing, !listingIndicator.isAnimating {
            listingIndicator.startAnimating()
            ConversationManager.shared.whenConversationFilesListed { [weak self] in self?.updateReadOnlyMigrationState() }
        } else if !isListing {
            listingIndicator.stopAnimating()
        }
        editor.isUserInteractionEnabled = !readOnly && !isListing
        editor.alpha = readOnly ? 0.45 : 1.0
        if readOnly {
            editor.endEditing(true)
        }
        if wasHidden != migrationReadOnlyBanner.isHidden {
            setNeedsLayout()
            updateCurrentMessageListInsets()
        }
    }

    private func handleFailedItemsUpdated() {
        if let id = conversationIdentifier {
            let latestSession = sessionManager.session(for: id)
            if let listView = messageListViews[id], listView.session !== latestSession {
                listView.session = latestSession
            }
            readOnlyFallbackCancellable = latestSession.readOnlyMigrationFallback.ensureMainThread().sink { [weak self] _ in
                self?.updateReadOnlyMigrationState()
            }
        }
        updateReadOnlyMigrationState()
    }

    private func focusLinkedMessageIfNeeded(in conversation: Conversation.ID) {
        if let messageID = FlowDownLinkRouter.takePendingFocus(for: conversation) { currentMessageListView?.focus(onMessage: messageID) }
    }

    private func updateEditorWidth(for contentWidth: MessageContentWidth) {
        if contentWidth == .compact { editorReadableWidthConstraint?.activate() } else { editorReadableWidthConstraint?.deactivate() }
        setNeedsLayout()
    }

    func prepareForReuse() {
        #if !targetEnvironment(macCatalyst)
            currentMessageListView?.cancelPullToNewConversation()
        #endif
        if let id = conversationIdentifier, sessionManager.isSessionExecuting(id) {
            // Keep executing list attached so responder-chain presentations stay valid.
            currentMessageListView?.isHidden = true
        } else {
            currentMessageListView?.removeFromSuperview()
        }
        conversationIdentifier = nil
        toolApprovalCancellable = nil
        readOnlyFallbackCancellable = nil
        editor.showToolApproval(nil)
        editor.prepareForReuse()
        updateReadOnlyMigrationState()
    }

    func setupTitleLayout(_ height: CGFloat? = nil) {
        title.snp.remakeConstraints { make in
            make.left.top.right.equalToSuperview()
            if let height { make.height.equalTo(height).priority(.high) }
        }
    }

    func use(conversation: Conversation.ID, completion: (() -> Void)? = nil) {
        if conversationIdentifier == conversation {
            sessionManager.cachedSession(for: conversation)?.engine?.retryDownloadOnUserOpen()
            submitPendingSend(restoresDraft: true)
            focusLinkedMessageIfNeeded(in: conversation)
            completion?()
            return
        }
        // The menus switch without `prepareForReuse()`.
        if let left = conversationIdentifier { ShortcutPendingSendCoordinator.shared.consumePendingSend(for: left) }
        conversationIdentifier = conversation
        let openedSession = sessionManager.session(for: conversation)
        if let listView = currentMessageListView {
            // A list kept from before all sessions were closed (another data area, say) still shows the closed one.
            if listView.session !== openedSession { listView.session = openedSession }
            #if !targetEnvironment(macCatalyst)
                FloatingChrome.configureTopEdge(of: listView.listView)
                FloatingChrome.hideSystemBottomEdge(of: listView.listView)
            #endif
            if listView.superview !== self {
                #if targetEnvironment(macCatalyst)
                    insertSubview(listView, belowSubview: editorBackgroundView)
                    listView.snp.makeConstraints { $0.edges.equalToSuperview() }
                #else
                    insertSubview(listView, belowSubview: bottomEdgeBlur)
                    listView.snp.makeConstraints { make in
                        make.top.bottom.equalToSuperview()
                        make.left.right.equalTo(safeAreaLayoutGuide)
                    }
                #endif
            }
            listView.isHidden = false
            #if !targetEnvironment(macCatalyst)
                observeTopEdgeOffset(of: listView.listView)
            #endif
        }
        for (key, listView) in messageListViews where key != conversation { listView.isHidden = true }
        ConversationManager.shared.moveDraftsOfArrivedConversations(opening: conversation)
        editor.use(identifier: conversation)
        title.use(identifier: conversation)
        openedSession.engine?.retryDownloadOnUserOpen()
        // Deferred so republishing the conversation list does not re-enter mid-switch.
        DispatchQueue.main.async { openedSession.applyFallbackTitleIfNeeded() }
        editor.setProcessingMode(sessionManager.isSessionExecuting(conversation), animated: false)
        updateReadOnlyMigrationState()
        updateCurrentMessageListInsets()
        toolApprovalCancellable = openedSession.toolApprovalGate.pendingRequest.ensureMainThread().sink { [weak self] in self?.editor.showToolApproval($0) }
        readOnlyFallbackCancellable = openedSession.readOnlyMigrationFallback.ensureMainThread().sink { [weak self] _ in
            self?.updateReadOnlyMigrationState()
        }
        offloadModelsToSession(modelIdentifier: modelIdentifier())
        removeUnusedListViews()
        focusLinkedMessageIfNeeded(in: conversation)
        Task { @MainActor [weak self] in
            if let self, conversationIdentifier == conversation { submitPendingSend() }
            completion?()
        }
    }

    override func layoutSubviews() {
        #if !targetEnvironment(macCatalyst)
            let editorOffset = safeAreaInsets.bottom + editor.spacing - FloatingChrome.bottomRowInset(of: self, margin: editor.spacing)
            if let editorBottomConstraint, editorBottomConstraint.layoutConstraints.first?.constant != editorOffset {
                editorBottomConstraint.update(offset: editorOffset)
            }
        #endif
        super.layoutSubviews()
        updateCurrentMessageListInsets()
        #if !targetEnvironment(macCatalyst)
            layoutEdgeBlurs()
            updateTopEdgeVisibility()
            if pullHintState != nil { layoutPullHint(overscroll: pullHintOverscroll) }
        #endif
    }

    #if !targetEnvironment(macCatalyst)
        override func safeAreaInsetsDidChange() {
            super.safeAreaInsetsDidChange()
            setNeedsLayout()
        }

        private func observeTopEdgeOffset(of scrollView: UIScrollView) {
            topEdgeOffsetObservations = [
                scrollView.observe(\.contentOffset) { [weak self] _, _ in MainActor.assumeIsolated { self?.updateTopEdgeVisibility() } },
                scrollView.observe(\.contentInset) { [weak self] _, _ in MainActor.assumeIsolated { self?.updateTopEdgeVisibility() } },
            ]
            updateTopEdgeVisibility()
        }

        private func updateTopEdgeVisibility() {
            let scrolled = currentMessageListView.map { $0.listView.contentOffset.y + $0.listView.adjustedContentInset.top } ?? 0
            let alpha = (min(max(scrolled / Self.topEdgeFadeDistance, 0), 1) * 100).rounded() / 100
            for view in [topEdgeBlur, topEdgeTint].compactMap(\.self) where view.alpha != alpha { view.alpha = alpha }
        }

        private func layoutEdgeBlurs() {
            let button = escapeButton.convert(escapeButton.bounds, to: self)
            if let topEdgeBlur {
                let height = FloatingChrome.topEdgeHeight(buttonBottom: button.maxY)
                let frame = CGRect(x: 0, y: 0, width: bounds.width, height: height)
                let style = FloatingChrome.topEdgeStyle(height: height, buttonTop: button.minY)
                topEdgeBlur.frame = frame
                if topEdgeBlur.style != style { topEdgeBlur.style = style }
                if let topEdgeTint {
                    topEdgeTint.frame = frame
                    topEdgeTint.update(opacity: FloatingChrome.topEdgeTintOpacity, style: style)
                }
            }
            let card = editor.convert(editor.shadowContainer.frame, to: self)
            let edgeTop = max(0, card.minY - FloatingChrome.tail)
            let fillTop = max(edgeTop, card.midY)
            bottomEdgeBlur.frame = CGRect(x: 0, y: edgeTop, width: bounds.width, height: fillTop - edgeTop)
            if bottomEdgeBlur.style != FloatingChrome.fullFadeEdgeStyle { bottomEdgeBlur.style = FloatingChrome.fullFadeEdgeStyle }
            bottomEdgeFill.frame = CGRect(x: 0, y: fillTop, width: bounds.width, height: max(0, bounds.height - fillTop))
        }

        struct PullHintLayout: Equatable {
            var size: CGSize
            var center: CGPoint
            var alpha: CGFloat
        }

        static func pullHintLayout(
            bounds: CGRect, safeAreaInsets: UIEdgeInsets, titleBottom: CGFloat,
            listTopInset: CGFloat, overscroll: CGFloat, fittingSize: (CGFloat) -> CGSize,
        ) -> PullHintLayout {
            let safeWidth = max(0, bounds.width - safeAreaInsets.left - safeAreaInsets.right)
            let maxWidth = max(0, safeWidth - pullHintHorizontalMargin * 2)
            let gap = listTopInset - titleBottom
            let fitted = fittingSize(maxWidth)
            let size = CGSize(width: min(fitted.width, maxWidth), height: fitted.height)
            return PullHintLayout(
                size: size,
                center: CGPoint(x: bounds.minX + safeAreaInsets.left + safeWidth / 2, y: titleBottom + (gap + overscroll) / 2),
                alpha: min(max((overscroll - (size.height - gap)) / 24, 0), 1),
            )
        }

        func updatePullHint(_ update: PullToNewConversation.Update) {
            guard let hint = update.hint else {
                pullHintState = nil
                pullHintOverscroll = 0
                if pullHintLabel.alpha > 0 {
                    UIView.animate(withDuration: 0.2, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) { self.pullHintLabel.alpha = 0 }
                }
                return
            }
            if pullHintState == nil {
                pullHaptic.prepare()
                pullHintLabel.layer.removeAllAnimations()
            }
            if pullHintState != hint {
                let text = hint == .pull ? String(localized: "Pull down for new conversation") : String(localized: "Release for new conversation")
                if pullHintState == nil {
                    pullHintLabel.text = text
                } else {
                    UIView.transition(with: pullHintLabel, duration: 0.15, options: [.transitionCrossDissolve, .allowUserInteraction]) { self.pullHintLabel.text = text }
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
            let layout = Self.pullHintLayout(
                bounds: bounds, safeAreaInsets: safeAreaInsets,
                titleBottom: titleBottom, listTopInset: currentMessageListView?.contentSafeAreaInsets.top ?? titleBottom,
                overscroll: overscroll, fittingSize: { self.pullHintLabel.sizeThatFits(CGSize(width: $0, height: .greatestFiniteMagnitude)) },
            )
            pullHintLabel.bounds = CGRect(origin: .zero, size: layout.size)
            pullHintLabel.center = layout.center
            pullHintLabel.alpha = layout.alpha
        }

        private func pullDidRequestNewConversation(from listView: MessageListView) {
            guard let id = conversationIdentifier else { return }
            if sessionManager.session(for: id).messages.allSatisfy({ $0.role == .system }) {
                Indicator.present(title: "Already in a new conversation", referencingView: self)
                return
            }
            if let snapshot = listView.snapshotView(afterScreenUpdates: false) {
                snapshot.frame = listView.frame
                snapshot.isUserInteractionEnabled = false
                insertSubview(snapshot, aboveSubview: listView)
                UIView.animate(withDuration: 0.35, delay: 0, options: [.curveEaseOut]) {
                    snapshot.transform = CGAffineTransform(translationX: 0, y: self.bounds.height / 4)
                    snapshot.alpha = 0
                } completion: { _ in snapshot.removeFromSuperview() }
            }
            onCreateNewChat?()
        }
    #endif

    private func updateCurrentMessageListInsets() {
        guard let listView = currentMessageListView else { return }
        let visibleEditorTop = min(editor.frame.minY, editorBackgroundView.frame.minY)
        let contentBottom = bounds.height - visibleEditorTop + 16
        let topAnchor = migrationReadOnlyBanner.isHidden
            ? title.frame.maxY
            : max(title.frame.maxY, migrationReadOnlyBanner.frame.maxY)
        listView.contentSafeAreaInsets = UIEdgeInsets(top: topAnchor + 16, left: 0, bottom: contentBottom, right: 0)
        #if targetEnvironment(macCatalyst)
            let indicatorBottom = bounds.height - visibleEditorTop
        #else
            let indicatorBottom = contentBottom
        #endif
        listView.scrollIndicatorInsets = UIEdgeInsets(top: topAnchor, left: 0, bottom: indicatorBottom, right: 0)
    }

    private func removeUnusedListViews() {
        let activeIDs = Set(ConversationManager.shared.conversations.value.keys)
        // Never the one on the screen: a conversation opened before the update moved it is listed in lowercase since.
        for key in messageListViews.keys where key != conversationIdentifier && !activeIDs.contains(key) { messageListViews.removeValue(forKey: key)?.removeFromSuperview() }
    }
}

extension ChatView {
    final class MigrationReadOnlyBannerView: UIView {
        let iconView = UIImageView(image: UIImage(systemName: "exclamationmark.triangle.fill")).with {
            $0.tintColor = .systemOrange
            $0.contentMode = .scaleAspectFit
            $0.setContentHuggingPriority(.required, for: .horizontal)
            $0.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        let label = UILabel().with {
            $0.font = .preferredFont(forTextStyle: .footnote)
            $0.textColor = .secondaryLabel
            $0.numberOfLines = 0
            $0.text = String(
                localized: "This conversation could not be updated. You can view and export it, but cannot send new messages.",
            )
        }

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .secondarySystemBackground
            layer.cornerRadius = 10
            layer.cornerCurve = .continuous
            let stack = UIStackView(arrangedSubviews: [iconView, label]).with {
                $0.axis = .horizontal
                $0.alignment = .top
                $0.spacing = 8
            }
            addSubview(stack)
            iconView.snp.makeConstraints { $0.width.height.equalTo(16) }
            stack.snp.makeConstraints { make in
                make.edges.equalToSuperview().inset(UIEdgeInsets(top: 10, left: 12, bottom: 10, right: 12))
            }
        }

        @available(*, unavailable)
        required init?(coder _: NSCoder) { fatalError() }
    }

    class TitleBar: UIView {
        class EasyMenuButton: UIButton {
            open var easyHitInsets = UIEdgeInsets(top: -16, left: -16, bottom: -16, right: -16)
            override open func point(inside point: CGPoint, with _: UIEvent?) -> Bool { bounds.inset(by: easyHitInsets).contains(point) }
        }

        let textLabel = AnimatedTextLabel().with {
            #if targetEnvironment(macCatalyst)
                $0.font = .preferredFont(forTextStyle: .body).bold
            #else
                $0.font = .systemFont(ofSize: 17, weight: .semibold)
            #endif
            $0.textColor = .label
            $0.textAlignment = .center
            $0.clipsToBounds = false
        }
        let icon = UIImageView().with {
            $0.contentMode = .scaleAspectFit
            $0.tintColor = .accent
        }
        let menuButton = EasyMenuButton().with {
            var config = UIButton.Configuration.plain()
            #if targetEnvironment(macCatalyst)
                config.image = UIImage(systemName: "chevron.down")
                $0.tintColor = .gray.withAlphaComponent(0.5)
            #else
                config.image = UIImage(systemName: "chevron.down", withConfiguration: FloatingChrome.iconConfiguration)
                config.baseForegroundColor = .label
                config.contentInsets = .zero
                $0.tintColor = .label
            #endif
            $0.imageView?.contentMode = .scaleAspectFit
            $0.configuration = config
            $0.showsMenuAsPrimaryAction = true
            $0.accessibilityLabel = String(localized: "Conversation Actions")
        }
        #if targetEnvironment(macCatalyst)
            let bg = UIView().with { $0.backgroundColor = .background }
            let sep = SeparatorView()
        #else
            let backgroundContainer = ChatHeaderGlassBackgroundContainerView()
        #endif
        var cancellables = Set<AnyCancellable>()
        var onCreateNewChat: (() -> Void)?
        var onSuggestSelection: ((Conversation.ID) -> Void)?
        private var conv: Conversation.ID?
        private struct Shown: Equatable {
            var identifier: Conversation.ID?
            var title: String?
            var icon: Data?
        }
        private var shown = Shown()
        private(set) lazy var menuHost: MenuHost = MenuHost.makeConversationHost(
            viewControllerProvider: { [weak self] in self?.parentViewController },
            place: currentMenuPlace(),
            anchorViewProvider: { [weak self] in self?.menuButton },
            onCreateNewChat: { [weak self] in self?.onCreateNewChat?() },
            onSelectConversation: { [weak self] id in self?.onSuggestSelection?(id) },
        )

        init() {
            super.init(frame: .zero)
            translatesAutoresizingMaskIntoConstraints = false
            snp.makeConstraints { $0.height.equalTo(40).priority(.low) }
            #if targetEnvironment(macCatalyst)
                [bg, sep].forEach(addSubview)
                bg.snp.makeConstraints { make in
                    make.left.bottom.right.equalToSuperview()
                    make.top.equalToSuperview().offset(-128)
                }
                sep.snp.makeConstraints { make in
                    make.left.right.bottom.equalToSuperview()
                    make.height.equalTo(1)
                }
                let (host, menuTarget, menuInset, menuSize): (UIView, UIView, CGFloat, CGFloat) = (self, menuButton, 20, 18)
            #else
                clipsToBounds = false
                addSubview(backgroundContainer)
                let (host, menuTarget, menuInset, menuSize) = (backgroundContainer.contentView, menuButton.wrappedInFloatingButtonSurface(), FloatingChrome.edgeInset, FloatingChrome.buttonSize)
                icon.alpha = 0
            #endif
            [icon, textLabel, menuTarget].forEach(host.addSubview)
            icon.snp.makeConstraints { make in
                make.centerY.equalToSuperview()
                make.left.equalToSuperview().inset(20)
                make.size.equalTo(24)
            }
            menuTarget.snp.makeConstraints { make in
                make.centerY.equalToSuperview()
                make.right.equalToSuperview().inset(menuInset)
                make.size.equalTo(menuSize)
            }
            textLabel.snp.makeConstraints { make in
                make.center.equalToSuperview()
                make.top.greaterThanOrEqualToSuperview()
                make.bottom.lessThanOrEqualToSuperview()
                make.left.greaterThanOrEqualTo(icon.snp.right).offset(8)
                #if !targetEnvironment(macCatalyst)
                    make.left.greaterThanOrEqualToSuperview().inset(FloatingChrome.edgeInset + FloatingChrome.buttonSize + 8)
                #endif
                make.right.lessThanOrEqualTo(menuTarget.snp.left).offset(-8)
            }
            menuHost.attachButtonMenu(
                to: menuButton,
                subject: { [weak self] in
                    guard let conv = self?.conv,
                          let conversation = ConversationManager.shared.conversation(identifier: conv)
                    else { return nil }
                    return .conversation(MenuConversationRef.from(conversation: conversation))
                },
                facts: { [weak self] in
                    guard let conv = self?.conv,
                          let conversation = ConversationManager.shared.conversation(identifier: conv)
                    else { return MenuFacts() }
                    return MenuFacts.forConversation(conversation)
                },
                place: { [weak self] in
                    self?.currentMenuPlace() ?? MenuPlace(screen: .chatTitleBar)
                },
            )
            ConversationManager.shared.conversations.ensureMainThread()
                .sink { [weak self] _ in self?.use(identifier: self?.conv) }.store(in: &cancellables)
            #if !targetEnvironment(macCatalyst)
                _ = registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: TitleBar, _: UITraitCollection) in view.updateBackgroundInterfaceStyle() }
                updateBackgroundInterfaceStyle()
            #endif
        }
        @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

        #if !targetEnvironment(macCatalyst)
            override func layoutSubviews() {
                super.layoutSubviews()
                let insets = safeAreaInsets
                backgroundContainer.frame = CGRect(x: insets.left, y: insets.top, width: max(0, bounds.width - insets.left - insets.right), height: max(0, bounds.height - insets.top))
            }
            override func safeAreaInsetsDidChange() {
                super.safeAreaInsetsDidChange()
                setNeedsLayout()
            }
            override func didMoveToWindow() {
                super.didMoveToWindow()
                updateBackgroundInterfaceStyle()
            }
            private func updateBackgroundInterfaceStyle() { backgroundContainer.update(isDark: traitCollection.userInterfaceStyle == .dark) }
            func setDecorativeBackgroundHidden(_ isHidden: Bool) { backgroundContainer.setVisualEffectEnabled(!isHidden) }
        #else
            func setDecorativeBackgroundHidden(_ isHidden: Bool) {
                bg.isHidden = isHidden
                sep.isHidden = isHidden
            }
        #endif

        func use(identifier: Conversation.ID?) {
            conv = identifier
            let conversation = ConversationManager.shared.conversation(identifier: identifier)
            // Blank until a conversation is selected, so launch goes straight to its title instead of rolling through the fallback.
            let title = identifier.map { _ in conversation?.title ?? String(localized: "Untitled") }
            // The list is published for a change of any conversation, one after the other during a migration.
            let new = Shown(identifier: identifier, title: title, icon: conversation?.icon)
            guard new != shown else { return }
            shown = new
            icon.image = conversation?.interfaceImage
            doWithAnimation { self.textLabel.text = title }
        }

        func currentMenuPlace(
            isMacCatalystOverride: Bool? = nil,
            isSidebarCollapsedOverride: Bool? = nil,
        ) -> MenuPlace {
            #if targetEnvironment(macCatalyst)
                let isCatalyst = isMacCatalystOverride ?? true
            #else
                let isCatalyst = isMacCatalystOverride ?? false
            #endif
            let isCollapsed = isSidebarCollapsedOverride ?? ((parentViewController as? MainController)?.isSidebarCollapsed ?? false)
            return MenuPlace(
                screen: .chatTitleBar,
                isMacCatalyst: isCatalyst,
                isSidebarCollapsed: isCollapsed,
            )
        }
    }
}

#if !targetEnvironment(macCatalyst)
    final class ChatHeaderGlassBackgroundContainerView: UIView {
        private let effectView: UIVisualEffectView?
        private let enabledEffect: UIVisualEffect?
        var contentView: UIView { effectView?.contentView ?? self }

        override init(frame: CGRect) {
            if #available(iOS 26.0, *) {
                let effect = UIGlassContainerEffect()
                effect.spacing = 7.0
                effectView = UIVisualEffectView(effect: effect)
                enabledEffect = effect
            } else {
                effectView = nil
                enabledEffect = nil
            }
            super.init(frame: frame)
            if let effectView { addSubview(effectView) }
        }
        @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }
        override func layoutSubviews() {
            super.layoutSubviews()
            effectView?.frame = bounds
        }
        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
            guard !alpha.isZero, !isHidden, isUserInteractionEnabled else { return nil }
            for view in contentView.subviews.reversed() {
                if let hit = view.hitTest(convert(point, to: view), with: event), hit.isUserInteractionEnabled { return hit }
            }
            return nil
        }
        func update(isDark: Bool) {
            if #available(iOS 26.0, *) { effectView?.overrideUserInterfaceStyle = isDark ? .dark : .light }
        }
        func setVisualEffectEnabled(_ isEnabled: Bool) { effectView?.effect = isEnabled ? enabledEffect : nil }
    }
#endif

struct PullToNewConversation: Equatable {
    enum Hint: Equatable { case pull, release }
    struct Update: Equatable {
        var hint: Hint?
        var overscroll: CGFloat
        var crossedThreshold: Bool
        static let hidden = Update(hint: nil, overscroll: 0, crossedThreshold: false)
    }

    static let defaultThreshold: CGFloat = 80
    static let defaultHysteresis: CGFloat = 8
    static let restingTolerance: CGFloat = 1
    let threshold: CGFloat
    let hysteresis: CGFloat
    private(set) var isEligible = false
    private(set) var isArmed = false

    init(threshold: CGFloat = defaultThreshold, hysteresis: CGFloat = defaultHysteresis) {
        precondition(threshold > 0 && hysteresis >= 0 && hysteresis < threshold)
        self.threshold = threshold
        self.hysteresis = hysteresis
    }
    mutating func beginDragging(overscroll: CGFloat) {
        isEligible = overscroll >= -Self.restingTolerance
        isArmed = false
    }
    mutating func update(overscroll: CGFloat, isTracking: Bool) -> Update {
        guard isEligible, isTracking else {
            isArmed = false
            return .hidden
        }
        let pulled = max(overscroll, 0)
        var crossed = false
        if isArmed {
            if pulled < threshold - hysteresis { isArmed = false }
        } else if pulled >= threshold {
            isArmed = true
            crossed = true
        }
        return pulled > 0 ? Update(hint: isArmed ? .release : .pull, overscroll: pulled, crossedThreshold: crossed) : .hidden
    }
    mutating func endDragging(overscroll: CGFloat) -> Bool {
        defer { cancel() }
        guard isEligible else { return false }
        let pulled = max(overscroll, 0)
        return isArmed ? pulled >= threshold - hysteresis : pulled >= threshold
    }
    mutating func cancel() {
        isEligible = false
        isArmed = false
    }
}
