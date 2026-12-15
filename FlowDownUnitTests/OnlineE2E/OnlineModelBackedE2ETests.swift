@testable import FlowDown
import Foundation
@testable import Storage
import Testing

@Suite(.serialized, .globalAppState)
struct OnlineModelBackedE2ETests {
    static let responseFormats = OnlineE2ETestSupport.responseFormats

    @MainActor
    private func withConversation(
        title: String,
        modelID: ModelManager.ModelIdentifier,
        exchanges: [(Message.Role, String)],
        shouldAutoRename: Bool = false,
        clearIcon: Bool = false,
        _ body: (Conversation.ID) async throws -> Void,
    ) async throws {
        ConversationManager.shouldShowGuideMessage = false
        let conversation = ConversationManager.shared.createNewConversation {
            $0.update(\.title, to: title)
            $0.update(\.modelId, to: modelID)
            $0.update(\.shouldAutoRename, to: shouldAutoRename)
            if clearIcon { $0.update(\.icon, to: Data()) }
        }
        let session = ConversationSessionManager.shared.session(for: conversation.id)
        session.models.chat = modelID
        for m in session.messages where m.role == .system || m.role == .assistant { session.delete(messageIdentifier: m.objectId) }
        for (role, text) in exchanges { session.appendNewMessage(role: role) { $0.update(\.document, to: text) } }
        session.save()
        session.notifyMessagesDidChange()
        defer { deleteConversationIfPresent(conversation.id) }
        try await body(conversation.id)
    }

    @MainActor
    private func deleteConversationIfPresent(_ id: Conversation.ID?) {
        guard let id, ConversationManager.shared.conversation(identifier: id) != nil else { return }
        ConversationManager.shared.deleteConversation(identifier: id)
    }

