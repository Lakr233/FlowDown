import Combine
import FlowDownModelExchange
import Storage
import UIKit

@objc(SceneDelegate)
class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    var cancellables = Set<AnyCancellable>()
    lazy var mainController = MainController()
    private static var lookedInInbox = false
    #if !targetEnvironment(macCatalyst)
        private var isPresentingKeyboardFallbackRecorder = false
    #endif

    func scene(_ scene: UIScene, willConnectTo _: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let windowScene = scene as? UIWindowScene else { return }
        #if targetEnvironment(macCatalyst)
            windowScene.titlebar?.titleVisibility = .hidden
            windowScene.titlebar?.toolbar = nil
            windowScene.sizeRestrictions?.minimumSize = CGSize(width: 650, height: 650)
        #endif
        let window = UIWindow(windowScene: windowScene)
        defer {
            window.makeKeyAndVisible()
            self.window = window
        }
        guard !RecoveryMode.isActivated else {
            window.rootViewController = RecoveryModeViewController()
            return
        }
        window.rootViewController = mainController
        ModelExchangeCoordinator.shared.registerPresenter(mainController)
        UIUserInterfaceStyle.reapplyConfiguredStyle()
        #if targetEnvironment(macCatalyst)
            confirmClosureWhileConversationsRun(in: windowScene)
        #endif
        for urlContext in connectionOptions.urlContexts { handleIncomingURL(urlContext.url, sourceApplication: urlContext.options.sourceApplication) }
        mainController.showLeftoverPackages(opening: connectionOptions.urlContexts.map(\.url))
        guard !Self.lookedInInbox else { return }
        Self.lookedInInbox = true
        // Behind the files this launch opens.
        importConversationsLeftInInbox()
    }

    func scene(_: UIScene, openURLContexts contexts: Set<UIOpenURLContext>) {
        if !RecoveryMode.isActivated { for urlContext in contexts { handleIncomingURL(urlContext.url, sourceApplication: urlContext.options.sourceApplication) } }
    }

    func sceneWillEnterForeground(_: UIScene) {
        if !RecoveryMode.isActivated {
            UIUserInterfaceStyle.reapplyConfiguredStyle()
            BackgroundSyncCoordinator.shared.handleWillEnterForeground()
            FilesRequestRunner.shared.wake()
        }
    }

    func sceneDidBecomeActive(_: UIScene) {
        #if canImport(ActivityKit) && os(iOS) && !targetEnvironment(macCatalyst)
            if !RecoveryMode.isActivated { LiveActivityService.shared.appDidEnterForeground() }
        #endif
    }

    func sceneWillResignActive(_: UIScene) {
        #if canImport(ActivityKit) && os(iOS) && !targetEnvironment(macCatalyst)
            if !RecoveryMode.isActivated { LiveActivityService.shared.appWillEnterBackground() }
        #endif
    }

    func sceneDidEnterBackground(_: UIScene) {
        if !RecoveryMode.isActivated {
            BackgroundSyncCoordinator.shared.handleDidEnterBackground()
        }
    }

    func sceneDidDisconnect(_: UIScene) {
        if !RecoveryMode.isActivated { MigrationFlow.windowClosed(of: mainController) }
        #if targetEnvironment(macCatalyst)
            guard !RecoveryMode.isActivated else { return }
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(200))
                if UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).isEmpty { saveDraftsThenExit { exit(0) } }
            }
        #endif
    }
}

#if targetEnvironment(macCatalyst)
    private extension SceneDelegate {
        func confirmClosureWhileConversationsRun(in windowScene: UIWindowScene) {
            #if compiler(>=6.4)
                guard #available(iOS 27.0, macCatalyst 27.0, *) else { return }
                ConversationSessionManager.shared.executingSessionsPublisher
                    .map { !$0.isEmpty }.removeDuplicates().receive(on: DispatchQueue.main)
                    .sink { [weak windowScene] isExecuting in
                        windowScene?.closureConfirmation = isExecuting ? UISceneClosureConfirmation(
                            title: String(localized: "Exit"),
                            message: String(localized: "Exiting now will interrupt the running conversation."),
                            actions: [],
                        ) : nil
                    }
                    .store(in: &cancellables)
            #endif
        }
    }
#endif

