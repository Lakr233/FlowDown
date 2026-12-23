import AppIntents
@testable import ChatClientKit
import Combine
@preconcurrency @testable import FlowDown
import Foundation
import KWWKAgent
import KWWKAI
import OrderedCollections
import SQLite3
@testable import Storage
import class Storage.Attachment
import Testing
import UIKit
import UniformTypeIdentifiers

/// The model chosen in the Shortcut that makes a conversation.
@Suite(.serialized, .globalAppState)
struct ShortcutChosenModelTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    typealias S = FDConvSessionTests
    typealias Script = FDConvSessionTests.Script
    typealias F = DataAreaFixtures

    // MARK: The Model Chosen in a Shortcut

    /// "Create New Conversation" with a model that is not the default, then "Continue Conversation" with none; the model
    /// that is asked.
    @MainActor
    static func continueCreatedConversation(_ name: String, model: String? = "chosen", usesTemplate: Bool, title: String?, relaunches: Bool, defaultLater: String = "default") async throws -> [String] {
        let asked = DataAreaNotes<String>()
        let previousDefault = ModelManager.ModelIdentifier.defaultModelForConversation
        ModelManager.ModelIdentifier.defaultModelForConversation = "default"
        defer { ModelManager.ModelIdentifier.defaultModelForConversation = previousDefault }
        try await AppDataArea.withArea("model") { _ in
            let manager = ConversationManager.shared
            ConversationManager.listConversationFilesAtLaunch()
            await manager.conversationFilesListed()
            let template = ChatTemplate(name: "Audit", avatar: ConversationIcon.data(emoji: "🧪"), prompt: "Be concise.", inheritApplicationPrompt: true)
            ChatTemplateManager.shared.addTemplate(template)
            defer { ChatTemplateManager.shared.remove(for: template.id) }
            let snapshot = STTest.snapshot(
                cloudModels: [STTest.cloudModel(id: "chosen", identifier: "chosen", name: "Chosen"), STTest.cloudModel(id: "default", identifier: "default", name: "Default")],
                defaultModel: "default",
            )
            let dependencies = STTest.dependencies(defaultModelID: defaultLater, onStream: { model, _, _, _ in
                asked.add(model)
                return makeResponseStream([.text("Answer.")])
            })
            try await STTest.withSnapshot(snapshot) {
                let create = STTest.make(CreateNewConversationIntent()) {
                    $0.template = usesTemplate ? ShortcutsEntities.ChatTemplateEntity(template: template) : nil
                    $0.model = model.map { .init(id: $0, displayName: $0, source: .cloud) }
                    $0.title = title
                    $0.switchToConversation = false
                }
                let created = try #require(try await create.perform().value)
                defer { ConversationDataAreaSessionTests.close(created.id) }
                let atOnce = manager.conversation(identifier: created.id)?.modelId
                if relaunches { try await AppDataArea.relaunch(closing: [created.id]) }
                let later = manager.conversation(identifier: created.id)?.modelId
                #expect(manager.conversation(identifier: created.id) != nil, "the conversation is in the list")
                try await STTest.withDependencies(dependencies) {
                    _ = try await STTest.make(ContinueConversationIntent()) {
                        $0.conversation = created
                        $0.message = "Question"
                    }.perform()
                }
                FDConv.report("\(name): the conversation's model right after \"\(atOnce ?? "nil")\", when continued \"\(later ?? "nil")\"; asked: \(asked.all)")
            }
        }
        return asked.all
    }

    @Test @MainActor
    func `the model chosen for a new conversation from a template answers when a Shortcut continues it`() async throws {
        let asked = try await Self.continueCreatedConversation("template, no title", usesTemplate: true, title: nil, relaunches: false)
        #expect(asked.first == "chosen", "asked: \(asked)")
    }

    @Test @MainActor
    func `the model chosen for a new conversation answers when a Shortcut continues it after the app was quit`() async throws {
        let asked = try await Self.continueCreatedConversation("no template, relaunched", usesTemplate: false, title: "Titled", relaunches: true)
        #expect(asked.first == "chosen", "asked: \(asked)")
    }

    @Test(arguments: [true, false]) @MainActor
    func `a conversation made without choosing a model follows the default model`(relaunches: Bool) async throws {
        let asked = try await Self.continueCreatedConversation(
            "no model", model: nil, usesTemplate: false, title: "Titled", relaunches: relaunches, defaultLater: "chosen",
        )
        #expect(asked.first == "chosen", "asked: \(asked)")
    }

    @Test(arguments: [true, false]) @MainActor
    func `the default model chosen on purpose stays when the default changes`(usesTemplate: Bool) async throws {
        let asked = try await Self.continueCreatedConversation(
            "default chosen", model: "default", usesTemplate: usesTemplate, title: nil, relaunches: true, defaultLater: "chosen",
        )
        #expect(asked.first == "default", "asked: \(asked)")
    }

    @Test
    func `the chosen model is a field of the conversation's meta record`() throws {
        let info = ConversationInfo(title: "Title", modelId: "chosen")
        #expect(!ConversationInfo(modelId: "chosen").isEmpty)
        #expect(ConversationInfo().changes(to: info) == info && info.changes(to: info).isEmpty)
        #expect(info.applying(ConversationInfo(modelId: "other")).modelId == "other" && info.applying(ConversationInfo(title: "New")).modelId == "chosen")
        let edit = PendingConversationEdit(conversationId: "a", packagePath: nil, creationMs: 1, info: info)
        let renamed = PendingConversationEdit(conversationId: "a", packagePath: nil, creationMs: 1, info: ConversationInfo(title: "New"))
        let read = try JSONDecoder().decode(PendingConversationEdit.self, from: JSONEncoder().encode(edit.merging(renamed)))
        #expect(read.info == ConversationInfo(title: "New", modelId: "chosen"))
    }

    @Test @MainActor
    func `control: the model chosen for a new conversation answers when a Shortcut continues it at once`() async throws {
        let asked = try await Self.continueCreatedConversation("control, no template", usesTemplate: false, title: "Titled", relaunches: false)
        #expect(asked.first == "chosen", "asked: \(asked)")
    }
}
