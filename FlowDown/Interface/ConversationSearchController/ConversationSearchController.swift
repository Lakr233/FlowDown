import SnapKit
import Storage
import UIKit

struct ConversationSearchResult {
    enum MatchType: Equatable { case recent, title, message }

    let conversation: Conversation
    let matchType: MatchType
    let matchedText: String
    var messagePreview: String? = nil
}

extension UIKeyCommand {
    static func priority(_ input: String, modifiers: UIKeyModifierFlags = [], action: Selector) -> UIKeyCommand {
        UIKeyCommand(input: input, modifierFlags: modifiers, action: action).with { $0.wantsPriorityOverSystemBehavior = true }
    }

    static func searchShortcuts(escape: Selector, number: Selector) -> [UIKeyCommand] {
        [.priority(inputEscape, action: escape)] + (1 ... 9).map { .priority(String($0), modifiers: [.command], action: number) }
    }

    var shortcutDigit: Int? { input.flatMap(Int.init).flatMap { (1 ... 9).contains($0) ? $0 : nil } }
}

final class SpotlightSearchField: UITextField {
    weak var keyboardNavigationDelegate: KeyboardNavigationDelegate?

    override var keyCommands: [UIKeyCommand]? {
        var commands = super.keyCommands ?? []
        // Let active IME composition use arrow keys for candidate selection.
        if markedTextRange == nil {
            commands += [
                .priority(UIKeyCommand.inputUpArrow, action: #selector(handleUpArrow)),
                .priority(UIKeyCommand.inputDownArrow, action: #selector(handleDownArrow)),
            ]
        }
        return commands + UIKeyCommand.searchShortcuts(escape: #selector(handleEscape), number: #selector(handleCommandNumber(_:)))
    }

    @objc private func handleUpArrow() { keyboardNavigationDelegate?.didPressUpArrow() }
    @objc private func handleDownArrow() { keyboardNavigationDelegate?.didPressDownArrow() }
    @objc private func handleEscape() { keyboardNavigationDelegate?.didPressEscape() }
    @objc private func handleCommandNumber(_ command: UIKeyCommand) {
        if let number = command.shortcutDigit { keyboardNavigationDelegate?.didPressCommandNumber(number) }
    }
}

final class ConversationSearchController: UIViewController, UIGestureRecognizerDelegate, UIAdaptivePresentationControllerDelegate {
    typealias SearchCallback = (Conversation.ID?) -> Void

    let contentController: SearchContentController
    let usesFloatingPanel: Bool

    private let shadowContainerView = UIView()
    private let panelContainerView = UIView().with {
        $0.layer.cornerRadius = 16
        $0.layer.cornerCurve = .continuous
        $0.layer.borderWidth = 0.5
        $0.clipsToBounds = true
    }
    private var panelTopConstraint: Constraint?
    private var panelWidthConstraint: Constraint?
    private var panelHeightConstraint: Constraint?

    init(callback: @escaping SearchCallback) {
        let floating = Self.resolveFloatingPanelMode()
        usesFloatingPanel = floating
        contentController = SearchContentController(callback: callback, isFloatingPanel: floating)
        super.init(nibName: nil, bundle: nil)
        if floating {
            modalPresentationStyle = .overFullScreen
            modalTransitionStyle = .crossDissolve
        } else {
            modalPresentationStyle = .pageSheet
            modalTransitionStyle = .coverVertical
            isModalInPresentation = false
            sheetPresentationController?.with {
                $0.detents = [.large()]
                $0.prefersGrabberVisible = true
                $0.preferredCornerRadius = 20
            }
        }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        if usesFloatingPanel {
            view.backgroundColor = .clear
            view.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(handleDismissAction)).with {
                $0.cancelsTouchesInView = false
                $0.delegate = self
            })
            view.addSubview(shadowContainerView)
            shadowContainerView.addSubview(panelContainerView)
            shadowContainerView.snp.makeConstraints { make in
                make.centerX.equalToSuperview()
                panelWidthConstraint = make.width.equalTo(540).constraint
                make.top.greaterThanOrEqualTo(view.safeAreaLayoutGuide).offset(16)
                make.bottom.lessThanOrEqualTo(view.keyboardLayoutGuide.snp.top).offset(-16)
                panelTopConstraint = make.top.equalToSuperview().offset(120).priority(600).constraint
                panelHeightConstraint = make.height.equalTo(contentController.preferredPanelHeight).priority(.high).constraint
            }
            panelContainerView.snp.makeConstraints { $0.edges.equalToSuperview() }
            contentController.onPreferredHeightChange = { [weak self] height in
                guard let self else { return }
                panelHeightConstraint?.update(offset: height)
                view.layoutIfNeeded()
                updateShadowPath()
            }
            updateFloatingPanelAppearance()
        } else {
            view.backgroundColor = .background
        }
        let container = usesFloatingPanel ? panelContainerView : view!
        addChild(contentController)
        container.addSubview(contentController.view)
        contentController.view.snp.makeConstraints { $0.edges.equalToSuperview() }
        contentController.didMove(toParent: self)
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _) in self.updateFloatingPanelAppearance() }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if !usesFloatingPanel { presentationController?.delegate = self }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard usesFloatingPanel else { return }
        panelWidthConstraint?.update(offset: min(540, max(280, view.bounds.width - 32)))
        panelTopConstraint?.update(offset: max(view.safeAreaInsets.top + 16, round(view.bounds.height * 0.16)))
        updateShadowPath()
    }

    override var keyCommands: [UIKeyCommand]? {
        (super.keyCommands ?? []) + [.priority(UIKeyCommand.inputEscape, action: #selector(handleDismissAction))]
    }

    @objc private func handleDismissAction() { contentController.dismissPanel(selecting: nil) }
    func gestureRecognizer(_: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool { !panelContainerView.bounds.contains(touch.location(in: panelContainerView)) }
    func presentationControllerDidDismiss(_: UIPresentationController) { contentController.notifyDismissedWithoutSelectionIfNeeded() }

    private func updateShadowPath() {
        shadowContainerView.layer.shadowPath = UIBezierPath(roundedRect: shadowContainerView.bounds, cornerRadius: 16).cgPath
    }

    private func updateFloatingPanelAppearance() {
        guard usesFloatingPanel else { return }
        let isDark = traitCollection.userInterfaceStyle == .dark
        panelContainerView.backgroundColor = isDark ? UIColor(red: 44 / 255, green: 44 / 255, blue: 46 / 255, alpha: 1) : UIColor(white: 252 / 255, alpha: 1)
        panelContainerView.layer.borderColor = (isDark ? UIColor.white.withAlphaComponent(0.14) : UIColor.black.withAlphaComponent(0.10)).cgColor
        shadowContainerView.layer.shadowColor = UIColor.black.cgColor
        shadowContainerView.layer.shadowOpacity = isDark ? 0.45 : 0.16
        shadowContainerView.layer.shadowRadius = isDark ? 30 : 26
        shadowContainerView.layer.shadowOffset = CGSize(width: 0, height: isDark ? 14 : 10)
    }

    private static func resolveFloatingPanelMode() -> Bool {
        #if targetEnvironment(macCatalyst)
            true
        #else
            guard UIDevice.current.userInterfaceIdiom == .pad else { return false }
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            return (scenes.first { $0.activationState == .foregroundActive } ?? scenes.first)?.traitCollection.horizontalSizeClass != .compact
        #endif
    }
}
