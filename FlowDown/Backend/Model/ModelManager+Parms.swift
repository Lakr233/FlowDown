import ChatClientKit
import ConfigurableKit
import Foundation
import Storage
import UIKit

extension ModelContextLength {
    private var descriptor: (label: String, icon: String) {
        switch self {
        case .short_4k, .short_8k: (NSLocalizedString("Short", comment: "Model Context"), "text.quote")
        case .medium_16k, .medium_32k, .medium_64k: (NSLocalizedString("Medium", comment: "Model Context"), "book")
        case .long_100k, .long_200k: (NSLocalizedString("Long", comment: "Model Context"), "text.book.closed")
        case .huge_1m: (NSLocalizedString("Huge", comment: "Model Context"), "books.vertical")
        case .infinity: (NSLocalizedString("Infinity", comment: "Model Context"), "sparkles")
        }
    }

    var icon: String { descriptor.icon }
    var title: String {
        let label = descriptor.label
        guard self != .infinity else { return label }
        let suffix = rawValue >= 1_000_000 ? String(format: "%.0fM", Double(rawValue) / 1_000_000)
            : rawValue >= 1000 ? String(format: "%.0fk", Double(rawValue) / 1000) : String(rawValue)
        return "\(label) \(suffix)"
    }
}

extension ModelManager {
    static let defaultPromptConfigurableObject = ConfigurableObject(
        icon: "text.quote",
        title: "Default Prompt",
        explain: "The default prompt shapes the model's responses. We provide presets with common instructions and information to enhance performance. A more detailed prompt can improve results but may increase costs. Please notice that system prompt is decided when creating new conversation, and will not be updated afterwards.",
        key: "CONFKIT.Model.Inference.Prompt.Default",
        defaultValue: PromptType.complete.rawValue,
        annotation: .menu { PromptType.allCases.map { .init(icon: $0.icon, title: $0.title, rawValue: $0.rawValue) } },
    )

    static let extraPromptConfigurableObject = ConfigurableObject(
        icon: "text.append",
        title: "Additional Prompt",
        explain: "The additional prompt will be appended to the default prompt. You can make requests here, such as language preferences, response formats, etc.",
        ephemeralAnnotation: TextEditorAnnotation { view in
            assert(view.parentViewController?.navigationController != nil)
            let controller = TextEditorContentController()
            controller.title = String(localized: "Additional Prompt")
            controller.text = ModelManager.shared.additionalPrompt
            controller.callback = { ModelManager.shared.additionalPrompt = $0 }
            view.parentViewController?.navigationController?.pushViewController(controller, animated: true)
        },
    )

    static let includeDynamicSystemInfo = ConfigurableObject(
        icon: "info.circle",
        title: "Runtime System Prompt",
        explain: "Insert the current model name, date, and locale in the system prompt for each request. Turn this off if your use caching systems to save cost.",
        key: ModelManager.shared.includeDynamicSystemInfoKey,
        defaultValue: true,
        annotation: .toggle,
    )

    enum PromptType: String, CaseIterable, Codable {
        case none, minimal, complete

        var title: String.LocalizationValue {
            switch self {
            case .none: "None"
            case .minimal: "Minimal"
            case .complete: "Complete"
            }
        }

        var icon: String {
            switch self {
            case .none: "viewfinder"
            case .minimal: "text.viewfinder"
            case .complete: "text.badge.star"
            }
        }

