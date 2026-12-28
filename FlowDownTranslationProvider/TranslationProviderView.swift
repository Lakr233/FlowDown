import ChatClientKit
import Combine
import Foundation
import KWWKAI
import Storage
import SwiftUI
import UIKit

struct TranslationInputSyncState: Equatable, Sendable {
    private(set) var activeInputText: String
    private(set) var lastTriggeredInputText: String?

    init(initialRawInputText: String = "") {
        activeInputText = Self.normalize(initialRawInputText)
        lastTriggeredInputText = nil
    }

    @discardableResult
    mutating func sync(incomingRawText: String) -> String? {
        let normalized = Self.normalize(incomingRawText)
        if !normalized.isEmpty { activeInputText = normalized }
        guard !activeInputText.isEmpty, activeInputText != lastTriggeredInputText else { return nil }
        lastTriggeredInputText = activeInputText
        return activeInputText
    }

    static func normalize(_ raw: String) -> String {
        var candidate = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while candidate.contains("\n\n") { candidate = candidate.replacingOccurrences(of: "\n\n", with: "\n") }
        return candidate
    }
}

/// Minimal SwiftUI shell required by `TranslationUIProviderSelectedTextScene`.
@MainActor
struct TranslationProviderView: UIViewControllerRepresentable {
    let incomingInputText: String
    let models: [TranslationModelOption]
    let hasLockedSubscriptionCredentials: Bool
    let serviceFactory: TranslationProviderModel.ServiceFactory?
    let eventSourceFactory: (any EventSourceProducing)?
    let subscriptionTokens: (any SubscriptionTokenProviding)?
    let httpClient: (any HTTPClient)?
    let additionalPromptProvider: TranslationProviderModel.AdditionalPromptProvider?
    let structuredTranslationProvider: TranslationProviderModel.StructuredTranslationProvider?
    let defaults: UserDefaults
    let onFinish: () -> Void

    init(
        inputText: String, availableModels: [TranslationModelOption]? = nil, hasLockedSubscriptionCredentials: Bool? = nil,
        serviceFactory: TranslationProviderModel.ServiceFactory? = nil,
        eventSourceFactory: (any EventSourceProducing)? = nil, subscriptionTokens: (any SubscriptionTokenProviding)? = nil,
        httpClient: (any HTTPClient)? = nil, additionalPromptProvider: TranslationProviderModel.AdditionalPromptProvider? = nil,
        structuredTranslationProvider: TranslationProviderModel.StructuredTranslationProvider? = nil, defaults: UserDefaults = .standard, onFinish: @escaping () -> Void = {}
    ) {
        if let availableModels {
            models = availableModels
            self.hasLockedSubscriptionCredentials = hasLockedSubscriptionCredentials ?? false
        } else {
            let scan = scanTranslationModelsWithStatus()
            models = scan.options
            self.hasLockedSubscriptionCredentials = hasLockedSubscriptionCredentials ?? scan.hasLockedSubscriptionCredentials
        }
        (incomingInputText, self.serviceFactory, self.eventSourceFactory) = (inputText, serviceFactory, eventSourceFactory)
        (self.subscriptionTokens, self.httpClient) = (subscriptionTokens, httpClient)
        (self.additionalPromptProvider, self.structuredTranslationProvider, self.defaults, self.onFinish) = (additionalPromptProvider, structuredTranslationProvider, defaults, onFinish)
    }

    func makeUIViewController(context _: UIViewControllerRepresentableContext<Self>) -> TranslationProviderViewController {
        TranslationProviderViewController(
            inputText: incomingInputText, availableModels: models, hasLockedSubscriptionCredentials: hasLockedSubscriptionCredentials,
            serviceFactory: serviceFactory, eventSourceFactory: eventSourceFactory,
            subscriptionTokens: subscriptionTokens, httpClient: httpClient,
            additionalPromptProvider: additionalPromptProvider, structuredTranslationProvider: structuredTranslationProvider, defaults: defaults, onFinish: onFinish
        )
    }

    func updateUIViewController(_ uiViewController: TranslationProviderViewController, context _: UIViewControllerRepresentableContext<Self>) { uiViewController.updateIncomingInputText(incomingInputText) }
    static func extractInputText(from attributedText: AttributedString?) -> String { attributedText.map { NSAttributedString($0).string } ?? "" }
}

