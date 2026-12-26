import AlertController
import Foundation
import Storage
import UIKit

// MARK: - Model Menu Executor

/// Single action executor for local and cloud models, and subscription accounts, across `ModelController`,
/// `CloudModelEditorController`, and `LocalModelEditorController`.
@MainActor
enum ModelMenuExecutor {
    static func subject(forLocalModelID id: LocalModel.ID) -> MenuSubject? {
        guard let model = ModelManager.shared.localModel(identifier: id) else { return nil }
        return .model(MenuModelRef(
            id: id,
            displayName: model.modelDisplayName,
            isLocal: true,
            modelIdentifier: model.model_identifier,
            canDuplicate: false,
        ))
    }

    static func subject(forCloudModelID id: CloudModel.ID) -> MenuSubject? {
        guard let model = ModelManager.shared.cloudModel(identifier: id) else { return nil }
        return .model(MenuModelRef(
            id: id,
            displayName: model.modelDisplayName,
            isLocal: false,
            modelIdentifier: model.model_identifier,
            canDuplicate: true,
        ))
    }

    static func huggingFaceURL(forLocalModelID id: LocalModel.ID) -> URL? {
        guard let model = ModelManager.shared.localModel(identifier: id) else { return nil }
        return MenuURLs.huggingFaceModelURL(modelIdentifier: model.model_identifier)
    }

    static func startNewChat(withModel id: ModelManager.ModelIdentifier, from controller: UIViewController?) {
        if id != ModelManager.ModelIdentifier.defaultModelForConversation {
            ModelManager.ModelIdentifier.defaultModelForConversation = id
        }
        let conversation = ConversationManager.shared.createNewConversation()
        ChatSelection.shared.select(conversation.id, options: [.collapseSidebar, .focusEditor])
        controller?.navigationController?.dismiss(animated: true)
    }

    static func perform(
        item: MenuPlanItem,
        subject: MenuSubject,
        host: MenuHost,
        barItemProvider: (@MainActor () -> UIBarButtonItem?)? = nil,
        onDuplicateCloud: (@MainActor (CloudModel.ID) -> Void)? = nil,
        onDidDelete: (@MainActor (String, Bool) -> Void)? = nil,
    ) {
        if case let .subscriptionAccount(ref) = subject {
            performSubscription(item, accountID: ref.id, from: host.resolvedViewController)
            return
        }
        guard case let .model(ref) = subject else { return }
        let controller = host.resolvedViewController
        let barItem = barItemProvider?()

        switch item.action {
        case .newChatWithModel:
            startNewChat(withModel: ref.id, from: controller)
        case .validateModel:
            guard let controller else { return }
            if ref.isLocal {
                ModelActions.verifyLocal(identifier: ref.id, from: controller)
            } else {
                ModelActions.verifyCloud(identifier: ref.id, from: controller)
            }
        case .evaluateModel:
            EvaluationController.begin(controller: controller, model: ref.id)
        case .openModelOnHuggingFace:
            guard ref.isLocal, let url = huggingFaceURL(forLocalModelID: ref.id) else { return }
            UIApplication.shared.open(url)
        case .exportModel:
            guard let controller else { return }
            if ref.isLocal {
                ModelActions.exportLocal(identifier: ref.id, from: controller, barItem: barItem)
            } else {
                ModelActions.exportCloud(identifier: ref.id, from: controller, barItem: barItem)
            }
        case .duplicateModel:
            guard !ref.isLocal else { return }
            if let onDuplicateCloud {
                onDuplicateCloud(ref.id)
            } else {
                ModelActions.duplicateCloud(identifier: ref.id, insertCopy: true)
            }
        case .deleteModel:
            if ref.isLocal {
                ModelManager.shared.removeLocalModel(identifier: ref.id)
            } else {
                ModelManager.shared.removeCloudModel(identifier: ref.id)
            }
            onDidDelete?(ref.id, ref.isLocal)
        default:
            break
        }
    }