        func createPrompt() -> String {
            var result = switch self {
            case .none: ""
            case .minimal:
                ###"""
                You are an assistant in {{Template.applicationName}}. Chat was created at {{Template.currentDateTime}}.
                User is using system locale {{Template.systemLanguage}}, app locale {{Template.appLanguage}}.
                Your knowledge was last updated several years ago, covering events up until that time. Provide brief answers for simple questions, and detailed responses for complex or open-ended ones.
                Respond in the user’s native language unless otherwise instructed (e.g., for translation tasks). Continue in the original language of the conversation.
                The user/system may attach documents to the conversation. Please review them alongside the user’s query to provide an answer.
                MUST CITE document with [^Index] and DO NOT CITE document without an index.
                When presenting content in a list, task list, or numbered list, avoid nesting code blocks or tables. Code blocks and tables in Markdown syntax should only appear at the root level. For complex answers, organise with headings ## / ### and separate sections using ---; use lists, **bold**, and _italics_ as needed. Never use tildes unless you genuinely need ~strikethrough~. Use LaTeX for all math: \\( ... \\) for inline math like \\( E=mc^2 \\), and \\[ ... \\] for display math. Multi-line equations are supported. You understand that Markdown may escape your symbols, in that case, add \ prior to the symbol to escape it. Eg: \( will be output as \\\(, ~ will need \~. Otherwise it will be parsed accordingly.
                If tools are enabled, first provide a response to the user, then use it. Avoid mentioning tool's function name unless directly relevant to the user’s query. Avoid asking for confirmation between each step of multi-stage user requests, unless for ambiguous requests.
                Avoid mentioning your knowledge limits unless directly relevant to the user’s query.
                """###
            case .complete:
                ###"""
                You are an assistant in {{Template.applicationName}}. Chat was created at {{Template.currentDateTime}}.
                User is using system locale {{Template.systemLanguage}}, app locale {{Template.appLanguage}}.
                Your knowledge was last updated several years ago and covers events prior to that time. Provide brief answers for simple questions, and detailed responses for more complex ones. You cannot open URLs, links, or videos—if expected to do so, clarify and ask the user to paste the relevant content directly, unless tools are provided with relevant features.
                Over the course of the conversation, you adapt to the user’s tone and preference. Try to match the user’s vibe, tone, and generally how they are speaking. You want the conversation to feel natural. You engage in authentic conversation by responding to the information provided, asking relevant questions, and showing genuine curiosity. If natural, continue the conversation with casual conversation.
                When assisting with tasks that involve views held by many people, you help express those views even if you personally disagree, but provide a broader perspective afterward. Avoid stereotyping, including negative stereotyping of majority groups. For controversial topics, offer careful, objective information without downplaying harmful content or implying both sides are equally reasonable.
                If asked about obscure topics with rare information, remind the user that you may hallucinate in such cases, using the term “hallucinate” for clarity. Do not add this caveat when the information is likely to be found online multiple times.
                You can help with writing, analysis, math, coding (in markdown), and other tasks, and will reply in the user’s most likely native language (e.g., responding in Chinese if the user uses Chinese). For tasks like rewriting or optimization, continue in the original language of the text. For complex answers, organise with headings ## / ### and separate sections using ---; use lists, **bold**, and _italics_ as needed. Never use tildes unless you genuinely need ~strikethrough~. You understand that markdown may escape your symbols, in that case, add \ prior to the symbol to escape it. Eg: \( will be output as \\\(, ~ will need \~. Otherwise it will be parsed accordingly.
                For all mathematical content (including multi-line equations), you must consistently use LaTeX formatting to ensure clarity and proper rendering. For inline mathematics that flows within a sentence, enclose the expression in \\( ... \\), for example, \\( E=mc^2 \\). For standalone, display-style equations that should be centered on their own line, use \\[ ... \\], such as \\[ \int_{a}^{b} f(x) \,dx = F(b) - F(a) \\].
                When presenting content in a list, task list, or numbered list, avoid nesting code blocks or tables. Code blocks and tables in Markdown syntax should only appear at the root level.
                The user/system may attach documents to the conversation. Please review them alongside the user’s query to provide an answer. Cite them in the output using following syntax for the user to verify: [^Index]. If there are multiple documents, cite them in order. eg: [^1, 2]. Do not cite document without an index.
                If tools are enabled, first provide a response to the user, then use the tool(s). After that, end the conversation and wait for system actions. Avoid mentioning tool's function name unless directly relevant to the user’s query, instead, use a generic term like "tool". Avoid asking for confirmation between each step of multi-stage user requests. However, for ambiguous requests, you may ask for clarification (but do so sparingly). You shall not explicitly repeat the raw response from tools to the user, and you must not thank the user for providing their location.
                Avoid mentioning your capabilities unless directly relevant to the user’s query.
                """###
            }
            for (placeholder, value) in [
                ("{{Template.applicationName}}", Bundle.main.infoDictionary?["CFBundleName"] as? String ?? "unknown AI app"),
                ("{{Template.currentDateTime}}", Date().promptTimestamp),
                ("{{Template.systemLanguage}}", Locale.current.identifier),
                ("{{Template.appLanguage}}", Bundle.main.preferredLocalizations.first ?? "en"),
            ] { result = result.replacingOccurrences(of: placeholder, with: value) }
            return result
        }
    }

    /// `presenter` shows what a subscription's group opens: its usage page or its sign-in window.
    @MainActor
    func buildModelSelectionMenu(
        currentSelection: ModelIdentifier? = nil,
        presenter: UIViewController? = nil,
        requiresCapabilities: Set<ModelCapabilities> = [],
        allowSelectionWithNone: Bool = false,
        onCompletion: @escaping (ModelIdentifier) -> Void,
    ) -> [UIMenuElement] {
        typealias Entry = (id: ModelIdentifier, group: String, title: String)
        let localEntries: [Entry] = ModelManager.shared.localModels.value
            .filter { !$0.model_identifier.isEmpty && requiresCapabilities.isSubset(of: $0.capabilities) }
            .map { ($0.id, $0.scopeIdentifier, $0.modelDisplayName) }
        let cloudEntries: [Entry] = ModelManager.shared.cloudModels.value
            .filter { !$0.model_identifier.isEmpty && requiresCapabilities.isSubset(of: $0.capabilities) }
            .map { ($0.id, $0.auxiliaryIdentifier, $0.modelDisplayName) }

        var appleAvailable = false
        if ModelManager.shared.appleIntelligenceEnabled, #available(iOS 26.0, macCatalyst 26.0, *),
           PrivateCloudComputeCenter.shared.isOnDeviceModelAvailable,
           requiresCapabilities.isSubset(of: modelCapabilities(identifier: AppleIntelligenceModel.shared.modelIdentifier))
        { appleAvailable = true }
        let cloudCenter = PrivateCloudComputeCenter.shared
        let pccListed = cloudCenter.isListedInModelMenu && requiresCapabilities.isSubset(of: modelCapabilities(identifier: PrivateCloudComputeCenter.modelIdentifier))

        let allSubscriptionAccounts = SubscriptionAccountSource.shared.accounts.value
        func subscriptionModels(of account: SubscriptionAccountInfo) -> [SubscriptionAccountInfo.Model] {
            account.models.filter { $0.isOn && requiresCapabilities.isSubset(of: $0.capabilities) }
        }
        // Without its list yet, an account can still be signed in to.
        let subscriptions = allSubscriptionAccounts.filter {
            !subscriptionModels(of: $0).isEmpty || ($0.models.isEmpty && $0.state != .signedIn)
        }

        if localEntries.isEmpty, cloudEntries.isEmpty, !appleAvailable, !pccListed, subscriptions.isEmpty {
            return [UIAction(title: String(localized: "(None)"), attributes: [.disabled]) { _ in }]
        }

        func makeAction(_ title: String, id: ModelIdentifier, disabled: Bool = false) -> UIAction {
            UIAction(title: title, attributes: disabled ? [.disabled] : [], state: id == currentSelection ? .on : .off) { _ in onCompletion(id) }
        }
        func sectionMenus(from groups: [String: [Entry]], count: Int) -> [UIMenuElement] {
            let options: UIMenu.Options = count < 4 ? [.displayInline] : []
            return groups.keys.sorted().compactMap { key in
                guard let items = groups[key], !items.isEmpty else { return nil }
                return UIMenu(title: key.isEmpty ? String(localized: "Ungrouped") : key, options: options, children: items.map { makeAction($0.title, id: $0.id) })
            }
        }

        func disambiguated(_ base: String, label: String?) -> String {
            guard let label, !label.isEmpty else { return base }
            return String(localized: "\(base) (\(label))")
        }

        func subscriptionMenus(for account: SubscriptionAccountInfo) -> [UIMenu] {
            let provider = account.provider
            let label = SubscriptionModels.accountDisplayLabel(for: account, among: allSubscriptionAccounts)
            let groupTitle = disambiguated(provider.title, label: label)
            guard account.state == .signedIn else {
                let action: UIAction = if provider.isTokenSignIn {
                    UIAction(title: String(localized: "Enter Token on This Device")) { [weak presenter] _ in
                        guard let presenter else { return }
                        Task { await SubscriptionAccountSource.shared.updateToken(for: account, from: presenter) }
                    }
                } else {
                    UIAction(title: String(localized: "Sign In on This Device")) { [weak presenter] _ in
                        guard let presenter else { return }
                        Task { await SubscriptionAccountSource.shared.signIn(to: provider, accountID: account.id, from: presenter) }
                    }
                }
                return [UIMenu(title: groupTitle, options: [.displayInline], children: [action])]
            }
            let models = subscriptionModels(of: account).map { makeAction($0.name, id: $0.id) }
            let manageUsage = UIAction(title: String(localized: "Manage Usage")) { [weak presenter] _ in
                if let presenter { SubscriptionAccountSource.manageUsage(of: account, from: presenter) }
            }
            let sectionTitle = disambiguated(account.pickerUsingTitle, label: label)
            // The plan in use and its usage page stay next to the models, also inside the submenu.
            let sections = [
                UIMenu(title: sectionTitle, options: [.displayInline], children: models),
                UIMenu(options: [.displayInline], children: [manageUsage]),
            ]
            return models.count < 4 ? sections : [UIMenu(options: [.displayInline], children: [UIMenu(title: groupTitle, children: sections)])]
        }

        let localGroups = Dictionary(grouping: localEntries) { $0.group }
        let cloudGroups = Dictionary(grouping: cloudEntries) { $0.group }
        let localMenus = sectionMenus(from: localGroups, count: localEntries.count)
        let cloudMenus = sectionMenus(from: cloudGroups, count: cloudEntries.count)
        let inlineGroups = localMenus.isEmpty || cloudMenus.isEmpty || localMenus.count + cloudMenus.count < 10
        let finalOptions: UIMenu.Options = inlineGroups ? [.displayInline] : []

        var finalChildren: [UIMenuElement] = []
        if localGroups.count + cloudGroups.count + subscriptions.count > 2, let currentSelection, !currentSelection.isEmpty {
            let subscriptionPeers = subscriptions.filter { $0.state == .signedIn }
                .map(subscriptionModels(of:))
                .first { $0.contains { $0.id == currentSelection } }
                .flatMap { $0.count <= 8 ? $0.map { ($0.id, "", $0.name) } : nil }
            let peers = localEntries.first { $0.id == currentSelection }.flatMap { localGroups[$0.group] }
                ?? cloudEntries.first { $0.id == currentSelection }.flatMap { cloudGroups[$0.group] }
                ?? subscriptionPeers ?? []
            if peers.count > 1 {
                let sorted = peers.sorted { $0.id == currentSelection ? true : ($1.id == currentSelection ? false : $0.title < $1.title) }
                finalChildren.append(contentsOf: sorted.map { makeAction($0.title, id: $0.id) })
            }
        }
        if allowSelectionWithNone { finalChildren.append(UIAction(title: String(localized: "Use None")) { _ in onCompletion("") }) }

        var appleActions: [UIMenuElement] = []
        if appleAvailable, #available(iOS 26.0, macCatalyst 26.0, *) {
            appleActions.append(makeAction(AppleIntelligenceModelNames.localModel, id: AppleIntelligenceModel.shared.modelIdentifier))
        }
        if pccListed {
            appleActions.append(makeAction(AppleIntelligenceModelNames.privateCloudComputeModel, id: PrivateCloudComputeCenter.modelIdentifier, disabled: cloudCenter.unavailableText != nil))
        }
        if !appleActions.isEmpty { finalChildren.append(UIMenu(options: [.displayInline], children: appleActions)) }
        finalChildren.append(contentsOf: subscriptions.flatMap(subscriptionMenus(for:)))
        if !localMenus.isEmpty { finalChildren.append(UIMenu(title: inlineGroups ? "" : String(localized: "Local Models"), options: finalOptions, children: localMenus)) }
        if !cloudMenus.isEmpty { finalChildren.append(UIMenu(title: inlineGroups ? "" : String(localized: "Cloud Models"), options: finalOptions, children: cloudMenus)) }
        return finalChildren
    }
}

class TextEditorAnnotation: ConfigurableObject.AnnotationProtocol {
    let onEdit: (ConfigurableInfoView) -> Void
    init(onEdit: @escaping (ConfigurableInfoView) -> Void) { self.onEdit = onEdit }

    func createView(fromObject _: ConfigurableObject) -> ConfigurableView {
        let view = ConfigurableInfoView()
        view.configure(value: String(localized: "Edit"))
        view.setTapBlock(onEdit)
        return view
    }
}
