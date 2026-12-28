import Storage
import UIKit

/// Where a `flowdown://` URL came from.
enum FlowDownURLSource: Equatable {
    /// Handed over by the system (another app, Safari, Shortcuts) through the scene.
    case external
    /// Tapped inside the app, such as a link in a rendered reply; such links may only open an existing conversation or Settings.
    case inApp
}

enum FlowDownURLAction: Equatable {
    enum SettingsRoute: Equatable, Sendable {
        case root
        case general
        case inference
        case models
        case addCloudModel
        case downloadLocalModel
        case tools
        case extensions
        case keyboard
        case dataControl
        case permission
        case support
    }

    case openConversation(ConversationLink.Target)
    case openSettings(SettingsRoute)
    case newConversation(text: String, sendsImmediately: Bool)
    case keyboardRecord
    /// A `flowdown://` link tapped inside the app that would do more than open a conversation or Settings; it is ignored.
    case refused
}

@MainActor
enum FlowDownURLRouting {
    /// Decides what a `flowdown://` URL does, or returns nil when another handler (model exchange) or nobody owns it.
    /// Links tapped inside the app come from replies and tools, so they may only open an existing conversation or Settings;
    /// creating conversations and sending stay with URLs the system hands over.
    static func action(for url: URL, source: FlowDownURLSource) -> FlowDownURLAction? {
        guard url.scheme?.lowercased() == ConversationLink.scheme else { return nil }
        if let target = ConversationLink.target(from: url) { return .openConversation(target) }
        if let route = settingsRoute(from: url) { return .openSettings(route) }
        guard source == .external else { return .refused }
        if isKeyboardRecordURL(url) { return .keyboardRecord }
        guard url.host()?.lowercased() == "new", let message = SceneDelegate.newConversationMessage(from: url) else { return nil }
        return .newConversation(text: message, sendsImmediately: !message.isEmpty)
    }

    static func isKeyboardRecordURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == ConversationLink.scheme,
              url.host()?.lowercased() == "keyboard"
        else { return false }
        let segments = url.pathComponents
            .filter { $0 != "/" }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        return segments == ["record"]
    }

    static func settingsRoute(from url: URL) -> FlowDownURLAction.SettingsRoute? {
        guard url.scheme?.lowercased() == ConversationLink.scheme,
              url.host()?.lowercased() == "settings"
        else { return nil }
        let segments = url.pathComponents
            .filter { $0 != "/" }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        switch segments {
        case []: return .root
        case ["general"]: return .general
        case ["inference"]: return .inference
        case ["models"], ["model"]: return .models
        case ["models", "cloud"], ["model", "cloud"], ["models", "add-cloud"], ["model", "add-cloud"]: return .addCloudModel
        case ["models", "local"], ["model", "local"], ["models", "download-local"], ["model", "download-local"]: return .downloadLocalModel
        case ["tools"]: return .tools
        case ["extensions"]: return .extensions
        case ["keyboard"], ["extensions", "keyboard"], ["general", "keyboard"]: return .keyboard
        case ["data"], ["data-control"]: return .dataControl
        case ["permission"], ["permissions"]: return .permission
        case ["support"]: return .support
        default: return .root
        }
    }
}

/// Opens conversation and Settings links, and turns away in-app links that would do anything else.
@MainActor
enum FlowDownLinkRouter {
    /// Handles a link tapped inside the app; returns false when the caller should keep its usual handling.
    /// - Parameter sheet: a sheet to close first when the link opens a conversation underneath it.
    @discardableResult
    static func openInApp(_ url: URL, referencingView: UIView?, dismissingOnOpen sheet: UIViewController? = nil) -> Bool {
        switch FlowDownURLRouting.action(for: url, source: .inApp) {
        case let .openConversation(target):
            if let sheet, sheet.presentingViewController != nil, conversationExists(target.conversationID) {
                let window = referencingView?.window
                sheet.dismiss(animated: true) { open(target, referencingView: window) }
            } else {
                open(target, referencingView: referencingView)
            }
            return true
        case let .openSettings(route):
            openSettings(route, referencingView: referencingView, dismissingOnOpen: sheet)
            return true
        case .newConversation, .keyboardRecord, .refused:
            Logger.ui.infoFile("ignored in-app flowdown link that does not open a conversation or settings")
            Indicator.present(title: "Link Not Supported", preset: .error, referencingView: referencingView)
            return true
        case nil:
            return false
        }
    }