    private static func performSubscription(_ item: MenuPlanItem, accountID: SubscriptionAccountInfo.ID, from controller: UIViewController?) {
        switch item.action {
        case .manageSubscriptionUsage:
            guard let controller, let provider = SubscriptionAccounts.account(accountID)?.provider else { return }
            SubscriptionAccounts.manageUsage(of: provider, from: controller)
        case .removeSubscriptionAccount:
            SubscriptionAccounts.store?.remove(accountID: accountID)
        default:
            break
        }
    }

    /// Serializes dropped `.fdmodel`, `.fdlm`, `.zip`, and `.plist` model file imports while awaiting
    /// completion so temporary drop files are removed only after import finishes. Cancel ends the whole drop; what was
    /// imported by then stays.
    static func importDroppedModelFiles(urls: [URL], from controller: UIViewController) async {
        guard !urls.isEmpty, controller.topPresentableController != nil else { return }
        let result: (count: Int, firstError: String?) = await Indicator.cancellable(title: "Importing Model", on: controller) { canceller in
            var successCount = 0
            var errors: [String] = []
            for url in urls where !canceller.isCancelled {
                switch url.pathExtension.lowercased() {
                case "zip", LocalModel.packageExtension:
                    switch ModelManager.shared.unpackAndImport(modelAt: url, canceller: canceller) {
                    case .success:
                        successCount += 1
                    case .failure(is CancellationError):
                        break
                    case let .failure(error):
                        errors.append(error.localizedDescription)
                    }
                case "plist", "fdmodel":
                    do {
                        _ = try ModelManager.shared.importCloudModel(at: url)
                        successCount += 1
                    } catch {
                        errors.append(error.localizedDescription)
                    }
                default:
                    errors.append(url.lastPathComponent)
                }
            }
            return (successCount, errors.first)
        }

        if let firstError = result.firstError {
            let errorAlert = AlertViewController(
                title: "Error",
                message: "An error occurred: \(firstError)",
            ) { context in
                context.allowSimpleDispose()
                context.addAction(title: "OK", attribute: .accent) { context.dispose() }
            }
            controller.presentOnTop(errorAlert, animated: true)
        } else if result.count > 0 {
            let message = String(format: String(localized: "Imported %d Models"), result.count)
            Indicator.present(title: "\(message)", referencingView: controller.view)
        }
    }
}

// MARK: - Chat Template Menu Executor

/// Single action executor for chat templates across `ChatTemplateListController` and `ChatTemplateEditorController`.
@MainActor
enum ChatTemplateMenuExecutor {
    static func subject(for templateID: ChatTemplate.ID) -> MenuSubject? {
        guard let template = ChatTemplateManager.shared.template(for: templateID) else { return nil }
        return subject(for: template)
    }

    static func subject(for template: ChatTemplate) -> MenuSubject {
        .chatTemplate(MenuChatTemplateRef(id: template.id, name: template.name))
    }

    static func startNewChat(withTemplate template: ChatTemplate, from controller: UIViewController?) {
        let conversationID = ChatTemplateManager.shared.createConversationFromTemplate(template)
        ChatSelection.shared.select(conversationID, options: [.collapseSidebar, .focusEditor])
        controller?.navigationController?.dismiss(animated: true)
    }

    @discardableResult
    static func duplicateTemplate(_ template: ChatTemplate) -> ChatTemplate {
        var copy = template
        copy.id = UUID()
        copy.name = template.name + " " + String(localized: "Copy")
        ChatTemplateManager.shared.addTemplate(copy)
        return copy
    }

    static func exportTemplate(
        _ template: ChatTemplate,
        from controller: UIViewController,
        barItem: UIBarButtonItem? = nil,
    ) {
        do {
            let data = try ChatTemplateManager.shared.exportTemplateData(template)
            DisposableExporter(
                data: data,
                name: "Export-\(template.name.sanitizedFileName)",
                pathExtension: "fdtemplate",
                title: "Export Template",
            ).run(anchor: barItem, fallback: controller.view, presenter: controller)
        } catch {
            Logger.app.errorFile("failed to export chat template: \(error.logCode)")
        }
    }

