import ChatClientKit
import Combine
import Foundation
import OrderedCollections
import Storage

struct ChatTemplate: Identifiable, Codable, Equatable {
    var id: UUID = .init()
    var name: String = .init(localized: "Template")
    var avatar: Data = "😶".textToImage(size: 64)?.pngData() ?? .init()
    var prompt: String = .init(localized: "Please help me to...")
    var inheritApplicationPrompt: Bool = true

    func with(_ modification: (inout ChatTemplate) -> Void) -> ChatTemplate {
        var copy = self
        modification(&copy)
        return copy
    }
}

class ChatTemplateManager {
    static let shared = ChatTemplateManager()
    private let legacyStoreKey = "ChatTemplates"
    private let legacyMigrationFlagKey = "ChatTemplatesMigratedToStorage"
    private var cancellables = Set<AnyCancellable>()
    let templateDataArea = ChatTemplateDataAreaBox()
    @Published private(set) var templates: OrderedDictionary<ChatTemplate.ID, ChatTemplate> = [:]

    func replaceTemplates(_ next: OrderedDictionary<ChatTemplate.ID, ChatTemplate>) {
        templates = next
    }

    private init() {
        reloadFromStorage()
        migrateLegacyTemplatesIfNeeded()
        Publishers.Merge(
            NotificationCenter.default.publisher(for: SyncEngine.ChatTemplateChanged),
            NotificationCenter.default.publisher(for: SyncEngine.LocalDataDeleted),
        )
        .debounce(for: .seconds(1), scheduler: RunLoop.main)
        .sink { [weak self] _ in
            guard !ConversationSessionManager.usesConversationFile() else { return }
            self?.reloadFromStorage()
        }
        .store(in: &cancellables)
    }

    func addTemplate(_ template: ChatTemplate) {
        assert(Thread.isMainThread)
        if usesDataAreaForTemplates {
            addTemplateInDataArea(template)
            return
        }
        sdb.templateSave(record: makeRecord(from: template, existing: nil, sortIndex: sdb.templateNextSortIndex()))
        reloadFromStorage()
    }

    @discardableResult
    func importTemplate(from data: Data) throws -> ChatTemplate {
        let file = try ChatTemplateFile.decode(from: data)
        let template = ChatTemplate(
            id: UUID(),
            name: file.name,
            avatar: file.avatar,
            prompt: file.prompt,
            inheritApplicationPrompt: file.inheritApplicationPrompt,
        )
        addTemplate(template)
        return template
    }

    func exportTemplateData(_ template: ChatTemplate) throws -> Data {
        if usesDataAreaForTemplates {
            return try exportTemplateFileDataInDataArea(template)
        }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .xml
        let data = try encoder.encode(template)
        _ = try PropertyListDecoder().decode(ChatTemplate.self, from: data)
        return data
    }

    func template(for itemIdentifier: ChatTemplate.ID) -> ChatTemplate? {
        assert(Thread.isMainThread)
        return templates[itemIdentifier]
    }

    func update(_ template: ChatTemplate) {
        assert(Thread.isMainThread)
        if usesDataAreaForTemplates {
            updateTemplateInDataArea(template)
            return
        }
        guard let record = sdb.template(with: template.id.uuidString) else { return addTemplate(template) }
        sdb.templateSave(record: makeRecord(from: template, existing: record, sortIndex: record.sortIndex, shouldMarkModified: true))
        reloadFromStorage()
    }

    func remove(for itemIdentifier: ChatTemplate.ID) {
        assert(Thread.isMainThread)
        if usesDataAreaForTemplates {
            removeTemplateInDataArea(for: itemIdentifier)
            return
        }
        sdb.templateMarkDelete(identifier: itemIdentifier.uuidString)
        reloadFromStorage()
    }

    func reorderTemplates(_ orderedIDs: [ChatTemplate.ID]) {
        assert(Thread.isMainThread)
        guard !orderedIDs.isEmpty else { return }
        if usesDataAreaForTemplates {
            reorderTemplatesInDataArea(orderedIDs)
            return
        }
        sdb.templateReorder(orderedIDs.map(\.uuidString))
        reloadFromStorage()
    }

    func reloadFromStorage() {
        if usesDataAreaForTemplates {
            reloadFromDataArea()
            return
        }
        templates = OrderedDictionary(uniqueKeysWithValues: sdb.templateList().map(makeTemplate(from:)).map { ($0.id, $0) })
        Logger.model.infoFile("loaded \(templates.count) chat templates from storage")
    }