    private func awaitResult<T>(_ call: (@escaping (Result<T, Error>) -> Void) -> Void) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in call { continuation.resume(with: $0) } }
    }

    @Test(.enabled(if: OnlineE2ETestSupport.isEnabled), arguments: OnlineModelBackedE2ETests.responseFormats)
    @MainActor
    func `auto rename e2e updates title and icon with one metadata generation flow`(responseFormat: CloudModel.ResponseFormat) async throws {
        try #require(OnlineE2ETestSupport.isEnabled(for: responseFormat))
        try await OnlineE2ETestSupport.withTemporaryCloudModel(responseFormat: responseFormat) { modelID in
            let originalTitle = "Pending auto rename \(UUID().uuidString.prefix(8))"
            let exchanges: [(Message.Role, String)] = [
                (.user, "Help me name this chat. We are planning a four day Kyoto trip focused on temples, vegetarian food, and a lean budget."),
                (.assistant, "Plan saved: four days in Kyoto with temple visits, affordable vegetarian spots, neighborhood-based walking routes, and rainy day backups."),
            ]
            try await withConversation(title: originalTitle, modelID: modelID, exchanges: exchanges, shouldAutoRename: true, clearIcon: true) { id in
                let session = ConversationSessionManager.shared.session(for: id)
                #expect(session.shouldAutoRename)
                await session.updateTitleAndIcon()
                let updated = try #require(ConversationManager.shared.conversation(identifier: id))
                #expect(!updated.shouldAutoRename && !updated.title.isEmpty && updated.title != originalTitle)
                #expect(updated.title.count <= 32 && !updated.title.contains("<title>") && !updated.title.contains("**") && !updated.icon.isEmpty)
            }
        }
    }

    @Test(.enabled(if: OnlineE2ETestSupport.isEnabled), arguments: OnlineModelBackedE2ETests.responseFormats)
    @MainActor
    func `conversation compression produces structured summary from fdmodel runtime`(responseFormat: CloudModel.ResponseFormat) async throws {
        try #require(OnlineE2ETestSupport.isEnabled(for: responseFormat))
        try await OnlineE2ETestSupport.withTemporaryCloudModel(responseFormat: responseFormat) { modelID in
            let exchanges: [(Message.Role, String)] = [
                (.user, "Project Atlas ships on June 15. The blockers are login migration, retry handling, and the analytics dashboard."),
                (.assistant, "Understood. I suggest three workstreams: auth migration, background retry stabilization, and dashboard QA."),
                (.user, "Action items: Alice owns auth migration, Bob owns retry handling, and Carol owns dashboard QA. Budget stays under 15000 dollars."),
                (.assistant, "Captured. Final decision: defer SSO polish to phase two and prioritize reliability over new features."),
            ]
            try await withConversation(title: "Atlas delivery review", modelID: modelID, exchanges: exchanges) { sourceID in
                let compressedID: Conversation.ID = try await awaitResult { done in
                    ConversationManager.shared.compressConversation(identifier: sourceID, model: modelID, onConversationCreated: { _ in }, completion: done)
                }
                defer { deleteConversationIfPresent(compressedID) }
                let summary = ConversationSessionManager.shared.session(for: compressedID)
                    .messages.filter { $0.role == .assistant }.compactMap(\.document).last ?? ""
                #expect(!summary.isEmpty && !summary.hasPrefix("```") && (summary.contains("#") || summary.contains("- ")))
                #expect(summary.localizedCaseInsensitiveContains("Atlas"))
                #expect(["Alice", "Bob", "Carol"].contains { summary.localizedCaseInsensitiveContains($0) })
            }
        }
    }

    @Test(.enabled(if: OnlineE2ETestSupport.isEnabled), arguments: OnlineModelBackedE2ETests.responseFormats)
    @MainActor
    func `template extraction returns reusable template from fdmodel runtime`(responseFormat: CloudModel.ResponseFormat) async throws {
        try #require(OnlineE2ETestSupport.isEnabled(for: responseFormat))
        try await OnlineE2ETestSupport.withTemporaryCloudModel(responseFormat: responseFormat) { modelID in
            let exchanges: [(Message.Role, String)] = [
                (.user, "Help me plan a four day Kyoto trip focused on temples, vegetarian food, and a tight budget."),
                (.assistant, "I can build a day by day Kyoto itinerary with transit advice, low-cost stays, and vegetarian restaurant ideas."),
                (.user, "Please optimize for walking routes, train passes, and one rainy day backup plan."),
                (.assistant, "Understood. I will prioritize clustered neighborhoods, JR and subway pass guidance, and indoor backups."),
            ]
            try await withConversation(title: "Kyoto trip planner", modelID: modelID, exchanges: exchanges) { id in
                let conversation = try #require(ConversationManager.shared.conversation(identifier: id))
                let template: ChatTemplate = try await awaitResult {
                    ChatTemplateManager.shared.createTemplateFromConversation(conversation, model: modelID, completion: $0)
                }
                let combined = "\(template.name) \(template.prompt)".lowercased()
                #expect(!template.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                #expect(!template.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !template.prompt.contains("<template>"))
                #expect(["travel", "trip", "itinerary", "kyoto"].contains { combined.contains($0) })
            }
        }
    }

    @Test(.enabled(if: OnlineE2ETestSupport.isEnabled), arguments: OnlineModelBackedE2ETests.responseFormats)
    @MainActor
    func `template rewrite keeps the name when only prompt changes`(responseFormat: CloudModel.ResponseFormat) async throws {
        try #require(OnlineE2ETestSupport.isEnabled(for: responseFormat))
        try await OnlineE2ETestSupport.withTemporaryCloudModel(responseFormat: responseFormat) { modelID in
            let original = ChatTemplate().with {
                $0.name = "Weekly Status"
                $0.prompt = "Turn rough weekly notes into a polished status update with accomplishments, risks, and next steps."
            }
            let rewritten: ChatTemplate = try await awaitResult {
                ChatTemplateManager.shared.rewriteTemplate(
                    template: original,
                    request: "Keep the template name unchanged. Rewrite only the prompt so it becomes more concise and more executive.",
                    model: modelID, completion: $0,
                )
            }
            #expect(rewritten.name == original.name && rewritten.prompt != original.prompt)
            #expect(!rewritten.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            #expect(!rewritten.prompt.contains("<template>") && !rewritten.prompt.contains("</template>"))
        }
    }
}