    static func perform(
        item: MenuPlanItem,
        subject: MenuSubject,
        host: MenuHost,
        barItemProvider: (@MainActor () -> UIBarButtonItem?)? = nil,
        templateProvider: (@MainActor (ChatTemplate.ID) -> ChatTemplate?)? = nil,
        onDidDuplicate: (@MainActor (ChatTemplate) -> Void)? = nil,
        onDidDelete: (@MainActor (ChatTemplate.ID) -> Void)? = nil,
    ) {
        guard case let .chatTemplate(ref) = subject else { return }
        let controller = host.resolvedViewController
        let resolveTemplate: () -> ChatTemplate? = {
            templateProvider?(ref.id) ?? ChatTemplateManager.shared.template(for: ref.id)
        }

        switch item.action {
        case .newChatWithTemplate:
            guard let template = resolveTemplate() else { return }
            startNewChat(withTemplate: template, from: controller)
        case .editChatTemplate:
            guard ChatTemplateManager.shared.template(for: ref.id) != nil else { return }
            controller?.navigationController?.pushViewController(
                ChatTemplateEditorController(templateIdentifier: ref.id),
                animated: true,
            )
        case .duplicateChatTemplate:
            guard let template = resolveTemplate() else { return }
            let duplicated = duplicateTemplate(template)
            onDidDuplicate?(duplicated)
        case .exportChatTemplate:
            guard let controller, let template = resolveTemplate() else { return }
            exportTemplate(template, from: controller, barItem: barItemProvider?())
        case .deleteChatTemplate:
            ChatTemplateManager.shared.remove(for: ref.id)
            onDidDelete?(ref.id)
        default:
            break
        }
    }
}

// MARK: - MCP Server Menu Executor

/// Single action executor for MCP servers across `ToolsController` and `MCPEditorController`.
@MainActor
enum MCPServerMenuExecutor {
    static func subject(
        for serverID: ModelContextServer.ID,
        allowSyntheticFallback: Bool = false,
    ) -> MenuSubject? {
        guard let server = MCPService.shared.server(with: serverID) else {
            guard allowSyntheticFallback else { return nil }
            return .mcpServer(MenuMCPServerRef(
                id: serverID,
                displayName: serverID,
                isEnabled: MCPService.shared.isEnabled(for: serverID),
                requiresLogin: false,
                isLoggedIn: false,
            ))
        }
        let hasManualAuth = MCPOAuthManager.hasManualAuthorization(server)
        let authState = MCPService.shared.authorizationState(for: serverID)
        let isLoggedIn = !hasManualAuth && MCPService.shared.oauth.isSignedIn(server)
        let requiresLogin = !hasManualAuth && (isLoggedIn || authState.needsSignIn)
        return .mcpServer(MenuMCPServerRef(
            id: serverID,
            displayName: server.displayName,
            isEnabled: MCPService.shared.isEnabled(for: serverID),
            requiresLogin: requiresLogin,
            isLoggedIn: isLoggedIn,
        ))
    }

    static func verifyConfiguration(serverID: ModelContextServer.ID, from controller: UIViewController) {
        Indicator.progress(title: "Verifying Configuration", controller: controller) { completion in
            let result = await withCheckedContinuation { cont in
                MCPService.shared.testConnection(serverID: serverID) { cont.resume(returning: $0) }
            }
            let tools = try result.get()
            await completion {
                let alert = AlertViewController(
                    title: "Configuration Verified",
                    message: "Available tool(s): \(tools)",
                ) { context in
                    context.allowSimpleDispose()
                    context.addAction(title: "OK", attribute: .accent) { context.dispose() }
                }
                controller.presentOnTop(alert, animated: true)
            }
        }
    }

    static func exportServer(
        serverID: ModelContextServer.ID,
        from controller: UIViewController,
        barItem: UIBarButtonItem? = nil,
    ) {
        guard let server = MCPService.shared.server(with: serverID) else { return }
        do {
            let data = try MCPService.shared.exportServerData(server)
            DisposableExporter(
                data: data,
                name: "Export-\(server.exportBaseName.sanitizedFileName)",
                pathExtension: "fdmcp",
                title: "Export MCP Server",
                keepsPublicCopy: false,
            ).run(anchor: barItem, fallback: controller.view, presenter: controller)
        } catch {
            Logger.app.errorFile("failed to export MCP server: \(error.logCode)")
        }
    }