    static var isBlockedByUpgradeOrRecovery: Bool {
        RecoveryMode.isActivated
            || DataAreaMigrationCoordinator.shared.isAwaitingFirstUpgradeConfirmation
            || DataAreaMigrationCoordinator.shared.launchDecision.value == .intro
            || ICloudResetRun.holdsWhatIsHere
            || MigrationFlow.presentedEntry != nil
    }

    static func existingSettingController(from controller: UIViewController) -> SettingController? {
        var ancestor: UIViewController? = controller
        while let current = ancestor {
            if let settings = current as? SettingController { return settings }
            ancestor = current.parent
        }
        var root = controller
        while let presenting = root.presentingViewController { root = presenting }
        var presented: UIViewController? = root
        while let current = presented {
            if let settings = current as? SettingController { return settings }
            presented = current.presentedViewController
        }
        return nil
    }

    static func openSettings(
        _ route: FlowDownURLAction.SettingsRoute,
        from presenter: UIViewController? = nil,
        referencingView: UIView? = nil,
        dismissingOnOpen sheet: UIViewController? = nil,
        animated: Bool = true,
    ) {
        guard !isBlockedByUpgradeOrRecovery else {
            Logger.ui.infoFile("ignored settings link while upgrade confirmation or recovery is active")
            return
        }
        let anchor = presenter
            ?? sheet
            ?? referencingView?.parentViewController
            ?? referencingView?.window?.rootViewController
            ?? (referencingView as? UIWindow)?.rootViewController
            ?? activeRootViewController()
        guard let anchor else {
            Logger.ui.infoFile("unable to locate presenter for settings link")
            return
        }

        let entryPage = route.entryPage

        if let existing = existingSettingController(from: anchor) {
            if existing.presentedViewController != nil {
                existing.dismiss(animated: animated) {
                    existing.navigate(to: entryPage, animated: animated)
                }
            } else if existing.settingsNavigationController !== existing,
                      existing.settingsNavigationController.presentedViewController != nil
            {
                existing.settingsNavigationController.dismiss(animated: animated) {
                    existing.navigate(to: entryPage, animated: animated)
                }
            } else {
                existing.navigate(to: entryPage, animated: animated)
            }
            return
        }

        var rootPresenter = anchor
        while let presenting = rootPresenter.presentingViewController { rootPresenter = presenting }

        let presentSettings: @MainActor () -> Void = {
            guard !isBlockedByUpgradeOrRecovery else { return }
            if let existing = existingSettingController(from: rootPresenter) {
                existing.navigate(to: entryPage, animated: animated)
                return
            }
            rootPresenter.view.window?.firstResponder()?.resignFirstResponder()
            let setting = SettingController(entryPage: entryPage)
            rootPresenter.present(setting, animated: animated)
        }

        if rootPresenter.presentedViewController != nil {
            rootPresenter.dismiss(animated: animated) {
                presentSettings()
            }
        } else {
            presentSettings()
        }
    }

