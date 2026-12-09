//
//  ConversationSearchController.swift
//  FlowDown
//
//  Created by 秋星桥 on 2/5/25.
//  Implemented by Alan Ye on 7/8/25 with Love :)
//

import SnapKit
import Storage
import UIKit

final class ConversationSearchController: UIViewController {
    enum PresentationMode {
        case automatic
        case floatingPanel
        case sheet
    }

    let contentController: SearchContentController
    let usesFloatingPanel: Bool

    private let shadowContainerView = UIView()
    private let panelContainerView = UIView()
    private var panelTopConstraint: Constraint?
    private var panelWidthConstraint: Constraint?
    private var panelHeightConstraint: Constraint?

    private static let floatingPanelPreferredWidth: CGFloat = 540
    private static let floatingPanelHorizontalMargin: CGFloat = 16
    private static let floatingPanelTopRatio: CGFloat = 0.16
    private static let floatingPanelCornerRadius: CGFloat = 16

    init(
        presentationMode: PresentationMode = .automatic,
        callback: @escaping SearchCallback,
    ) {
        let floating = Self.resolveFloatingPanelMode(presentationMode)
        usesFloatingPanel = floating
        contentController = SearchContentController(
            callback: callback,
            isFloatingPanel: floating,
        )
        super.init(nibName: nil, bundle: nil)

        if floating {
            modalPresentationStyle = .overFullScreen
            modalTransitionStyle = .crossDissolve
        } else {
            modalPresentationStyle = .pageSheet
            modalTransitionStyle = .coverVertical
            isModalInPresentation = false
            if let sheet = sheetPresentationController {
                sheet.detents = [.large()]
                sheet.prefersGrabberVisible = true
                sheet.preferredCornerRadius = 20
            }
        }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        if usesFloatingPanel {
            setupFloatingPanelLayout()
        } else {
            setupSheetLayout()
        }

        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _) in
            self.updateFloatingPanelAppearance()
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if !usesFloatingPanel {
            presentationController?.delegate = self
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard usesFloatingPanel else { return }

        let availableWidth = max(280, view.bounds.width - Self.floatingPanelHorizontalMargin * 2)
        let targetWidth = min(Self.floatingPanelPreferredWidth, availableWidth)
        panelWidthConstraint?.update(offset: targetWidth)

        let preferredTop = max(
            view.safeAreaInsets.top + 16,
            round(view.bounds.height * Self.floatingPanelTopRatio),
        )
        panelTopConstraint?.update(offset: preferredTop)

        shadowContainerView.layer.shadowPath = UIBezierPath(
            roundedRect: shadowContainerView.bounds,
            cornerRadius: Self.floatingPanelCornerRadius,
        ).cgPath
    }

    override var keyCommands: [UIKeyCommand]? {
        var commands = super.keyCommands ?? []
        let escape = UIKeyCommand(
            input: UIKeyCommand.inputEscape,
            modifierFlags: [],
            action: #selector(handleEscapeKey),
        )
        escape.wantsPriorityOverSystemBehavior = true
        commands.append(escape)
        return commands
    }

    @objc private func handleEscapeKey() {
        contentController.didPressEscape()
    }