    static func perform(
        item: MenuPlanItem,
        subject: MenuSubject,
        host: MenuHost,
        barItemProvider: (@MainActor () -> UIBarButtonItem?)? = nil,
        onAuthChanged: (@MainActor () -> Void)? = nil,
        onEnabledChanged: (@MainActor (Bool) -> Void)? = nil,
        onDidDelete: (@MainActor (ModelContextServer.ID) -> Void)? = nil,
    ) {
        guard case let .mcpServer(ref) = subject else { return }
        let controller = host.resolvedViewController

        switch item.action {
        case .signInMCPServer:
            guard let controller else { return }
            MCPSignInFlow.signIn(serverID: ref.id, from: controller, completion: onAuthChanged)
        case .signOutMCPServer:
            guard let controller else { return }
            MCPSignInFlow.signOut(serverID: ref.id, from: controller, completion: onAuthChanged)
        case .enableMCPServer:
            MCPService.shared.setEnabled(true, for: ref.id)
            onEnabledChanged?(true)
        case .disableMCPServer:
            MCPService.shared.setEnabled(false, for: ref.id)
            onEnabledChanged?(false)
        case .verifyMCPServerConfig:
            guard let controller else { return }
            verifyConfiguration(serverID: ref.id, from: controller)
        case .exportMCPServer:
            guard let controller else { return }
            exportServer(serverID: ref.id, from: controller, barItem: barItemProvider?())
        case .deleteMCPServer:
            MCPService.shared.remove(ref.id)
            onDidDelete?(ref.id)
        default:
            break
        }
    }
}

// MARK: - Evaluation Menu Executor

/// Single action executor for evaluation sessions and cases across
/// `EvaluationHistoryController`, `EvaluationStatusController`, and `EvaluationCaseDetailController`.
@MainActor
enum EvaluationMenuExecutor {
    enum CaseMutation {
        case updated
        case deleted
    }

    private static let exportDateFormatter = DateFormatter().with {
        $0.dateFormat = "yyyy-MM-dd-HH-mm-ss"
        $0.locale = Locale(identifier: "en_US_POSIX")
    }

    static func sessionSubject(for session: EvaluationSession) -> MenuSubject {
        .evaluationSession(MenuEvaluationSessionRef(
            id: session.id,
            title: EvaluationUI.modelTitle(for: session.modelIdentifier),
        ))
    }

    static func outcomeState(
        for outcome: EvaluationManifest.Suite.Case.Result.Outcome?,
    ) -> MenuEvaluationCaseRef.OutcomeState {
        switch outcome ?? .notDetermined {
        case .pass:
            .pass
        case .fail:
            .fail
        case .notDetermined, .processing, .awaitingJudging:
            .pending
        }
    }

    static func caseSubject(
        for caseItem: EvaluationManifest.Suite.Case,
        in session: EvaluationSession,
    ) -> MenuSubject {
        .evaluationCase(MenuEvaluationCaseRef(
            id: caseItem.id.uuidString,
            sessionID: session.id,
            title: caseItem.title,
            outcome: outcomeState(for: caseItem.results.last?.outcome),
            canRerun: true,
        ))
    }

    static func encodeSessionData(_ session: EvaluationSession) -> Data? {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try? encoder.encode(session)
    }

    static func exportFileName(for session: EvaluationSession) -> String {
        let modelName = ModelManager.shared.modelName(identifier: session.modelIdentifier).sanitizedFileName
        let timestamp = exportDateFormatter.string(from: Date())
        return "ModelEvaluationResult-\(modelName)-\(timestamp)"
    }