    private static func activeRootViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let orderedScenes = scenes.filter { $0.activationState == .foregroundActive }
            + scenes.filter { $0.activationState != .foregroundActive }
        for scene in orderedScenes {
            if let root = scene.keyWindow?.rootViewController
                ?? scene.windows.first(where: \.isKeyWindow)?.rootViewController
                ?? scene.windows.first?.rootViewController
            {
                return root
            }
        }
        return nil
    }

    static func conversationExists(_ conversationID: Conversation.ID) -> Bool {
        AppEnvironment.isBootstrapped && ConversationManager.shared.conversationExists(conversationID)
    }

    static func open(_ target: ConversationLink.Target, referencingView: UIView?) {
        var conversationID = target.conversationID
        // The 6.0 path in a data area (step 3, commit 3.5): a link that comes while the launch lists the conversation
        // files waits for them, rather than not finding a conversation that has no row.
        if AppEnvironment.isBootstrapped, ConversationManager.shared.isListingConversationFiles {
            Logger.ui.infoFile("conversation link waits for the conversation files to be listed: \(conversationID)")
            return ConversationManager.shared.whenConversationFilesListed { open(target, referencingView: referencingView) }
        }
        guard conversationExists(conversationID) else {
            Logger.ui.infoFile("conversation link target is unavailable: \(conversationID)")
            Indicator.present(title: "Conversation Not Found", message: "It may have been deleted.", preset: .error, referencingView: referencingView)
            return
        }
        // A link from 5.x has the id in capitals. The conversation opens under the one it has here, in the session it may have.
        conversationID = ConversationManager.shared.conversation(identifier: conversationID)?.id ?? conversationID
        if target.messageID != nil, let engine = ConversationSessionManager.shared.session(for: conversationID).engine, engine.isOpening {
            // Its file opens off the main thread: the message is looked for once it is open.
            Logger.ui.infoFile("message link waits for the conversation's file to open: \(conversationID)")
            Task { @MainActor in
                await engine.waitUntilOpen()
                open(target, referencingView: referencingView)
            }
            return
        }
        var focusedMessage: Message.ID?
        if let messageID = target.messageID {
            let session = ConversationSessionManager.shared.session(for: conversationID)
            if let engine = session.engine, let openError = engine.openError {
                if engine.isWaitingForDownload {
                    Logger.ui.infoFile("message link target is still downloading: \(messageID) in \(conversationID)")
                    Indicator.present(
                        title: "Downloading Conversation",
                        message: "This conversation is downloading from iCloud. Please try again shortly.",
                        preset: .error,
                        referencingView: referencingView,
                    )
                } else {
                    Logger.ui.infoFile("message link target cannot be opened: \(messageID) in \(conversationID): \(openError.logCode)")
                    Indicator.present(
                        title: "Unable to Open Conversation",
                        message: "This conversation's file cannot be opened: \(String(describing: openError))",
                        preset: .error,
                        referencingView: referencingView,
                    )
                }
            } else if session.messages.contains(where: { $0.objectId == messageID }) {
                focusedMessage = messageID
            } else {
                Logger.ui.infoFile("message link target is unavailable: \(messageID) in \(conversationID)")
                Indicator.present(title: "Message Not Found", message: "It may have been deleted.", preset: .error, referencingView: referencingView)
            }
        }
        Logger.ui.infoFile("opening conversation from link: \(conversationID)")
        pendingFocus = focusedMessage.map { PendingFocus(conversationID: conversationID, messageID: $0) }
        ChatSelection.shared.select(conversationID, options: [.collapseSidebar])
    }

    /// The message a conversation link asked to show, held until the chat view switches to that conversation.
    private static var pendingFocus: PendingFocus?

    struct PendingFocus: Equatable {
        let conversationID: Conversation.ID
        let messageID: Message.ID
    }

    /// Called whenever the chat view shows a conversation; returns the message to scroll to, if a link asked for one there.
    static func takePendingFocus(for conversationID: Conversation.ID) -> Message.ID? {
        let resolved = resolve(pendingFocus, shown: conversationID, latestSelection: ChatSelection.shared.latestSelection.identifier)
        pendingFocus = resolved.remaining
        return resolved.message
    }

    /// Showing the linked conversation uses up the pending message. Showing any other conversation drops it,
    /// unless the link's own switch is still on its way, so opening that conversation later by hand does not jump.
    nonisolated static func resolve(
        _ pending: PendingFocus?, shown conversationID: Conversation.ID, latestSelection: Conversation.ID?,
    ) -> (message: Message.ID?, remaining: PendingFocus?) {
        guard let pending else { return (nil, nil) }
        if pending.conversationID == conversationID { return (pending.messageID, nil) }
        return (nil, latestSelection == pending.conversationID ? pending : nil)
    }
}

extension FlowDownURLSource {
    /// A URL the app handed to the system itself counts as in-app, so a link from a reply can never come back in as external.
    init(sourceApplication: String?, ownBundleIdentifier: String? = Bundle.main.bundleIdentifier) {
        self = sourceApplication != nil && sourceApplication == ownBundleIdentifier ? .inApp : .external
    }
}