    private func setupFloatingPanelLayout() {
        view.backgroundColor = .clear

        let backdropTap = UITapGestureRecognizer(target: self, action: #selector(handleBackdropTap))
        backdropTap.cancelsTouchesInView = false
        backdropTap.delegate = self
        view.addGestureRecognizer(backdropTap)

        shadowContainerView.backgroundColor = .clear
        shadowContainerView.layer.masksToBounds = false

        panelContainerView.layer.cornerRadius = Self.floatingPanelCornerRadius
        panelContainerView.layer.cornerCurve = .continuous
        panelContainerView.layer.borderWidth = 0.5
        panelContainerView.clipsToBounds = true

        view.addSubview(shadowContainerView)
        shadowContainerView.addSubview(panelContainerView)

        shadowContainerView.snp.makeConstraints { make in
            make.centerX.equalToSuperview()
            panelWidthConstraint = make.width.equalTo(Self.floatingPanelPreferredWidth).constraint
            make.top.greaterThanOrEqualTo(view.safeAreaLayoutGuide.snp.top).offset(16)
            make.bottom.lessThanOrEqualTo(view.keyboardLayoutGuide.snp.top).offset(-16)
            panelTopConstraint = make.top.equalToSuperview().offset(120).priority(600).constraint
            panelHeightConstraint = make.height.equalTo(contentController.preferredPanelHeight).priority(.high).constraint
        }

        panelContainerView.snp.makeConstraints { make in
            make.edges.equalToSuperview()
        }

        embedContentController(in: panelContainerView)

        contentController.onPreferredHeightChange = { [weak self] height in
            guard let self else { return }
            self.panelHeightConstraint?.update(offset: height)
            self.view.layoutIfNeeded()
            self.shadowContainerView.layer.shadowPath = UIBezierPath(
                roundedRect: self.shadowContainerView.bounds,
                cornerRadius: Self.floatingPanelCornerRadius,
            ).cgPath
        }

        updateFloatingPanelAppearance()
    }

    private func setupSheetLayout() {
        view.backgroundColor = .background
        embedContentController(in: view)
    }

    private func embedContentController(in container: UIView) {
        addChild(contentController)
        container.addSubview(contentController.view)
        contentController.view.snp.makeConstraints { make in
            make.edges.equalToSuperview()
        }
        contentController.didMove(toParent: self)
    }

    private func updateFloatingPanelAppearance() {
        guard usesFloatingPanel else { return }
        let isDark = traitCollection.userInterfaceStyle == .dark

        panelContainerView.backgroundColor = isDark
            ? UIColor(red: 44 / 255, green: 44 / 255, blue: 46 / 255, alpha: 1)
            : UIColor(red: 252 / 255, green: 252 / 255, blue: 252 / 255, alpha: 1)

        panelContainerView.layer.borderColor = (isDark
            ? UIColor.white.withAlphaComponent(0.14)
            : UIColor.black.withAlphaComponent(0.10)).cgColor

        shadowContainerView.layer.shadowColor = UIColor.black.cgColor
        shadowContainerView.layer.shadowOpacity = isDark ? 0.45 : 0.16
        shadowContainerView.layer.shadowRadius = isDark ? 30 : 26
        shadowContainerView.layer.shadowOffset = CGSize(width: 0, height: isDark ? 14 : 10)
    }

    @objc private func handleBackdropTap() {
        contentController.dismissPanel(selecting: nil)
    }

    static func resolveFloatingPanelMode(_ mode: PresentationMode) -> Bool {
        switch mode {
        case .floatingPanel:
            return true
        case .sheet:
            return false
        case .automatic:
            #if targetEnvironment(macCatalyst)
                return true
            #else
                guard UIDevice.current.userInterfaceIdiom == .pad else {
                    return false
                }
                let activeScene = UIApplication.shared.connectedScenes
                    .compactMap { $0 as? UIWindowScene }
                    .first { $0.activationState == .foregroundActive }
                    ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
                if let sizeClass = activeScene?.traitCollection.horizontalSizeClass, sizeClass == .compact {
                    return false
                }
                return true
            #endif
        }
    }
}

extension ConversationSearchController: UIGestureRecognizerDelegate {
    func gestureRecognizer(_: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        let location = touch.location(in: panelContainerView)
        return !panelContainerView.bounds.contains(location)
    }
}

extension ConversationSearchController: UIAdaptivePresentationControllerDelegate {
    func presentationControllerDidDismiss(_: UIPresentationController) {
        contentController.notifyDismissedWithoutSelectionIfNeeded()
    }
}

extension ConversationSearchController {
    typealias SearchCallback = (Conversation.ID?) -> Void
}