    static func exportSession(
        _ session: EvaluationSession,
        from controller: UIViewController,
        barItem: UIBarButtonItem? = nil,
    ) {
        _ = try? EvaluationSessionManager.shared.save(session)
        guard let data = encodeSessionData(session) else { return }
        DisposableExporter(
            data: data,
            name: exportFileName(for: session),
            pathExtension: "fder",
        ).run(anchor: barItem, fallback: controller.view, presenter: controller, mode: .file)
    }

    static func updateCaseOutcome(
        session: EvaluationSession,
        caseItem: EvaluationManifest.Suite.Case,
        outcome: EvaluationManifest.Suite.Case.Result.Outcome,
        resume: Bool = false,
    ) {
        if let last = caseItem.results.last {
            last.outcome = outcome
        } else {
            caseItem.results.append(.init(outcome: outcome))
        }
        if resume {
            session.resume()
        }
        saveAndNotify(session: session)
    }

    static func deleteCase(
        _ caseItem: EvaluationManifest.Suite.Case,
        in session: EvaluationSession,
    ) {
        for suite in session.manifests.flatMap(\.suites) {
            if let index = suite.cases.firstIndex(where: { $0.id == caseItem.id }) {
                suite.cases.remove(at: index)
                saveAndNotify(session: session)
                return
            }
        }
    }

    private static func saveAndNotify(session: EvaluationSession) {
        _ = try? EvaluationSessionManager.shared.save(session)
        NotificationCenter.default.post(name: .evaluationSessionDidUpdate, object: session)
    }

    static func performSession(
        item: MenuPlanItem,
        subject: MenuSubject,
        host: MenuHost,
        sessionProvider: @escaping @MainActor (UUID) -> EvaluationSession?,
        barItemProvider: (@MainActor () -> UIBarButtonItem?)? = nil,
        onDidDelete: (@MainActor (UUID) -> Void)? = nil,
    ) {
        guard case let .evaluationSession(ref) = subject else { return }
        let controller = host.resolvedViewController

        switch item.action {
        case .openEvaluationSession:
            guard let session = sessionProvider(ref.id) else { return }
            controller?.navigationController?.pushViewController(
                EvaluationStatusController(session: session),
                animated: true,
            )
        case .exportEvaluationSession:
            guard let controller, let session = sessionProvider(ref.id) else { return }
            exportSession(session, from: controller, barItem: barItemProvider?())
        case .deleteEvaluationSession:
            do {
                try EvaluationSessionManager.shared.delete(id: ref.id)
                onDidDelete?(ref.id)
            } catch {
                Logger.app.errorFile("failed to delete evaluation session: \(error.logCode)")
            }
        default:
            break
        }
    }

    static func performCase(
        item: MenuPlanItem,
        subject: MenuSubject,
        session: EvaluationSession,
        caseProvider: @escaping @MainActor (String) -> EvaluationManifest.Suite.Case?,
        onMutated: (@MainActor (CaseMutation) -> Void)? = nil,
    ) {
        guard case let .evaluationCase(ref) = subject,
              let caseItem = caseProvider(ref.id)
        else { return }

        switch item.action {
        case .markEvaluationCaseSuccess:
            updateCaseOutcome(session: session, caseItem: caseItem, outcome: .pass)
            onMutated?(.updated)
        case .markEvaluationCaseFailure:
            updateCaseOutcome(session: session, caseItem: caseItem, outcome: .fail)
            onMutated?(.updated)
        case .rerunEvaluationCase:
            updateCaseOutcome(session: session, caseItem: caseItem, outcome: .notDetermined, resume: true)
            onMutated?(.updated)
        case .deleteEvaluationCase:
            deleteCase(caseItem, in: session)
            onMutated?(.deleted)
        default:
            break
        }
    }
}

// MARK: - Log Menu Executor

/// Single action executor for log viewer filtering/actions and log row context menus.
@MainActor
enum LogMenuExecutor {
    static let allCategoriesChoiceID = "__all_categories__"

    static func entrySubject(
        id: String,
        timestamp: String,
        category: String,
        message: String,
    ) -> MenuSubject {
        let header = timestamp.isEmpty ? category : timestamp
        return .logEntry(MenuLogEntryRef(
            id: id,
            timestampText: header,
            hasBody: !message.isEmpty,
        ))
    }