private extension SceneDelegate {
    func handleIncomingURL(_ url: URL, sourceApplication: String?) {
        if url.scheme?.lowercased() == ConversationLink.scheme { return handleFlowDownURL(url, sourceApplication: sourceApplication) }
        guard url.scheme?.lowercased() == "file" else { return }
        switch url.pathExtension.lowercased() {
        case "fdmodel", "plist": importModel(from: url)
        case LocalModel.packageExtension: mainController.importOpenedPackage(from: url)
        case "fdtemplate": importTemplate(from: url)
        case "fdmcp": importMCPServer(from: url)
        case "fdconv": importConversation(from: url)
        default: break
        }
    }

    func withSecurityScopedURL<T>(_ url: URL, _ work: () throws -> T) rethrows -> T {
        _ = url.startAccessingSecurityScopedResource()
        defer { url.stopAccessingSecurityScopedResource() }
        try? FileManager.default.startDownloadingUbiquitousItem(at: url)
        return try work()
    }

    func importModel(from url: URL) {
        do {
            let model = try withSecurityScopedURL(url) { try ModelManager.shared.importCloudModel(at: url) }
            mainController.queueBootMessage(text: "Successfully imported model \(model.auxiliaryIdentifier)")
        } catch {
            mainController.queueBootMessage(text: "Failed to import model: \(error.localizedDescription)")
        }
    }

    func importFileData(from url: URL, kind: String, onFailure: @escaping @MainActor (Error) -> Void, handle: @escaping @MainActor (Data) throws -> Void) {
        let fail: @MainActor (Error) -> Void = { error in
            Logger.app.errorFile("failed to import \(kind): \(error.logCode)")
            onFailure(error)
        }
        do {
            let data = try withSecurityScopedURL(url) { try Data(contentsOf: url) }
            Task { @MainActor in
                do { try handle(data) } catch { fail(error) }
            }
        } catch { fail(error) }
    }

    func importTemplate(from url: URL) {
        importFileData(from: url, kind: "template", onFailure: {
            self.mainController.queueBootMessage(text: "Failed to import template: \($0.localizedDescription)")
        }) { data in
            let template = try ChatTemplateManager.shared.importTemplate(from: data)
            self.mainController.queueBootMessage(text: "Successfully imported \(template.name)")
        }
    }

    func importMCPServer(from url: URL) {
        importFileData(from: url, kind: "MCP server", onFailure: {
            self.mainController.queueBootMessage(text: "Failed to import MCP server: \($0.localizedDescription)")
        }) { data in
            let server = try MCPService.shared.importServer(from: data)
            let serverName = URL(string: server.endpoint)?.host ?? (server.name.isEmpty ? String(localized: "MCP Server") : server.name)
            self.mainController.queueBootMessage(text: "Successfully imported MCP server \(serverName)")
        }
    }

    func handleFlowDownURL(_ url: URL, sourceApplication: String?) {
        // OAuth redirects belong to ASWebAuthenticationSession; never read or log stray callbacks.
        guard url.host()?.lowercased() != MCPOAuthManager.callbackHost else { return }
        Logger.app.infoFile("handling incoming message from: \(sourceApplication ?? "unknown")")
        let source = FlowDownURLSource(sourceApplication: sourceApplication)
        #if DEBUG
            if DebugExternalPackageOps.handleIfEnabled(url, source: source) { return }
            #if !targetEnvironment(macCatalyst)
                if DebugKeyboardShowcase.handleIfEnabled(url, source: source, presenter: mainController) { return }
            #endif
        #endif
        let action = FlowDownURLRouting.action(for: url, source: source)
        switch action {
        case let .openConversation(target):
            // Runs after scene connection finishes so a cold launch has a window for the not-found notice.
            Task { @MainActor [weak self] in FlowDownLinkRouter.open(target, referencingView: self?.window) }
            return
        case let .openSettings(route):
            // Runs after scene connection finishes so mainController has a window and launch checks can resolve.
            Task { @MainActor [weak self] in await self?.openSettingsWhenReady(route) }
            return
        case .keyboardRecord:
            #if !targetEnvironment(macCatalyst)
                Task { @MainActor [weak self] in await self?.presentKeyboardFallbackRecorderWhenReady() }
            #endif
            return
        case .refused:
            // The app handed this link to the system itself, so it came from a reply or a tool and may only open a conversation or Settings.
            Logger.app.infoFile("ignored a flowdown link the app opened itself")
            return
        case .newConversation, nil:
            break
        }
        if let handled = ModelExchangeAPI.resolveInputScheme(url) {
            if !handled { mainController.queueBootMessage(text: "Model exchange request failed validation") }
            return
        }
        guard case let .newConversation(message, sendsImmediately) = action else { return }
        mainController.queueNewConversation(text: message, shouldSend: sendsImmediately)
    }