@MainActor
final class TranslationProviderViewController: UIViewController {
    static let selectedModelKey = "wiki.qaq.fd.tp.selectedModelIdentifier"
    static let selectedLanguageKey = "wiki.qaq.fd.tp.selectedLanguageHint"
    private static let accentColor: UIColor = .init(named: "AccentColor", in: Bundle(for: TranslationProviderViewController.self), compatibleWith: nil)
        ?? UIColor(named: "AccentColor") ?? UIColor(red: 65 / 255, green: 190 / 255, blue: 171 / 255, alpha: 1)

    let translationModel: TranslationProviderModel
    let models: [TranslationModelOption]
    let hasLockedSubscriptionCredentials: Bool
    let resultListView = TranslationResultListContainerView()
    let emptyStateLabel = UILabel(), errorLabel = UILabel(), captionLabel = UILabel()
    let dividerView = UIView()
    let modelMenuButton = UIButton(type: .system), languageMenuButton = UIButton(type: .system)
    let retryButton = UIButton(type: .system), copyButton = UIButton(type: .system)

    private let contentContainerView = UIView(), footerStackView = UIStackView(), buttonsRow = UIStackView()
    private var dividerHeightConstraint: NSLayoutConstraint?
    private let defaults: UserDefaults
    private let onFinish: () -> Void
    private var latestIncomingInputText: String, inputSync: TranslationInputSyncState
    private var selectedModelIdentifier: String, selectedLanguageHint: String
    private var currentErrorMessage: String?, hasScheduledBootReveal = false
    private var cancellables = Set<AnyCancellable>()

    var inputText: String { inputSync.activeInputText }
    private var isSelectedSubscriptionLocked: Bool {
        hasLockedSubscriptionCredentials
            && SubscriptionModels.isSubscriptionModel(selectedModelIdentifier)
            && !models.contains { $0.id.caseInsensitiveCompare(selectedModelIdentifier) == .orderedSame }
    }
    var selectedModel: TranslationModelOption? {
        if isSelectedSubscriptionLocked { return nil }
        return models.first { $0.id.caseInsensitiveCompare(selectedModelIdentifier) == .orderedSame } ?? models.first
    }
    var canTranslate: Bool { selectedModel != nil && !inputText.isEmpty }
    var targetLanguage: String { selectedLanguageHint.isEmpty ? Locale.current.identifier : selectedLanguageHint }

