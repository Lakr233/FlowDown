import AlertController
import Combine
import os
import Storage
import UIKit

class MainController: UIViewController, UIGestureRecognizerDelegate {
    static let catalystTitleBarHeight: CGFloat = 32
    static let drawerLayoutMaximumWidth: CGFloat = 500
    static let sidebarCollapsedKey = "SidebarCollapsed"
    static let relaxedLayoutSpacing: CGFloat = 20
    static let minimumChatWidth: CGFloat = 300

    enum SidebarPresentation { case drawer, overlay, persistent }
    struct SidebarFoldSplit: Equatable {
        let sidebarWidth: CGFloat
        let chatSpacing: CGFloat
    }

    let textureBackground = UIImageView().with {
        $0.image = .backgroundTexture
        $0.contentMode = .scaleAspectFill
        $0.backgroundColor = .background
        #if targetEnvironment(macCatalyst)
            $0.alpha = 0
            $0.isHidden = true
        #else
            $0.alpha = 0.2
            let vfxView = UIVisualEffectView(effect: UIBlurEffect(style: .regular))
            $0.addSubview(vfxView)
            vfxView.snp.makeConstraints { $0.edges.equalToSuperview() }
        #endif
    }
    let sidebarLayoutView = SafeInputView()
    let sidebarDragger = SidebarDraggerView()
    let contentView = SafeInputView()
    let contentShadowView = UIView()
    let gestureLayoutGuide = UILayoutGuide()
    let chatView = ChatView()
    let sidebar = Sidebar()

    private struct LaunchMigrationRetryState {
        var pendingIntroGate = false
        var retryTask: Task<Void, Never>?
    }

    var hasScheduledWelcome = false
    var hasScheduledLaunchExperience = false
    var hasPresentedLaunchMigration = false
    var pendingLaunchMigrationEntry: MigrationFlow.Entry?
    var launchMigrationPresentationDelay: TimeInterval = 0.15
    var launchMigrationRetryInterval: TimeInterval = 0.3
    var launchMigrationDetachedTimeout: TimeInterval = 5.0
    var launchMigrationPresenter: (UIViewController, MigrationFlow.Entry) -> Bool = { presenter, entry in
        MigrationFlow.present(from: presenter, entry: entry) != nil
    }
    private var launchExperienceCancellable: AnyCancellable?
    private let launchMigrationRetryState = OSAllocatedUnfairLock(initialState: LaunchMigrationRetryState())
    private var pendingLaunchMigrationDetachedSince: Date?
    var appliedSidebarFoldSplit: SidebarFoldSplit?
    var bootAlertMessageQueue: [String] = []
    var cancellables = Set<AnyCancellable>()
    var firstTouchLocation: CGPoint?
    var lastTouchBegin = Date(timeIntervalSince1970: 0)
    var touchesMoved = false
    let horizontalThreshold: CGFloat = 32

    private var sidebarLayoutTick: CADisplayLink?
    private var sidebarPresentation: SidebarPresentation?
    private var isAdaptingSidebarToLayout = false
    private var previousFrame: CGRect = .zero

    static var storedSidebarCollapsed: Bool? { UserDefaults.standard.object(forKey: sidebarCollapsedKey) as? Bool }
    static func usesDrawerLayout(width: CGFloat) -> Bool { width < drawerLayoutMaximumWidth }
    static func allowsSidebarPersistence(horizontalSizeClass: UIUserInterfaceSizeClass, size: CGSize) -> Bool {
        horizontalSizeClass == .regular && !usesDrawerLayout(width: size.width) && (size.width > size.height || size.width > 800)
    }

    var allowSidebarPersistence: Bool { Self.allowsSidebarPersistence(horizontalSizeClass: traitCollection.horizontalSizeClass, size: view.bounds.size) }
    var resolvedSidebarWidth: CGFloat { min(sidebarWidth, max(0, view.bounds.width - Self.minimumChatWidth)) }
    var sidebarBottomInset: CGFloat { FloatingChrome.bottomRowInset(of: view, margin: Self.relaxedLayoutSpacing) - view.safeAreaInsets.bottom }
    var allowsContentInteraction: Bool {
        #if targetEnvironment(macCatalyst)
            true
        #else
            isSidebarCollapsed || allowSidebarPersistence
        #endif
    }
    var currentSidebarPresentation: SidebarPresentation {
        if Self.usesDrawerLayout(width: view.bounds.width) { return .drawer }
        return allowSidebarPersistence ? .persistent : .overlay
    }