    private func makeTemplate(from record: ChatTemplateRecord) -> ChatTemplate {
        let identifier = UUID(uuidString: record.objectId) ?? UUID()
        let template = ChatTemplate(id: identifier, name: record.name, avatar: record.avatar, prompt: record.prompt, inheritApplicationPrompt: record.inheritApplicationPrompt)
        if identifier.uuidString != record.objectId {
            sdb.templateSave(record: makeRecord(from: template, existing: record, sortIndex: record.sortIndex, shouldMarkModified: true))
        }
        return template
    }

    private func makeRecord(from template: ChatTemplate, existing: ChatTemplateRecord?, sortIndex: Double? = nil, creation: Date? = nil, shouldMarkModified: Bool = false) -> ChatTemplateRecord {
        let record = ChatTemplateRecord(
            deviceId: existing?.deviceId ?? Storage.deviceId, objectId: existing?.objectId ?? template.id.uuidString,
            name: template.name, avatar: template.avatar, prompt: template.prompt, inheritApplicationPrompt: template.inheritApplicationPrompt,
            sortIndex: sortIndex ?? existing?.sortIndex ?? sdb.templateNextSortIndex(), creation: creation ?? existing?.creation ?? Date.now,
        )
        if shouldMarkModified { record.markModified() }
        return record
    }

    private func migrateLegacyTemplatesIfNeeded() {
        guard !usesDataAreaForTemplates else { return }
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: legacyMigrationFlagKey) else { return }
        defer {
            defaults.set(true, forKey: legacyMigrationFlagKey)
            defaults.removeObject(forKey: legacyStoreKey)
        }
        guard templates.isEmpty, let data = defaults.data(forKey: legacyStoreKey), !data.isEmpty,
              let decoded = try? PropertyListDecoder().decode(OrderedDictionary<ChatTemplate.ID, ChatTemplate>.self, from: data), !decoded.isEmpty
        else { return }
        let now = Date.now
        sdb.templateSave(records: decoded.values.enumerated().map { makeRecord(from: $1, existing: nil, sortIndex: Double($0), creation: now) })
        reloadFromStorage()
    }

    func createConversationFromTemplate(_ template: ChatTemplate) -> Conversation.ID {
        assert(Thread.isMainThread)
        let conversation = ConversationManager.shared.createNewConversation {
            $0.update(\.icon, to: template.avatar)
            $0.update(\.title, to: template.name)
            $0.update(\.shouldAutoRename, to: true)
        }
        let session = ConversationSessionManager.shared.session(for: conversation.id)
        defer {
            session.save()
            session.notifyMessagesDidChange()
        }
        if !template.prompt.isEmpty {
            if !template.inheritApplicationPrompt {
                for message in session.messages where message.role == .system { session.delete(messageIdentifier: message.objectId) }
            }
            session.appendNewMessage(role: .system) { $0.update(\.document, to: template.prompt) }
        }
        session.appendNewMessage(role: .hint) { $0.update(\.document, to: String(localized: "This conversation is based on the template: \(template.name).")) }
        return conversation.id
    }

    func createTemplateFromConversation(_ conversation: Conversation, model: ModelManager.ModelIdentifier, completion: @escaping (Result<ChatTemplate, Error>) -> Void) {
        deliverOnMainActor(completion) { try await self.generateChatTemplate(from: conversation, using: model) }
    }

    func rewriteTemplate(template: ChatTemplate, request: String, model: ModelManager.ModelIdentifier, completion: @escaping (Result<ChatTemplate, Error>) -> Void) {
        deliverOnMainActor(completion) { try await self.rewriteTemplate(template: template, request: request, model: model) }
    }

    private func deliverOnMainActor(_ completion: @escaping (Result<ChatTemplate, Error>) -> Void, producing produce: @escaping () async throws -> ChatTemplate) {
        Task {
            let result: Result<ChatTemplate, Error>
            do { result = try await .success(produce()) } catch { result = .failure(error) }
            await MainActor.run { completion(result) }
        }
    }

    static func modelSupportsToolCalls(_ model: ModelManager.ModelIdentifier?) -> Bool {
        model.map { ModelManager.shared.modelCapabilities(identifier: $0).contains(.tool) } ?? false
    }

    private static func requireToolCallCapability(of model: ModelManager.ModelIdentifier) throws {
        guard modelSupportsToolCalls(model) else {
            throw NSError.localized(String(localized: "This model does not support tool call or no model is selected."), domain: "ChatTemplate")
        }
    }

    private func inferTemplate(model: ModelManager.ModelIdentifier, system: String, user: String) async throws -> ChatTemplateToolCall.Arguments {
        // No tool_choice: thinking models reject a forced choice, so the prompt asks for the call instead.
        let response = try await ModelManager.shared.infer(
            with: model, input: [.system(content: .text(system)), .user(content: .text(user))],
            tools: [ChatTemplateToolCall.definition],
        )
        return try ChatTemplateToolCall.parse(response)
    }

    private func rewriteTemplate(template: ChatTemplate, request: String, model: ModelManager.ModelIdentifier) async throws -> ChatTemplate {
        try Self.requireToolCallCapability(of: model)
        let prompt = """
        Modify the following chat template according to the user's request.

        IMPORTANT RULES:
        - Only change what the user specifically requests
        - If the user doesn't mention name or prompt, keep them unchanged
        - Use the user's preferred language for content

        [current template name]
        \(template.name)

        [current template prompt]
        \(template.prompt)

        [user request]
        \(request)
        """
        let arguments = try await inferTemplate(
            model: model,
            system: "You are a chat template editor. Modify only what the user requests, keeping everything else unchanged. You must call \(ChatTemplateToolCall.name) exactly once with the full resulting template. Do not respond with plain text.",
            user: prompt,
        )
        return template.with {
            $0.name = arguments.trimmedName
            $0.prompt = arguments.trimmedPrompt
        }
    }

    private func generateChatTemplate(from conversation: Conversation, using model: ModelManager.ModelIdentifier) async throws -> ChatTemplate {
        try Self.requireToolCallCapability(of: model)
        let session = await MainActor.run { ConversationSessionManager.shared.session(for: conversation.id) }
        // The 6.0 path (step 3, commit 3.5): its file opens off the main thread; read once it is open.
        await session.waitUntilOpen()
        let (userDocuments, assistantDocuments, openFailure) = await MainActor.run { () -> ([String], [String], Error?) in
            if let error = session.engine?.openFailureError(domain: "ChatTemplate") {
                return ([], [], error)
            }
            let users = session.messages.filter { $0.role == .user }.prefix(3).map(\.document)
            let assistants = session.messages.filter { $0.role == .assistant }.prefix(3).map(\.document)
            return (Array(users), Array(assistants), nil)
        }
        if let openFailure { throw openFailure }
        guard !userDocuments.isEmpty, !assistantDocuments.isEmpty else {
            throw NSError.localized(String(localized: "Conversation does not have enough messages to create a template."), domain: "ChatTemplate", code: 1)
        }
        let prompt = """
        \(String(localized: "Analyze the conversation and generate a reusable chat template. Extract the core purpose, create a concise name, suggest an appropriate emoji, and write a system prompt that captures the essence of the conversation pattern."))

        [conversation context]
        \(userDocuments.joined(separator: "\n\n"))

        [response context]
        \(assistantDocuments.joined(separator: "\n\n"))
        """
        let arguments = try await inferTemplate(
            model: model,
            system: "You are a chat template generator. Analyze conversations and create reusable templates. You must call \(ChatTemplateToolCall.name) exactly once with the generated template. Do not respond with plain text. Please ensure using user's preferred language inside conversation.",
            user: prompt,
        )
        return ChatTemplate(name: arguments.trimmedName, avatar: arguments.trimmedEmoji.textToImage(size: 64)?.pngData() ?? Data(), prompt: arguments.trimmedPrompt, inheritApplicationPrompt: arguments.inherit_app_prompt ?? true)
    }
}