    func openSettingsWhenReady(_ route: FlowDownURLAction.SettingsRoute) async {
        guard !RecoveryMode.isActivated else { return }
        let isRunningTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        for _ in 0 ..< 50 {
            let hasWindow = mainController.viewIfLoaded?.window != nil
            let migrationResolved = isRunningTests || DataAreaMigrationCoordinator.shared.launchDecision.value != .pending
            if hasWindow, migrationResolved { break }
            try? await Task.sleep(for: .milliseconds(20))
        }
        guard mainController.viewIfLoaded?.window != nil else { return }
        FlowDownLinkRouter.openSettings(route, from: mainController)
    }

    #if !targetEnvironment(macCatalyst)
        private func hasPresentedKeyboardFallbackRecorder() -> Bool {
            var current: UIViewController? = mainController
            while let controller = current {
                if !controller.isBeingDismissed {
                    if controller is KeyboardFallbackRecordController {
                        return true
                    }
                    if let nav = controller as? UINavigationController,
                       nav.viewControllers.contains(where: { $0 is KeyboardFallbackRecordController })
                    {
                        return true
                    }
                }
                current = controller.presentedViewController
            }
            return false
        }

        func presentKeyboardFallbackRecorderWhenReady() async {
            guard !RecoveryMode.isActivated else { return }
            guard !isPresentingKeyboardFallbackRecorder, !hasPresentedKeyboardFallbackRecorder() else { return }
            isPresentingKeyboardFallbackRecorder = true
            defer { isPresentingKeyboardFallbackRecorder = false }
            let isRunningTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            for _ in 0 ..< 50 {
                let hasWindow = mainController.viewIfLoaded?.window != nil
                let migrationResolved = isRunningTests || DataAreaMigrationCoordinator.shared.launchDecision.value != .pending
                if hasWindow, migrationResolved { break }
                try? await Task.sleep(for: .milliseconds(20))
            }
            guard mainController.viewIfLoaded?.window != nil else { return }
            guard !FlowDownLinkRouter.isBlockedByUpgradeOrRecovery else { return }
            guard !hasPresentedKeyboardFallbackRecorder() else { return }
            let recorder = KeyboardFallbackRecordController()
            recorder.modalPresentationStyle = .pageSheet
            _ = mainController.presentOnTop(recorder, animated: true)
        }
    #endif
}

extension SceneDelegate {
    @discardableResult
    func importConversation(from url: URL, visibleFolder: URL? = ModelManager.visibleFolder) -> Task<Void, Never> {
        Task { @MainActor in
            do {
                let id = try await ConversationManager.shared.openConversationFile(at: url, visibleFolder: visibleFolder)
                FlowDownLinkRouter.open(ConversationLink.Target(conversationID: id), referencingView: window)
            } catch is CancellationError {
                // Everything was erased meanwhile.
            } catch let error as ConversationFileKeptError {
                mainController.queueBootMessage(text: "\(error.localizedDescription)")
            } catch {
                mainController.queueBootMessage(text: "Failed to import conversation: \(error.localizedDescription)")
            }
        }
    }

    @discardableResult
    func importConversationsLeftInInbox(visibleFolder: URL? = ModelManager.visibleFolder) -> Task<Void, Never> {
        Task { @MainActor in
            for kept in await ConversationManager.shared.importConversationFilesLeftInInbox(visibleFolder: visibleFolder) {
                mainController.queueBootMessage(text: "\(kept.localizedDescription)")
            }
        }
    }

    /// Decodes the raw path of `flowdown://new/<message>` once so bare "%" and "/" survive intact.
    static func newConversationMessage(from url: URL) -> String? {
        guard url.pathComponents.count >= 2 else { return nil }
        let encodedMessage = String(url.path(percentEncoded: true).dropFirst())
        return (encodedMessage.removingPercentEncoding ?? encodedMessage).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