    static func factsForLogViewer(
        selectedLevels: Set<LogLevel>,
        selectedCategories: Set<String>,
        allCategories: Set<String>,
        hasLogs: Bool,
    ) -> MenuFacts {
        let levelChoices = [LogLevel.debug, .info, .error].map { level in
            MenuChoice(
                id: level.rawValue,
                title: level.rawValue,
                symbol: "",
                isSelected: selectedLevels.contains(level),
            )
        }
        var categoryChoices: [MenuChoice] = []
        if !allCategories.isEmpty {
            categoryChoices.append(MenuChoice(
                id: allCategoriesChoiceID,
                title: String(localized: "All Categories"),
                symbol: "",
                isSelected: selectedCategories.isEmpty,
            ))
            categoryChoices.append(contentsOf: allCategories.sorted().map { category in
                MenuChoice(
                    id: category,
                    title: category,
                    symbol: "",
                    isSelected: selectedCategories.contains(category),
                )
            })
        }
        return MenuFacts(
            loaded: Set(MenuFactKind.allCases),
            logFilterChoices: levelChoices,
            logCategoryChoices: categoryChoices,
            hasLogs: hasLogs,
        )
    }

    static func performEntry(
        item: MenuPlanItem,
        fullText: String,
        message: String,
    ) {
        switch item.action {
        case .copyLogLine:
            UIPasteboard.general.string = fullText
        case .copyLogMessage:
            UIPasteboard.general.string = message
        default:
            break
        }
    }

    static func performPage(
        item: MenuPlanItem,
        onToggleLevel: @escaping @MainActor (LogLevel) -> Void,
        onToggleCategory: @escaping @MainActor (String?) -> Void,
        onRefresh: @escaping @MainActor () -> Void,
        onShare: @escaping @MainActor () -> Void,
        onClear: @escaping @MainActor () -> Void,
    ) {
        switch item.action {
        case .filterLogLevel:
            if let raw = item.payloadID, let level = LogLevel(rawValue: raw) {
                onToggleLevel(level)
            }
        case .filterLogCategory:
            guard let payload = item.payloadID else { return }
            if payload == allCategoriesChoiceID {
                onToggleCategory(nil)
            } else {
                onToggleCategory(payload)
            }
        case .refreshLogs:
            onRefresh()
        case .shareLogs:
            onShare()
        case .clearLogs:
            onClear()
        default:
            break
        }
    }
}

// MARK: - MenuHost Factories

extension MenuHost {
    static func makeModelHost(
        viewController: UIViewController,
        screen: MenuPlace.Screen,
        barItemProvider: (@MainActor () -> UIBarButtonItem?)? = nil,
        onDuplicateCloud: (@MainActor (CloudModel.ID) -> Void)? = nil,
        onDidDelete: (@MainActor (String, Bool) -> Void)? = nil,
    ) -> MenuHost {
        let host = MenuHost(viewController: viewController, place: MenuPlace(screen: screen))
        host.performer = { [weak host] item, subject in
            guard let host else { return }
            ModelMenuExecutor.perform(
                item: item,
                subject: subject,
                host: host,
                barItemProvider: barItemProvider,
                onDuplicateCloud: onDuplicateCloud,
                onDidDelete: onDidDelete,
            )
        }
        return host
    }

    static func makeChatTemplateHost(
        viewController: UIViewController,
        screen: MenuPlace.Screen,
        barItemProvider: (@MainActor () -> UIBarButtonItem?)? = nil,
        templateProvider: (@MainActor (ChatTemplate.ID) -> ChatTemplate?)? = nil,
        onDidDuplicate: (@MainActor (ChatTemplate) -> Void)? = nil,
        onDidDelete: (@MainActor (ChatTemplate.ID) -> Void)? = nil,
    ) -> MenuHost {
        let host = MenuHost(viewController: viewController, place: MenuPlace(screen: screen))
        host.performer = { [weak host] item, subject in
            guard let host else { return }
            ChatTemplateMenuExecutor.perform(
                item: item,
                subject: subject,
                host: host,
                barItemProvider: barItemProvider,
                templateProvider: templateProvider,
                onDidDuplicate: onDidDuplicate,
                onDidDelete: onDidDelete,
            )
        }
        return host
    }