private enum ChatTemplateToolCall {
    static let name = "save_chat_template"
    static let definition: ChatRequestBody.Tool = .function(
        name: name, description: "Save the resulting chat template.",
        parameters: [
            "type": "object",
            "properties": [
                "name": ["type": "string", "description": "Short descriptive name for the template using concise language."],
                "emoji": ["type": "string", "description": "Single emoji representing the template purpose."],
                "prompt": ["type": "string", "description": "System prompt that captures the conversation pattern and purpose."],
                "inherit_app_prompt": ["type": "boolean", "description": "Whether the template should inherit the application-wide system prompt."],
            ],
            "required": ["name", "emoji", "prompt", "inherit_app_prompt"],
            "additionalProperties": false,
        ],
        strict: true,
    )

    struct Arguments: Decodable {
        let name: String
        let emoji: String?
        let prompt: String
        let inherit_app_prompt: Bool?
        var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
        var trimmedEmoji: String { (emoji ?? "🤖").trimmingCharacters(in: .whitespacesAndNewlines) }
        var trimmedPrompt: String { prompt.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    static func parse(_ response: ChatResponse) throws -> Arguments {
        guard let call = response.tools.first(where: { $0.name == name }),
              let data = call.args.data(using: .utf8),
              let arguments = try? JSONDecoder().decode(Arguments.self, from: data),
              !arguments.trimmedName.isEmpty, !arguments.trimmedPrompt.isEmpty
        else { throw NSError.localized(String(localized: "Failed to extract required information from model response."), domain: "ChatTemplate") }
        return arguments
    }
}
