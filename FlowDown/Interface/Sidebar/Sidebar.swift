import Combine
import SnapKit
import Storage
import UIKit

class Sidebar: UIView, NewChatButton.Delegate, SearchControllerOpenButton.Delegate {
    let brandingLabel = BrandingLabel().with {
        $0.font = .preferredFont(forTextStyle: .title3).bold
        #if DEBUG
            $0.text? += " 🐦"
            $0.sizeToFit()
        #endif
    }
    let newChatButton = NewChatButton()
    let searchButton = SearchControllerOpenButton()
    let settingButton = SettingButton()
    let conversationSelectionView = ConversationSelectionView()
    let syncIndicator = SidebarSyncLabel()
    private let spacing: CGFloat = 16
    #if !targetEnvironment(macCatalyst)
        let topEdgeBlur = ProgressiveBlurView()
        private var listTopConstraint: Constraint?
    #endif

    init() {
        super.init(frame: .zero)
        #if targetEnvironment(macCatalyst)
            let (newChatView, newChatSize): (UIView, CGFloat) = (newChatButton, 32)
        #else
            let (newChatView, newChatSize) = (newChatButton.wrappedInFloatingButtonSurface(), FloatingChrome.buttonSize)
        #endif
        addSubview(conversationSelectionView)
        #if !targetEnvironment(macCatalyst)
            addSubview(topEdgeBlur)
        #endif
        [brandingLabel, newChatView, settingButton, searchButton, syncIndicator].forEach(addSubview)
        newChatButton.delegate = self
        searchButton.delegate = self

        brandingLabel.snp.makeConstraints { make in
            make.left.top.equalToSuperview()
            make.right.equalTo(newChatView.snp.left).offset(-spacing)
        }
        newChatView.snp.makeConstraints { make in
            make.right.equalToSuperview()
            make.size.equalTo(newChatSize)
            make.centerY.equalTo(brandingLabel)
        }
        settingButton.snp.makeConstraints { make in
            make.left.bottom.equalToSuperview()
            make.size.equalTo(32)
        }
        searchButton.snp.makeConstraints { make in
            make.right.bottom.equalToSuperview()
            make.size.equalTo(32)
        }
        syncIndicator.snp.makeConstraints { make in
            make.bottom.equalToSuperview()
            make.left.equalTo(settingButton.snp.right).offset(8)
            make.right.equalTo(searchButton.snp.left).offset(-8)
            make.height.equalTo(32)
        }
        #if !targetEnvironment(macCatalyst)
            conversationSelectionView.tableView.contentInsetAdjustmentBehavior = .never
            FloatingChrome.configureTopEdge(of: conversationSelectionView.tableView)
        #endif
        conversationSelectionView.snp.makeConstraints { make in
            #if targetEnvironment(macCatalyst)
                make.top.equalTo(brandingLabel.snp.bottom).offset(spacing)
            #else
                listTopConstraint = make.top.equalToSuperview().constraint
            #endif
            make.bottom.equalTo(settingButton.snp.top).offset(-spacing)
            make.left.right.equalToSuperview()
        }
    }
    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    #if !targetEnvironment(macCatalyst)
        override func layoutSubviews() {
            super.layoutSubviews()
            let overshoot = max(0, window.map { convert(bounds.origin, to: $0).y } ?? 0)
            let buttonBottom = newChatButton.convert(newChatButton.bounds, to: self).maxY
            if listTopConstraint?.layoutConstraints.first?.constant != -overshoot {
                listTopConstraint?.update(offset: -overshoot)
                setNeedsLayout()
            }
            let tableView = conversationSelectionView.tableView
            let topInset = overshoot + brandingLabel.frame.maxY + spacing
            if tableView.contentInset.top != topInset {
                let atTop = tableView.contentOffset.y <= -tableView.adjustedContentInset.top + 1
                tableView.contentInset.top = topInset
                tableView.verticalScrollIndicatorInsets.top = topInset
                if atTop { tableView.contentOffset.y = -topInset }
            }
            let frameInWindow = window.map { convert(bounds, to: $0) }
            let leading = max(0, frameInWindow?.minX ?? 0)
            let trailing = max(0, (window?.bounds.width ?? 0) - (frameInWindow?.maxX ?? 0))
            topEdgeBlur.layoutAsBarEdge(CGRect(
                x: -leading, y: -overshoot, width: leading + bounds.width + trailing,
                height: FloatingChrome.pageEdgeHeight(controlBottom: overshoot + buttonBottom),
            ))
        }
    #endif

    func newChatDidCreated(_ identifier: Conversation.ID) {
        ChatSelection.shared.select(identifier, options: [.collapseSidebar, .focusEditor])
    }

    func searchButtonDidTap() {
        if let existing = parentViewController?.presentedViewController as? ConversationSearchController {
            existing.contentController.searchField.becomeFirstResponder()
            return
        }
        let controller = ConversationSearchController { id in
            if let id { ChatSelection.shared.select(id, options: [.collapseSidebar]) }
        }
        parentViewController?.present(controller, animated: !controller.usesFloatingPanel)
    }
}

class SidebarSyncLabel: UIView {
    private static let formatter = RelativeDateTimeFormatter().with { $0.unitsStyle = .short }
    let textLabel = AnimatedTextLabel().with {
        $0.font = .preferredFont(forTextStyle: .caption1)
        $0.textColor = .secondaryLabel
        $0.alpha = 0.5
        $0.textAlignment = .center
        $0.clipsToBounds = true
    }
    var cancellables = Set<AnyCancellable>()

    init() {
        super.init(frame: .zero)
        addSubview(textLabel)
        textLabel.snp.makeConstraints { $0.edges.equalToSuperview() }
        for delay in [0.1, 1.0] {
            NotificationCenter.default.publisher(for: SyncEngine.SyncStatusChanged)
                .delay(for: .seconds(delay), scheduler: DispatchQueue.main)
                .sink { [weak self] _ in self?.updateSyncStatus() }
                .store(in: &cancellables)
        }
    }
    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }

    func updateSyncStatus() {
        guard !ConversationSessionManager.usesConversationFile() else {
            textLabel.text = ""
            return
        }
        if SyncEngine.isSynchronizing {
            textLabel.text = String(localized: "Syncing with iCloud")
        } else if let date = SyncEngine.LastSyncDate,
                  // Offset by -1s so RelativeDateTimeFormatter never shows "in 0 sec".
                  let dateText = Self.formatter.string(for: date.addingTimeInterval(-1))
        {
            textLabel.text = String(localized: "Last synced \(dateText)")
        }
        scheduleTextDismissal()
    }

    func scheduleTextDismissal() {
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(dismissText), object: nil)
        perform(#selector(dismissText), with: nil, afterDelay: 3.0)
    }

    @objc func dismissText() { textLabel.text = "" }
}
