#if !targetEnvironment(macCatalyst)
import UIKit

/// Shared base `UIInputViewController` implementation for `FlowDownKeyboard` so unit tests in
/// `FlowDownUnitTests` can directly mount and verify self-sizing, constant height (`272 pt` / `216 pt`),
/// and safe weak proxy behavior without altering extension linkage.
@MainActor
class FlowDownKeyboardInputViewController: UIInputViewController {
    private(set) var keyboardView: FlowDownKeyboardView!
    private(set) var coordinator: FlowDownKeyboardCoordinator!

    override func viewDidLoad() {
        super.viewDidLoad()
        configureSelfSizingInputView()

        let isCompact = traitCollection.verticalSizeClass == .compact
        keyboardView = FlowDownKeyboardView(isCompactHeight: isCompact)
        keyboardView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(keyboardView)

        NSLayoutConstraint.activate([
            keyboardView.topAnchor.constraint(equalTo: view.topAnchor),
            keyboardView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            keyboardView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            keyboardView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])

        let proxyAdapter = UITextDocumentProxyAdapter { [weak self] in
            self?.textDocumentProxy
        }

        coordinator = FlowDownKeyboardCoordinator(
            keyboardView: keyboardView,
            textProxy: proxyAdapter,
            hasFullAccessProvider: { [weak self] in self?.hasFullAccess ?? false },
            needsInputModeSwitchKeyProvider: { [weak self] in self?.needsInputModeSwitchKey ?? false },
            openURLHandler: { [weak self] url in self?.openContainingAppURL(url) },
            advanceInputModeHandler: { [weak self] in self?.advanceToNextInputMode() },
        )
        coordinator.attachAndRefresh()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        configureSelfSizingInputView()
        keyboardView?.updateCompactHeight(traitCollection.verticalSizeClass == .compact)
        coordinator?.refreshEnvironment()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        coordinator?.handleWillDisappear()
    }

    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        configureSelfSizingInputView()
        keyboardView?.updateCompactHeight(traitCollection.verticalSizeClass == .compact)
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if traitCollection.verticalSizeClass != previousTraitCollection?.verticalSizeClass {
            keyboardView?.updateCompactHeight(traitCollection.verticalSizeClass == .compact)
        }
    }

    override func textWillChange(_ textInput: (any UITextInput)?) {
        super.textWillChange(textInput)
        coordinator?.syncDocumentState()
    }

    override func textDidChange(_ textInput: (any UITextInput)?) {
        super.textDidChange(textInput)
        coordinator?.handleTextDidChange()
    }

    private func configureSelfSizingInputView() {
        if inputView?.allowsSelfSizing != true {
            inputView?.allowsSelfSizing = true
        }
        if let rootInputView = view as? UIInputView, !rootInputView.allowsSelfSizing {
            rootInputView.allowsSelfSizing = true
        }
    }

    /// Invoked strictly on explicit user button taps (Settings icon, Open Settings CTA, Record in FlowDown CTA).
    /// Walks the UIResponder chain to call `UIApplication.open(_:options:completionHandler:)` using public API only.
    private func openContainingAppURL(_ url: URL) {
        var responder: UIResponder? = self
        while let current = responder {
            if let application = current as? UIApplication {
                application.open(url, options: [:], completionHandler: nil)
                return
            }
            responder = current.next
        }
        extensionContext?.open(url, completionHandler: nil)
    }
}
#endif