    static func makeMCPServerHost(
        viewController: UIViewController,
        screen: MenuPlace.Screen,
        barItemProvider: (@MainActor () -> UIBarButtonItem?)? = nil,
        onAuthChanged: (@MainActor () -> Void)? = nil,
        onEnabledChanged: (@MainActor (Bool) -> Void)? = nil,
        onDidDelete: (@MainActor (ModelContextServer.ID) -> Void)? = nil,
    ) -> MenuHost {
        let host = MenuHost(viewController: viewController, place: MenuPlace(screen: screen))
        host.performer = { [weak host] item, subject in
            guard let host else { return }
            MCPServerMenuExecutor.perform(
                item: item,
                subject: subject,
                host: host,
                barItemProvider: barItemProvider,
                onAuthChanged: onAuthChanged,
                onEnabledChanged: onEnabledChanged,
                onDidDelete: onDidDelete,
            )
        }
        return host
    }

    static func makeEvaluationSessionHost(
        viewController: UIViewController,
        screen: MenuPlace.Screen,
        sessionProvider: @escaping @MainActor (UUID) -> EvaluationSession?,
        barItemProvider: (@MainActor () -> UIBarButtonItem?)? = nil,
        onDidDelete: (@MainActor (UUID) -> Void)? = nil,
    ) -> MenuHost {
        let host = MenuHost(viewController: viewController, place: MenuPlace(screen: screen))
        host.performer = { [weak host] item, subject in
            guard let host else { return }
            EvaluationMenuExecutor.performSession(
                item: item,
                subject: subject,
                host: host,
                sessionProvider: sessionProvider,
                barItemProvider: barItemProvider,
                onDidDelete: onDidDelete,
            )
        }
        return host
    }

    static func makeEvaluationCaseHost(
        viewController: UIViewController,
        screen: MenuPlace.Screen,
        session: EvaluationSession,
        caseProvider: @escaping @MainActor (String) -> EvaluationManifest.Suite.Case?,
        onMutated: (@MainActor (EvaluationMenuExecutor.CaseMutation) -> Void)? = nil,
    ) -> MenuHost {
        let host = MenuHost(viewController: viewController, place: MenuPlace(screen: screen))
        host.performer = { [weak session] item, subject in
            guard let session else { return }
            EvaluationMenuExecutor.performCase(
                item: item,
                subject: subject,
                session: session,
                caseProvider: caseProvider,
                onMutated: onMutated,
            )
        }
        return host
    }

    static func makeLogEntryHost(
        viewController: UIViewController,
        lineProvider: @escaping @MainActor (String) -> (fullText: String, message: String)?,
    ) -> MenuHost {
        let host = MenuHost(viewController: viewController, place: MenuPlace(screen: .logViewerRow))
        host.performer = { item, subject in
            guard case let .logEntry(ref) = subject,
                  let resolved = lineProvider(ref.id)
            else { return }
            LogMenuExecutor.performEntry(item: item, fullText: resolved.fullText, message: resolved.message)
        }
        return host
    }

    static func makeLogViewerHost(
        viewController: UIViewController,
        onToggleLevel: @escaping @MainActor (LogLevel) -> Void,
        onToggleCategory: @escaping @MainActor (String?) -> Void,
        onRefresh: @escaping @MainActor () -> Void,
        onShare: @escaping @MainActor () -> Void,
        onClear: @escaping @MainActor () -> Void,
    ) -> MenuHost {
        let host = MenuHost(viewController: viewController, place: MenuPlace(screen: .logViewerBar))
        host.performer = { item, _ in
            LogMenuExecutor.performPage(
                item: item,
                onToggleLevel: onToggleLevel,
                onToggleCategory: onToggleCategory,
                onRefresh: onRefresh,
                onShare: onShare,
                onClear: onClear,
            )
        }
        return host
    }
}