    var sidebarWidth: CGFloat = 256 { didSet { if oldValue != sidebarWidth { scheduleSidebarLayout() } } }

    var isSidebarCollapsed: Bool {
        didSet {
            guard oldValue != isSidebarCollapsed, !isAdaptingSidebarToLayout else { return }
            if sidebarPresentation != .drawer { UserDefaults.standard.set(isSidebarCollapsed, forKey: Self.sidebarCollapsedKey) }
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            updateViewConstraints()
            contentView.contentView.isUserInteractionEnabled = allowsContentInteraction
            #if !targetEnvironment(macCatalyst)
                if allowSidebarPersistence {
                    Task { @MainActor [weak self] in
                        try? await Task.sleep(for: .seconds(0.25))
                        self?.sidebarDragger.showDragger()
                        try? await Task.sleep(for: .seconds(0.25))
                        self?.sidebarDragger.hideDragger()
                    }
                }
            #endif
        }
    }

    init() {
        #if targetEnvironment(macCatalyst)
            isSidebarCollapsed = Self.storedSidebarCollapsed ?? false
        #else
            isSidebarCollapsed = Self.storedSidebarCollapsed ?? true
        #endif
        super.init(nibName: nil, bundle: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(resetGestures), name: UIApplication.willResignActiveNotification, object: nil)
        sidebarDragger.$currentValue.removeDuplicates().map { CGFloat($0) }.ensureMainThread()
            .assign(to: \.sidebarWidth, on: self).store(in: &chatView.cancellables)
        sidebarDragger.onSuggestCollapse = { [weak self] in self?.suggestSidebar(collapsed: true) ?? false }
        sidebarDragger.onSuggestExpand = { [weak self] in self?.suggestSidebar(collapsed: false) ?? false }
    }
    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }
    deinit {
        NotificationCenter.default.removeObserver(self)
        let (shouldReleaseIntroGate, retryTask) = launchMigrationRetryState.withLock { state -> (Bool, Task<Void, Never>?) in
            let release = state.pendingIntroGate
            let task = state.retryTask
            state.pendingIntroGate = false
            state.retryTask = nil
            return (release, task)
        }
        retryTask?.cancel()
        if shouldReleaseIntroGate, DataAreaMigrationCoordinator.shared.isAwaitingFirstUpgradeConfirmation {
            DataAreaMigrationCoordinator.shared.confirmFirstUpgradeMigration()
        }
    }

    private func suggestSidebar(collapsed: Bool) -> Bool {
        guard isSidebarCollapsed != collapsed else { return false }
        view.doWithAnimation { self.isSidebarCollapsed = collapsed }
        return true
    }

    // Coalesce continuous drags onto CADisplayLink so animated layouts never outrun run-loop commits.
    func scheduleSidebarLayout() {
        guard sidebarLayoutTick == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(applySidebarLayout))
        link.add(to: .main, forMode: .common)
        sidebarLayoutTick = link
    }

    @objc private func applySidebarLayout() {
        sidebarLayoutTick?.invalidate()
        sidebarLayoutTick = nil
        view.doWithAnimation(duration: 0.2) { self.updateViewConstraints() }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        #if targetEnvironment(macCatalyst)
            view.backgroundColor = .clear
        #else
            view.backgroundColor = .background
        #endif
        view.addLayoutGuide(gestureLayoutGuide)
        [textureBackground, sidebarLayoutView, contentShadowView, contentView, sidebarDragger].forEach(view.addSubview)
        sidebarLayoutView.contentView.addSubview(sidebar)
        contentView.contentView.addSubview(chatView)
        #if !targetEnvironment(macCatalyst)
            let edgePan = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(handleEdgePan(_:)))
            edgePan.edges = .left
            edgePan.delegate = self
            view.addGestureRecognizer(edgePan)
            _ = registerForTraitChanges([UITraitHorizontalSizeClass.self]) { (controller: MainController, _: UITraitCollection) in
                controller.view.setNeedsUpdateConstraints()
                controller.view.setNeedsLayout()
            }
            installFoldObserver()
        #endif
        setupViews()
        installLaunchCover()
    }

    /// The cold launch (Ato 6170): the launch screen's plain background stays over the first screen until the current
    /// conversation, the conversation list, the models and the tools are loaded, or `LaunchLoadCoordinator.budget` has
    /// passed; what is still loading then fills in where it is shown.
    private func installLaunchCover() {
        let coordinator = LaunchLoadCoordinator.shared
        coordinator.observeAppLaunch()
        guard !coordinator.isPresented.value else { return }
        let cover = UIView()
        cover.backgroundColor = .systemBackground
        cover.accessibilityIdentifier = "LaunchCover"
        view.addSubview(cover)
        cover.snp.makeConstraints { $0.edges.equalToSuperview() }
        coordinator.whenPresented { [weak cover] in
            guard let cover else { return }
            cover.superview?.bringSubviewToFront(cover)
            UIView.animate(withDuration: 0.2, animations: { cover.alpha = 0 }, completion: { _ in cover.removeFromSuperview() })
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        scheduleLaunchExperienceIfNeeded()
        attemptPresentPendingLaunchMigrationIfPossible()
    }

    override func updateViewConstraints() {
        super.updateViewConstraints()
        #if !targetEnvironment(macCatalyst)
            let presentation = currentSidebarPresentation
            adaptSidebar(to: presentation)
        #endif
        sidebarDragger.isCollapsed = isSidebarCollapsed
        sidebarDragger.layoutMaximalValue = Int(max(0, view.bounds.width - Self.minimumChatWidth))
        #if targetEnvironment(macCatalyst)
            setupLayoutAsCatalyst()
        #else
            applyIOSSidebarLayout(isDrawer: presentation == .drawer)
        #endif
    }

    private func adaptSidebar(to presentation: SidebarPresentation) {
        guard view.bounds.width > 0 else { return }
        let previous = sidebarPresentation
        sidebarPresentation = presentation
        guard previous != presentation else { return }
        var collapsed = isSidebarCollapsed
        if presentation == .drawer { collapsed = true }
        else if presentation == .persistent, previous != nil, collapsed, Self.storedSidebarCollapsed == false { collapsed = false }
        guard collapsed != isSidebarCollapsed else { return }
        isAdaptingSidebarToLayout = true
        isSidebarCollapsed = collapsed
        isAdaptingSidebarToLayout = false
        contentView.contentView.isUserInteractionEnabled = allowsContentInteraction
    }

    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        if previousFrame != view.frame {
            previousFrame = view.frame
            updateViewConstraints()
        }
    }

    #if !targetEnvironment(macCatalyst)
        override func viewSafeAreaInsetsDidChange() {
            super.viewSafeAreaInsetsDidChange()
            view.setNeedsUpdateConstraints()
        }
    #endif

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        updateShadowPath()
        contentView.contentView.isUserInteractionEnabled = allowsContentInteraction
        #if !targetEnvironment(macCatalyst)
            if currentSidebarPresentation == .persistent, sidebarSplitAtFold() != appliedSidebarFoldSplit { scheduleSidebarLayout() }
        #endif
    }

    func updateShadowPath() {
        let rect = view.convert(contentView.frame, to: contentShadowView)
        let radius = contentView.layer.cornerRadius
        contentShadowView.layer.shadowPath = (contentView.layer.cornerCurve == .continuous
            ? UIBezierPath.continuousRoundedRect(rect, cornerRadius: radius)
            : UIBezierPath(roundedRect: rect, cornerRadius: radius)).cgPath
    }

    private func setupViews() {
        textureBackground.snp.makeConstraints { $0.edges.equalToSuperview() }
        #if targetEnvironment(macCatalyst)
            sidebarLayoutView.clipsToBounds = true
        #else
            sidebarLayoutView.clipsToBounds = false
        #endif
        for layer in [contentView.layer, contentShadowView.layer] {
            layer.cornerRadius = 12
            layer.cornerCurve = .continuous
        }
        contentView.layer.masksToBounds = true
        contentView.backgroundColor = .background
        contentShadowView.snp.makeConstraints { $0.edges.equalTo(contentView) }
        sidebarDragger.snp.makeConstraints { make in
            make.right.equalTo(contentView.snp.left)
            make.top.bottom.equalToSuperview()
            make.width.equalTo(SidebarDraggerView.interactiveWidth)
        }
        contentView.hideKeyboardWhenTappedAround()
        chatView.onCreateNewChat = { [weak self] in self?.requestNewChat() }
        chatView.onSuggestNewChat = { ChatSelection.shared.select($0, options: [.collapseSidebar, .focusEditor]) }
        chatView.snp.makeConstraints { $0.edges.equalToSuperview() }
        sidebar.snp.makeConstraints { $0.edges.equalToSuperview() }
        sidebar.conversationSelectionView.tableView.gestureRecognizers?
            .compactMap { $0 as? UIPanGestureRecognizer }.forEach { $0.cancelsTouchesInView = false }
        #if !targetEnvironment(macCatalyst)
            contentView.keyboardLayoutGuide.usesBottomSafeArea = false
            sidebarLayoutView.keyboardLayoutGuide.usesBottomSafeArea = false
            contentView.contentView.snp.remakeConstraints { make in
                make.left.right.top.equalToSuperview()
                make.bottom.equalTo(contentView.keyboardLayoutGuide.snp.top)
            }
            chatView.escapeButton.addAction(UIAction { [weak self] _ in
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                self?.view.doWithAnimation { self?.isSidebarCollapsed.toggle() }
            }, for: .touchUpInside)
        #endif
        ChatSelection.shared.selection.receive(on: DispatchQueue.main).sink { [weak self] selection in
            guard let self else { return }
            switch selection {
            case .none: load(nil)
            case let .conversation(identifier, options):
                load(identifier)
                if options.contains(.collapseSidebar), !allowSidebarPersistence, !isSidebarCollapsed {
                    view.doWithAnimation { self.isSidebarCollapsed = true }
                }
                if options.contains(.focusEditor) { Task { @MainActor in self.chatView.focusEditor() } }
            }
        }.store(in: &cancellables)
    }

    func load(_ conv: Conversation.ID?) {
        Logger.ui.debugFile("load called with conversation: \(conv ?? "-1")")
        // Not sent on a later visit. The one a Shortcut opens to send in is kept, also when it is open already.
        if let left = chatView.conversationIdentifier, left != conv {
            ShortcutPendingSendCoordinator.shared.consumePendingSend(for: left)
        }
        chatView.prepareForReuse()
        guard let identifier = conv else { return }
        chatView.use(conversation: identifier)
        ConversationSessionManager.shared.session(for: identifier).updateModels()
    }

    // MARK: - Layout & Foldable Display Split

    private func setShadowVisible(_ visible: Bool) {
        let layer = contentShadowView.layer
        layer.shadowOffset = .zero
        layer.shadowColor = (visible ? UIColor.black : UIColor.clear).cgColor
        layer.shadowRadius = visible ? 8 : 0
        guard visible else {
            layer.shadowOpacity = 0
            return
        }
        #if targetEnvironment(macCatalyst)
            if #available(macOS 26, macCatalyst 26, *) { layer.shadowOpacity = 0.05 }
        #else
            layer.shadowOpacity = 0.1
        #endif
    }

    func setupLayoutAsCatalyst() {
        sidebarDragger.isHidden = false
        sidebar.alpha = isSidebarCollapsed ? 0 : 1
        chatView.title.icon.alpha = isSidebarCollapsed ? 0 : 1
        contentView.layer.cornerRadius = isSidebarCollapsed ? 0 : 10
        contentView.layer.cornerCurve = .continuous
        sidebarLayoutView.snp.remakeConstraints { make in
            make.left.bottom.top.equalTo(view.safeAreaLayoutGuide).inset(16)
            make.width.equalTo(resolvedSidebarWidth)
        }
        sidebarDragger.snp.remakeConstraints { make in
            if isSidebarCollapsed {
                make.left.equalTo(view.safeAreaLayoutGuide)
                make.top.equalToSuperview().offset(Self.catalystTitleBarHeight)
                make.bottom.equalToSuperview()
            } else {
                make.right.equalTo(contentView.snp.left)
                make.top.bottom.equalToSuperview()
            }
            make.width.equalTo(SidebarDraggerView.interactiveWidth)
        }
        contentView.snp.remakeConstraints { make in
            if isSidebarCollapsed { make.edges.equalToSuperview() }
            else {
                make.left.equalTo(sidebarLayoutView.snp.right).offset(16)
                make.top.bottom.right.equalToSuperview().inset(10)
            }
        }
        chatView.setupTitleLayout(64)
        setShadowVisible(true)
    }

    func applyIOSSidebarLayout(isDrawer: Bool) {
        let foldSplit = (!isDrawer && allowSidebarPersistence) ? sidebarSplitAtFold() : nil
        appliedSidebarFoldSplit = foldSplit
        let width = foldSplit?.sidebarWidth ?? resolvedSidebarWidth
        sidebarDragger.isHidden = isDrawer || (foldSplit != nil && !isSidebarCollapsed)
        sidebarLayoutView.snp.remakeConstraints { make in
            make.top.equalTo(view.safeAreaLayoutGuide).inset(20)
            make.bottom.equalTo(view.safeAreaLayoutGuide).inset(sidebarBottomInset)
            if isSidebarCollapsed {
                make.left.equalToSuperview().offset(-50)
                if isDrawer { make.width.equalTo(view.snp.width).offset(-40) } else { make.width.equalTo(width) }
            } else {
                make.left.equalTo(view.safeAreaLayoutGuide).inset(Self.relaxedLayoutSpacing)
                if isDrawer { make.right.equalTo(view.safeAreaLayoutGuide).inset(60) } else { make.width.equalTo(width) }
            }
        }
        gestureLayoutGuide.snp.remakeConstraints { make in
            make.top.bottom.equalToSuperview()
            make.width.equalTo(0)
            if isSidebarCollapsed { make.left.equalToSuperview() } else { make.left.equalTo(sidebarLayoutView.snp.right) }
        }
        if isSidebarCollapsed {
            contentView.layer.cornerRadius = isDrawer ? 0 : 8
            contentView.snp.remakeConstraints { make in
                make.top.bottom.width.equalToSuperview()
                make.left.equalTo(gestureLayoutGuide.snp.right)
            }
            setShadowVisible(false)
        } else if !isDrawer && allowSidebarPersistence {
            contentView.layer.cornerRadius = 0
            contentView.snp.remakeConstraints { make in
                make.left.equalTo(gestureLayoutGuide.snp.right).offset(foldSplit?.chatSpacing ?? Self.relaxedLayoutSpacing)
                make.right.top.bottom.equalToSuperview()
            }
            setShadowVisible(false)
        } else {
            contentView.layer.cornerRadius = 28
            contentView.snp.remakeConstraints { make in
                make.left.equalTo(gestureLayoutGuide.snp.right).offset(20)
                make.width.equalToSuperview()
                make.top.bottom.equalTo(sidebarLayoutView)
            }
            setShadowVisible(true)
        }
    }

    static func sidebarSplit(fold: CGRect, sidebarMinX: CGFloat, minimumWidth: CGFloat, maximumWidth: CGFloat) -> SidebarFoldSplit? {
        let width = fold.minX - relaxedLayoutSpacing - sidebarMinX
        guard width >= minimumWidth, width <= maximumWidth else { return nil }
        return SidebarFoldSplit(sidebarWidth: width, chatSpacing: fold.maxX - (sidebarMinX + width))
    }

    func sidebarSplitAtFold() -> SidebarFoldSplit? {
        guard let fold = activeVerticalDivision() else { return nil }
        return Self.sidebarSplit(
            fold: fold, sidebarMinX: view.safeAreaInsets.left + Self.relaxedLayoutSpacing,
            minimumWidth: CGFloat(sidebarDragger.allowedMinimalValue),
            maximumWidth: min(CGFloat(sidebarDragger.allowedMaximalValue), view.bounds.width - Self.minimumChatWidth),
        )
    }

    private func activeVerticalDivision() -> CGRect? {
        #if FLOWDOWN_HAS_RESERVED_REGIONS && !targetEnvironment(macCatalyst)
            if #available(iOS 27.1, *), view.window != nil {
                let content = view.bounds
                for region in view.reservedRegions(kind: .division) {
                    let frame: CGRect = region.frame
                    // Compare edges explicitly: zero-width fold lines fail CGRect.intersects.
                    guard region.isActive, frame.height >= frame.width,
                          frame.maxY > content.minY, frame.minY < content.maxY,
                          frame.minX > content.minX, frame.maxX < content.maxX else { continue }
                    return frame
                }
            }
        #endif
        return nil
    }

    func installFoldObserver() {
        #if FLOWDOWN_HAS_RESERVED_REGIONS && !targetEnvironment(macCatalyst)
            if #available(iOS 27.1, *) {
                view.addInteraction(UIHingeInteraction { @Sendable [weak self] _, _ in
                    Task { @MainActor [weak self] in if let self, view.window != nil { scheduleSidebarLayout() } }
                })
            }
        #endif
    }

    // MARK: - Touch, Gesture & Catalyst Window Drag

    private func scheduleGestureReset() {
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(resetGestures), object: nil)
        perform(#selector(resetGestures), with: nil, afterDelay: 0.25)
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesBegan(touches, with: event)
        guard presentedViewController == nil else { return }
        firstTouchLocation = touches.first?.location(in: view)
        touchesMoved = false
        #if targetEnvironment(macCatalyst)
            let shouldZoom = isTouchingHandlerBarArea(touches) && Date().timeIntervalSince(lastTouchBegin) < 0.25
            defer { if shouldZoom { performZoom() } }
        #endif
        lastTouchBegin = .init()
        scheduleGestureReset()
    }

    func isTouchingHandlerBarArea(_ touches: Set<UITouch>) -> Bool {
        #if targetEnvironment(macCatalyst)
            guard presentedViewController == nil, touches.count == 1,
                  let touch = touches.first, let window = view.window, !sidebarDragger.isDragging,
                  sidebarDragger.isHidden || !sidebarDragger.frame.contains(touch.location(in: view)) else { return false }
            return touch.location(in: window).y < Self.catalystTitleBarHeight
                || chatView.title.bounds.contains(touch.location(in: chatView))
                || sidebar.brandingLabel.bounds.contains(touch.location(in: sidebar.brandingLabel))
        #else
            return false
        #endif
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        #if targetEnvironment(macCatalyst)
            if isTouchingHandlerBarArea(touches) {
                dispatchTouchAsWindowMovement()
                return
            }
        #endif
        super.touchesMoved(touches, with: event)
        scheduleGestureReset()
        guard presentedViewController == nil else { return }
        #if !targetEnvironment(macCatalyst)
            guard let touch = touches.first, let firstTouchLocation else { return }
            let offsetX = touch.location(in: view).x - firstTouchLocation.x
            guard abs(offsetX) > horizontalThreshold else { return }
            touchesMoved = true
            view.endEditing(true)
            if updateGestureStatus(withOffset: offsetX) { self.firstTouchLocation = touch.location(in: view) }
        #endif
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesEnded(touches, with: event)
        #if !targetEnvironment(macCatalyst)
            if presentedViewController == nil, let touch = touches.first, !isSidebarCollapsed, !touchesMoved,
               !allowSidebarPersistence, contentView.frame.contains(touch.location(in: view))
            {
                view.doWithAnimation { self.isSidebarCollapsed = true }
            }
        #endif
        resetGestures()
    }

    @objc func resetGestures() {
        firstTouchLocation = nil
        touchesMoved = false
        updateLayoutGuide(withOffset: 0)
    }

    func updateGestureStatus(withOffset offset: CGFloat) -> Bool {
        updateLayoutGuide(withOffset: offset)
        let shouldToggle = isSidebarCollapsed ? offset > 100 : offset < -100
        if shouldToggle { view.doWithAnimation { self.isSidebarCollapsed.toggle() } }
        return shouldToggle
    }

    @objc func handleEdgePan(_ gesture: UIScreenEdgePanGestureRecognizer) {
        guard isSidebarCollapsed else { return }
        let translation = gesture.translation(in: view)
        let progress = max(0, min(translation.x / 100, 1.0))
        switch gesture.state {
        case .began, .changed: updateLayoutGuide(withOffset: max(0, translation.x))
        case .ended where progress > 0.5 || gesture.velocity(in: view).x > 300: view.doWithAnimation { self.isSidebarCollapsed = false }
        case .ended, .cancelled, .failed: updateLayoutGuide(withOffset: 0)
        default: break
        }
    }

    private func updateLayoutGuide(withOffset offset: CGFloat) {
        #if !targetEnvironment(macCatalyst)
            let clamped = offset > 0 ? offset * 0.1 : offset
            view.doWithAnimation { [self] in
                if isSidebarCollapsed { gestureLayoutGuide.snp.updateConstraints { $0.width.equalTo(max(0, offset)) } }
                else { gestureLayoutGuide.snp.updateConstraints { $0.left.equalTo(sidebarLayoutView.snp.right).offset(clamped) } }
            }
        #endif
    }

    #if targetEnvironment(macCatalyst)
        private var sharedNSApplication: NSObject? {
            (NSClassFromString("NSApplication") as? NSObject.Type)?.value(forKey: "sharedApplication") as? NSObject
        }
        private func dispatchTouchAsWindowMovement() {
            guard let event = sharedNSApplication?.value(forKey: "currentEvent") as? NSObject,
                  let nsWindow = event.value(forKey: "window") as? NSObject else { return }
            nsWindow.perform(NSSelectorFromString("performWindowDragWithEvent:"), with: event)
        }
        private func performZoom() {
            guard let app = sharedNSApplication, app.responds(to: NSSelectorFromString("windows")),
                  let windows = app.value(forKey: "windows") as? [NSObject] else { return }
            assert(!windows.isEmpty, "No windows found in shared application")
            let sel = NSSelectorFromString("performZoom:")
            windows.filter { $0.responds(to: sel) }.forEach { $0.perform(sel, with: nil) }
        }
    #endif

    // MARK: - Actions & Boot

    @objc func requestNewChat() { sidebar.newChatDidCreated(ConversationManager.shared.createNewConversation().id) }
    @objc func openSettings() { sidebar.settingButton.buttonAction() }
    @objc func openSidebar() { view.doWithAnimation { self.isSidebarCollapsed = false } }
    @objc func searchConversationsFromMenu(_: Any? = nil) { sidebar.searchButton.delegate?.searchButtonDidTap() }

    func sendMessageToCurrentConversation(_ message: String) {
        Logger.app.infoFile("attempting to send message: \(message)")
        guard let conversationID = chatView.conversationIdentifier else { return }
        guard ConversationManager.shared.conversationExists(conversationID) else {
            showErrorAlert(title: "Conversation Missing", message: "The selected conversation could not be found. Please choose another conversation or create a new one.")
            return
        }
        let session = ConversationSessionManager.shared.session(for: conversationID)
        let modelID = ModelManager.ModelIdentifier.availableDefaultModel
        guard !modelID.isEmpty else {
            showErrorAlert(title: "No Model Available", message: "Please add some models to use. You can choose to download models, or use cloud model from well known service providers.") {
                let setting = SettingController()
                SettingController.setNextEntryPage(.modelManagement)
                self.present(setting, animated: true)
            }
            return
        }
        guard chatView.currentMessageListView != nil else { return }
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            showErrorAlert(title: "Error", message: "Empty message.")
            return
        }
        session.doInfere(modelID: modelID, inputObject: RichEditorView.Object(text: trimmed)) {
            Logger.app.infoFile("message sent and AI response triggered successfully via URL scheme")
        }
    }

    private func showErrorAlert(title: String.LocalizationValue, message: String.LocalizationValue, completion: @escaping @MainActor () -> Void = {}) {
        Task { @MainActor [weak self] in self?.presentSimpleAlert(title: title, message: message, confirmAttribute: .normal, onConfirm: completion) }
    }

    func queueBootMessage(text: String.LocalizationValue) {
        bootAlertMessageQueue.append(String(localized: text))
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(presentNextBootMessage), object: nil)
        perform(#selector(presentNextBootMessage), with: nil, afterDelay: 0.5)
    }

    @objc func presentNextBootMessage() {
        let text = bootAlertMessageQueue.joined(separator: "\n")
        bootAlertMessageQueue.removeAll()
        var host: UIViewController = self
        while let child = host.presentedViewController { host = child }
        host.presentSimpleAlert(title: "External Resources", message: "\(text)")
    }

    func queueNewConversation(text: String, shouldSend: Bool = false) {
        Task { @MainActor in
            // The 6.0 path (step 3, commit 3.5): a URL arriving at launch waits until the data area is listed.
            await ConversationManager.shared.conversationFilesListed()
            let conversation = ConversationManager.shared.createNewConversation(autoSelect: true)
            guard shouldSend else { return }
            try? await Task.sleep(nanoseconds: 500_000_000)
            if self.chatView.conversationIdentifier == conversation.id { self.sendMessageToCurrentConversation(text) }
        }
    }

    static func shouldSuppressWelcome(for decision: MigrationLaunchDecision) -> Bool {
        decision != .notNeeded
    }

    func scheduleLaunchExperienceIfNeeded() {
        #if DEBUG
            if let preview = MigrationFlowPreviewScenario.current {
                guard !hasScheduledLaunchExperience else { return }
                hasScheduledLaunchExperience = true
                hasScheduledWelcome = true
                if preview == .backgroundBanner {
                    let snapshot = preview.snapshot
                    DataAreaMigrationCoordinator.shared.uiSnapshot.send(snapshot)
                    DataAreaMigrationCoordinator.shared.progress.send(snapshot.progress)
                    isSidebarCollapsed = false
                    return
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                    guard let self, presentedViewController == nil else { return }
                    MigrationFlow.presentPreview(from: self, scenario: preview)
                }
                return
            }
        #endif

        guard !hasScheduledLaunchExperience else { return }
        hasScheduledLaunchExperience = true

        launchExperienceCancellable = DataAreaMigrationCoordinator.shared.launchDecision
            .receive(on: DispatchQueue.main)
            .sink { [weak self] decision in
                self?.handleLaunchMigrationDecision(decision)
            }
    }

    func handleLaunchMigrationDecision(_ decision: MigrationLaunchDecision) {
        switch decision {
        case .pending:
            return
        case .notNeeded:
            launchExperienceCancellable = nil
            clearPendingLaunchMigration()
            scheduleWelcomeIfNeeded()
        case .intro, .resumeProgress:
            launchExperienceCancellable = nil
            // Mutually exclusive with `WelcomeFlow`: suppress onboarding for this launch while `MigrationFlow` runs.
            hasScheduledWelcome = true
            guard !hasPresentedLaunchMigration else { return }
            let entry: MigrationFlow.Entry = decision == .intro ? .intro : .progress
            pendingLaunchMigrationEntry = entry
            pendingLaunchMigrationDetachedSince = nil
            launchMigrationRetryState.withLock { $0.pendingIntroGate = (entry == .intro) }
            schedulePendingLaunchMigrationAttempt(delay: launchMigrationPresentationDelay)
        }
    }

    func attemptPresentPendingLaunchMigrationIfPossible() {
        guard !hasPresentedLaunchMigration, let entry = pendingLaunchMigrationEntry else { return }

        if MigrationFlow.isPresenting {
            hasPresentedLaunchMigration = true
            // The page of "Migrate Data" is there already, and that tap was the "Continue" the launch waits for.
            if entry == .intro { DataAreaMigrationCoordinator.shared.confirmFirstUpgradeMigration() }
            clearPendingLaunchMigration()
            return
        }

        let isAttachedToWindow = viewIfLoaded?.window != nil && !isBeingDismissed
        if !isAttachedToWindow {
            let now = Date()
            let detachedSince = pendingLaunchMigrationDetachedSince ?? now
            pendingLaunchMigrationDetachedSince = detachedSince
            if now.timeIntervalSince(detachedSince) >= launchMigrationDetachedTimeout {
                clearPendingLaunchMigration()
                if entry == .intro, DataAreaMigrationCoordinator.shared.isAwaitingFirstUpgradeConfirmation {
                    DataAreaMigrationCoordinator.shared.confirmFirstUpgradeMigration()
                }
                return
            }
            schedulePendingLaunchMigrationAttempt(delay: launchMigrationRetryInterval)
            return
        }

        pendingLaunchMigrationDetachedSince = nil

        guard presentedViewController == nil else {
            schedulePendingLaunchMigrationAttempt(delay: launchMigrationRetryInterval)
            return
        }

        if launchMigrationPresenter(self, entry) {
            hasPresentedLaunchMigration = true
            clearPendingLaunchMigration()
        } else {
            schedulePendingLaunchMigrationAttempt(delay: launchMigrationRetryInterval)
        }
    }

    private func schedulePendingLaunchMigrationAttempt(delay: TimeInterval) {
        let clampedDelay = max(0, delay)
        let nextTask = Task { @MainActor [weak self] in
            if clampedDelay > 0 {
                let ns = UInt64((clampedDelay * 1_000_000_000).rounded())
                try? await Task.sleep(nanoseconds: ns)
            }
            guard !Task.isCancelled else { return }
            self?.attemptPresentPendingLaunchMigrationIfPossible()
        }
        let previousTask = launchMigrationRetryState.withLock { state -> Task<Void, Never>? in
            let old = state.retryTask
            state.retryTask = nextTask
            return old
        }
        previousTask?.cancel()
    }

    private func clearPendingLaunchMigration() {
        pendingLaunchMigrationEntry = nil
        pendingLaunchMigrationDetachedSince = nil
        let previousTask = launchMigrationRetryState.withLock { state -> Task<Void, Never>? in
            state.pendingIntroGate = false
            let old = state.retryTask
            state.retryTask = nil
            return old
        }
        previousTask?.cancel()
    }

    func scheduleWelcomeIfNeeded() {
        WelcomeExperience.discardBlankPendingCloudModelAtLaunch()
        guard !hasScheduledWelcome, WelcomeExperience.shouldPresentAtLaunch(hasExistingModel: { WelcomeExperience.hasExistingModel }) else { return }
        hasScheduledWelcome = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            if let self, WelcomeExperience.shouldPresent, presentedViewController == nil { WelcomeFlow.present(from: self) }
        }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith _: UIGestureRecognizer) -> Bool {
        gestureRecognizer is UIScreenEdgePanGestureRecognizer
    }
    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let edgePan = gestureRecognizer as? UIScreenEdgePanGestureRecognizer else { return true }
        return isSidebarCollapsed && edgePan.edges == .left
    }
}