    init(
        inputText: String = "", availableModels: [TranslationModelOption]? = nil, hasLockedSubscriptionCredentials: Bool? = nil,
        serviceFactory: TranslationProviderModel.ServiceFactory? = nil,
        eventSourceFactory: (any EventSourceProducing)? = nil, subscriptionTokens: (any SubscriptionTokenProviding)? = nil,
        httpClient: (any HTTPClient)? = nil, additionalPromptProvider: TranslationProviderModel.AdditionalPromptProvider? = nil,
        structuredTranslationProvider: TranslationProviderModel.StructuredTranslationProvider? = nil, defaults: UserDefaults = .standard, onFinish: @escaping () -> Void = {}
    ) {
        if let availableModels {
            models = availableModels
            self.hasLockedSubscriptionCredentials = hasLockedSubscriptionCredentials ?? false
        } else {
            let scan = scanTranslationModelsWithStatus()
            models = scan.options
            self.hasLockedSubscriptionCredentials = hasLockedSubscriptionCredentials ?? scan.hasLockedSubscriptionCredentials
        }
        (latestIncomingInputText, inputSync, self.defaults, self.onFinish) = (inputText, .init(initialRawInputText: inputText), defaults, onFinish)
        (selectedModelIdentifier, selectedLanguageHint) = (defaults.string(forKey: Self.selectedModelKey) ?? "", defaults.string(forKey: Self.selectedLanguageKey) ?? "")
        translationModel = TranslationProviderModel(
            serviceFactory: serviceFactory, eventSourceFactory: eventSourceFactory,
            subscriptionTokens: subscriptionTokens, httpClient: httpClient,
            additionalPromptProvider: additionalPromptProvider, structuredTranslationProvider: structuredTranslationProvider
        )
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        buildHierarchy()
        translationModel.stateDidChange.sink { [weak self] in self?.pushListSnapshot() }.store(in: &cancellables)
        translationModel.errorState.$message.sink { [weak self] in self?.updateErrorBanner(message: $0, animated: self?.view.window != nil) }.store(in: &cancellables)
        _ = registerForTraitChanges([UITraitDisplayScale.self]) { (self: TranslationProviderViewController, _) in
            self.dividerHeightConstraint?.constant = 1 / max(1, self.traitCollection.displayScale)
        }
        contentContainerView.alpha = UIAccessibility.isReduceMotionEnabled ? 1 : 0
        syncAndTranslate(latestIncomingInputText)
        pushListSnapshot()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !hasScheduledBootReveal else { return }
        hasScheduledBootReveal = true
        if UIAccessibility.isReduceMotionEnabled { revealContent(animated: false) }
        else { DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.revealContent(animated: true) } }
    }

    func revealContent(animated: Bool) {
        guard contentContainerView.alpha < 1 else { return }
        if animated {
            UIView.animate(withDuration: 0.35, delay: 0, usingSpringWithDamping: 0.9, initialSpringVelocity: 0, options: [.allowUserInteraction, .beginFromCurrentState]) {
                self.contentContainerView.alpha = 1
            }
        } else { contentContainerView.alpha = 1 }
    }

    func updateIncomingInputText(_ rawText: String) {
        latestIncomingInputText = rawText
        if isViewLoaded { syncAndTranslate(rawText) }
    }

    func selectModel(_ model: TranslationModelOption) {
        selectedModelIdentifier = model.id
        defaults.set(model.id, forKey: Self.selectedModelKey)
        updateCaption(animated: true)
        updateChromeState(animated: true)
        translate()
    }

    func selectLanguage(_ language: CommonTranslationLanguage) {
        selectedLanguageHint = language.localizedDescription
        defaults.set(language.localizedDescription, forKey: Self.selectedLanguageKey)
        updateCaption(animated: true)
        translate()
    }

    func translate(inputText overrideInputText: String? = nil) {
        let resolvedInput = overrideInputText ?? inputText
        guard !resolvedInput.isEmpty, let model = selectedModel else { return }
        translationModel.translate(inputText: resolvedInput, model: model, language: targetLanguage)
    }

    func copyAndFinish() {
        let text = translationModel.copyableResult
        if !text.isEmpty { UIPasteboard.general.string = text }
        onFinish()
    }

    private func buildHierarchy() {
        [contentContainerView, resultListView, emptyStateLabel, dividerView, footerStackView].forEach { $0.translatesAutoresizingMaskIntoConstraints = false }
        [contentContainerView, dividerView, footerStackView].forEach(view.addSubview)
        [resultListView, emptyStateLabel].forEach(contentContainerView.addSubview)

        configureLabel(emptyStateLabel, style: .body, color: .secondaryLabel)
        configureLabel(errorLabel, style: .caption1, color: .systemRed)
        (errorLabel.isHidden, errorLabel.alpha) = (true, 0)
        configureLabel(captionLabel, style: .caption1, color: .label, alpha: 0.5, lines: 1)
        captionLabel.lineBreakMode = .byTruncatingTail

        dividerView.backgroundColor = .separator
        (footerStackView.axis, footerStackView.spacing) = (.vertical, 8)
        (buttonsRow.axis, buttonsRow.distribution, buttonsRow.spacing) = (.horizontal, .fillEqually, 8)
        [errorLabel, buttonsRow, captionLabel].forEach(footerStackView.addArrangedSubview)

        let primaryFill = UIColor { UIColor.label.resolvedColor(with: $0).withAlphaComponent(0.1) }
        let accentFill = UIColor { Self.accentColor.resolvedColor(with: $0).withAlphaComponent(0.2) }
        configureButton(modelMenuButton, symbol: "person", foreground: .label, background: primaryFill, id: "translation.modelMenuButton", menu: true)
        configureButton(languageMenuButton, symbol: "globe", foreground: .label, background: primaryFill, id: "translation.languageMenuButton", menu: true)
        configureButton(retryButton, symbol: "arrow.clockwise", foreground: .label, background: primaryFill, id: "translation.retryButton") { [weak self] in self?.translate() }
        configureButton(copyButton, symbol: "doc.on.doc.fill", foreground: Self.accentColor, background: accentFill, id: "translation.copyButton") { [weak self] in self?.copyAndFinish() }
        [modelMenuButton, languageMenuButton, retryButton, copyButton].forEach(buttonsRow.addArrangedSubview)

        let hairline = dividerView.heightAnchor.constraint(equalToConstant: 1 / max(1, traitCollection.displayScale))
        dividerHeightConstraint = hairline
        let safe = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            contentContainerView.topAnchor.constraint(equalTo: safe.topAnchor), contentContainerView.leadingAnchor.constraint(equalTo: view.leadingAnchor), contentContainerView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            resultListView.topAnchor.constraint(equalTo: contentContainerView.topAnchor), resultListView.leadingAnchor.constraint(equalTo: contentContainerView.leadingAnchor), resultListView.trailingAnchor.constraint(equalTo: contentContainerView.trailingAnchor), resultListView.bottomAnchor.constraint(equalTo: contentContainerView.bottomAnchor),
            emptyStateLabel.centerXAnchor.constraint(equalTo: contentContainerView.centerXAnchor), emptyStateLabel.centerYAnchor.constraint(equalTo: contentContainerView.centerYAnchor),
            emptyStateLabel.leadingAnchor.constraint(greaterThanOrEqualTo: contentContainerView.leadingAnchor, constant: 24), emptyStateLabel.trailingAnchor.constraint(lessThanOrEqualTo: contentContainerView.trailingAnchor, constant: -24),
            dividerView.topAnchor.constraint(equalTo: contentContainerView.bottomAnchor), dividerView.leadingAnchor.constraint(equalTo: view.leadingAnchor), dividerView.trailingAnchor.constraint(equalTo: view.trailingAnchor), hairline,
            footerStackView.topAnchor.constraint(equalTo: dividerView.bottomAnchor, constant: 10), footerStackView.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16), footerStackView.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16), footerStackView.bottomAnchor.constraint(equalTo: safe.bottomAnchor, constant: -12),
            buttonsRow.heightAnchor.constraint(equalToConstant: 44),
        ])

        attachMenus()
        updateCaption(animated: false)
        updateChromeState(animated: false)
    }

    private func configureLabel(_ label: UILabel, style: UIFont.TextStyle, color: UIColor, alpha: CGFloat = 1, lines: Int = 0) {
        (label.font, label.adjustsFontForContentSizeCategory, label.textColor, label.alpha, label.textAlignment, label.numberOfLines) = (.preferredFont(forTextStyle: style), true, color, alpha, .center, lines)
    }

    private func configureButton(_ button: UIButton, symbol: String, foreground: UIColor, background: UIColor, id: String, menu: Bool = false, action: (() -> Void)? = nil) {
        let baseFont = UIFont.systemFont(ofSize: 17, weight: .semibold)
        let symbolFont = baseFont.fontDescriptor.withDesign(.rounded).map { UIFont(descriptor: $0, size: 17) } ?? baseFont
        var config = UIButton.Configuration.plain()
        (config.image, config.preferredSymbolConfigurationForImage, config.baseForegroundColor, config.contentInsets) = (UIImage(systemName: symbol), .init(font: symbolFont), foreground, .zero)
        (config.background.cornerRadius, config.background.backgroundColor) = (12, background)
        (button.configuration, button.layer.cornerCurve, button.accessibilityIdentifier, button.showsMenuAsPrimaryAction, button.changesSelectionAsPrimaryAction) = (config, .continuous, id, menu, false)
        button.configurationUpdateHandler = { b in
            var updated = b.configuration ?? .plain()
            let fg = foreground.resolvedColor(with: b.traitCollection)
            updated.imageColorTransformer = UIConfigurationColorTransformer { _ in b.isHighlighted ? fg.withAlphaComponent(0.6) : fg }
            updated.background.backgroundColor = background.resolvedColor(with: b.traitCollection)
            b.configuration = updated
        }
        if let action { button.addAction(UIAction { _ in action() }, for: .primaryActionTriggered) }
    }

    private func pushListSnapshot() {
        guard canTranslate else { return }
        resultListView.scheduleUpdate(.init(
            revision: translationModel.translationRevision, isStructured: translationModel.activeModeIsStructured,
            isTranslating: translationModel.isTranslating, plainText: translationModel.translationPlainResult, segments: translationModel.translationSegmentedResult
        ))
    }

    private func syncAndTranslate(_ rawText: String) {
        if let matched = models.first(where: { $0.id.caseInsensitiveCompare(selectedModelIdentifier) == .orderedSame }) {
            if selectedModelIdentifier != matched.id {
                selectedModelIdentifier = matched.id
                defaults.set(matched.id, forKey: Self.selectedModelKey)
            }
        } else if !hasLockedSubscriptionCredentials {
            let fallback = models.first?.id ?? ""
            if selectedModelIdentifier != fallback {
                selectedModelIdentifier = fallback
                defaults.set(fallback, forKey: Self.selectedModelKey)
            }
        }
        let textToTranslate = inputSync.sync(incomingRawText: rawText)
        updateCaption(animated: false)
        updateChromeState(animated: view.window != nil)
        if let textToTranslate { translate(inputText: textToTranslate) }
    }

    private func attachMenus() {
        DeferredButtonMenuHost.attachUncached(to: modelMenuButton, showsMenuAsPrimaryAction: true) { [weak self] in
            self?.buildModelMenuElements() ?? []
        }
        DeferredButtonMenuHost.attachUncached(to: languageMenuButton, showsMenuAsPrimaryAction: true) { [weak self] in
            self?.buildLanguageMenuActions() ?? []
        }
    }

    func buildModelMenuElements() -> [UIMenuElement] {
        let currentID = selectedModel?.id
        func makeAction(_ model: TranslationModelOption) -> UIAction {
            let isSelected = currentID.map { $0.caseInsensitiveCompare(model.id) == .orderedSame } ?? false
            return UIAction(title: model.displayName, state: isSelected ? .on : .off) { [weak self] _ in
                self?.selectModel(model)
            }
        }

        var pccModels: [TranslationModelOption] = []
        var subscriptionGroupOrder: [String] = []
        var subscriptionGroups: [String: (title: String, items: [TranslationModelOption])] = [:]
        var cloudModels: [TranslationModelOption] = []

        for model in models {
            switch model {
            case .privateCloudCompute:
                pccModels.append(model)
            case let .subscription(sub):
                let key = sub.accountID.lowercased()
                if subscriptionGroups[key] == nil {
                    subscriptionGroupOrder.append(key)
                    subscriptionGroups[key] = (title: sub.hostLabel, items: [model])
                } else {
                    subscriptionGroups[key]?.items.append(model)
                }
            case .cloud:
                cloudModels.append(model)
            }
        }

        let hasSubscriptions = !subscriptionGroupOrder.isEmpty
        if !hasSubscriptions {
            return models.map(makeAction)
        }

        let totalGroupCount = (pccModels.isEmpty ? 0 : 1) + subscriptionGroupOrder.count + (cloudModels.isEmpty ? 0 : 1)
        var elements: [UIMenuElement] = []

        if !pccModels.isEmpty {
            elements.append(UIMenu(title: "", options: [.displayInline], children: pccModels.map(makeAction)))
        }
        for key in subscriptionGroupOrder {
            guard let group = subscriptionGroups[key], !group.items.isEmpty else { continue }
            let actions = group.items.map(makeAction)
            if actions.count >= 4, totalGroupCount > 1 {
                elements.append(UIMenu(title: group.title, children: actions))
            } else {
                elements.append(UIMenu(title: group.title, options: [.displayInline], children: actions))
            }
        }
        if !cloudModels.isEmpty {
            elements.append(UIMenu(title: String(localized: "Cloud Models"), options: [.displayInline], children: cloudModels.map(makeAction)))
        }
        return elements
    }

    func buildModelMenuActions() -> [UIAction] {
        let currentID = selectedModel?.id
        return models.map { model in
            let isSelected = currentID.map { $0.caseInsensitiveCompare(model.id) == .orderedSame } ?? false
            return UIAction(title: model.displayName, state: isSelected ? .on : .off) { [weak self] _ in
                self?.selectModel(model)
            }
        }
    }

    func buildLanguageMenuActions() -> [UIAction] {
        CommonTranslationLanguage.allCases.map { language in
            UIAction(title: language.title, state: selectedLanguageHint == language.localizedDescription ? .on : .off) { [weak self] _ in
                self?.selectLanguage(language)
            }
        }
    }

    private func captionModelDisplayText() -> String {
        guard let selected = selectedModel else { return "" }
        let hasDuplicateName = models.contains {
            $0.id.caseInsensitiveCompare(selected.id) != .orderedSame
                && $0.displayName.caseInsensitiveCompare(selected.displayName) == .orderedSame
        }
        guard hasDuplicateName else { return selected.displayName }
        switch selected {
        case let .subscription(sub):
            return "\(selected.displayName) (\(sub.hostLabel))"
        case .cloud:
            return "\(selected.displayName) (\(String(localized: "Cloud")))"
        case .privateCloudCompute:
            return selected.displayName
        }
    }

    private func updateCaption(animated: Bool) {
        let text = "\(captionModelDisplayText()) - \(targetLanguage)"
        guard captionLabel.text != text else { return }
        if animated, view.window != nil, !UIAccessibility.isReduceMotionEnabled {
            UIView.transition(with: captionLabel, duration: 0.18, options: [.transitionCrossDissolve, .allowUserInteraction]) { self.captionLabel.text = text }
        } else { captionLabel.text = text }
    }

    private func updateChromeState(animated: Bool) {
        let enabled = canTranslate
        let lockedFallback = !enabled && !inputText.isEmpty && (isSelectedSubscriptionLocked || (models.isEmpty && hasLockedSubscriptionCredentials))
        (resultListView.isHidden, emptyStateLabel.isHidden) = (!enabled, enabled)
        if !enabled {
            if inputText.isEmpty {
                emptyStateLabel.text = String(localized: "Please select text to translate")
            } else if lockedFallback {
                emptyStateLabel.text = SubscriptionError.deviceLocked.errorDescription
            } else if models.isEmpty {
                emptyStateLabel.text = String(localized: "No models available for translation. Add a model, sign in to a subscription, or enable Private Cloud Compute in FlowDown.")
            } else {
                emptyStateLabel.text = nil
            }
        }
        let allowModelSwitch = enabled || (lockedFallback && !models.isEmpty)
        modelMenuButton.isEnabled = allowModelSwitch
        languageMenuButton.isEnabled = enabled
        retryButton.isEnabled = enabled
        copyButton.isEnabled = enabled
        let apply = { (self.dividerView.alpha, self.buttonsRow.alpha) = (enabled ? 1 : 0, allowModelSwitch ? 1 : 0.25) }
        if animated, view.window != nil, !UIAccessibility.isReduceMotionEnabled {
            UIView.animate(withDuration: 0.2, delay: 0, options: [.allowUserInteraction, .beginFromCurrentState], animations: apply)
        } else { apply() }
    }

    private func updateErrorBanner(message: String?, animated: Bool) {
        let next = (message?.isEmpty == false) ? message : nil
        guard currentErrorMessage != next else { return }
        currentErrorMessage = next
        let shouldAnimate = animated && view.window != nil && !UIAccessibility.isReduceMotionEnabled
        if let next, !errorLabel.isHidden {
            if shouldAnimate {
                UIView.transition(with: errorLabel, duration: 0.18, options: [.transitionCrossDissolve, .allowUserInteraction]) { self.errorLabel.text = next }
            } else { errorLabel.text = next }
            return
        }
        if let next { (errorLabel.text, errorLabel.isHidden, errorLabel.alpha) = (next, false, shouldAnimate ? 0 : 1) }
        let apply = {
            (self.errorLabel.alpha, self.errorLabel.isHidden) = (next == nil ? 0 : 1, next == nil)
            if shouldAnimate { self.view.layoutIfNeeded() }
        }
        if shouldAnimate {
            UIView.animate(withDuration: 0.24, delay: 0, usingSpringWithDamping: 0.92, initialSpringVelocity: 0, options: [.allowUserInteraction, .beginFromCurrentState], animations: apply) { _ in
                if self.currentErrorMessage == nil { self.errorLabel.text = nil }
            }
        } else {
            apply()
            if next == nil { errorLabel.text = nil }
        }
    }
}
