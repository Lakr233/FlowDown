@testable import ChatClientKit
import Combine
@testable import FlowDown
import Foundation
@testable import OrderedCollections
@testable import Storage
import Testing

@Suite(.serialized, .globalAppState)
struct ImportExportRoundTripSuite {
    @MainActor
    private func resetEnvironment() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        for model in ModelManager.shared.cloudModels.value { ModelManager.shared.removeCloudModel(identifier: model.id) }
        for server in MCPService.shared.servers.value { MCPService.shared.remove(server.id) }
        for templateId in Array(ChatTemplateManager.shared.templates.keys) { ChatTemplateManager.shared.remove(for: templateId) }
        await SmallFilesCoordinator.shared.waitForPendingWrites()
    }

    @Test
    @MainActor
    func `Cloud model .fdmodel export/import round-trip persists data`() async throws {
        try await resetEnvironment()
        #expect(ModelManager.shared.cloudModels.value.isEmpty)

        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("CloudModelRoundTrip-\(UUID().uuidString)")
            .appendingPathExtension(ModelManager.flowdownModelConfigurationExtension)
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let original = CloudModel(
            deviceId: Storage.deviceId, objectId: "test-object-id-\(UUID().uuidString)",
            model_identifier: "test-scope/test-model", model_list_endpoint: "$INFERENCE_ENDPOINT$/../../models",
            creation: Date(timeIntervalSince1970: 1_735_000_000), endpoint: "https://example.invalid/v1/chat/completions",
            token: "test-token", headers: ["Authorization": "Bearer OVERRIDE", "X-Title": "FlowDown"],
            bodyFields: #"{"foo":"bar","temperature":0.2}"#, context: .medium_64k, capabilities: [.visual, .tool],
            comment: "test-comment", name: "Test Model", response_format: .chatCompletions,
        )
        try ModelManager.shared.insertCloudModel(original)
        #expect(ModelManager.shared.cloudModels.value.count == 1)

        let encoder = PropertyListEncoder()
        encoder.outputFormat = .xml
        try encoder.encode(original).write(to: fileURL, options: .atomic)

        ModelManager.shared.removeCloudModel(identifier: original.id)
        #expect(ModelManager.shared.cloudModels.value.isEmpty)

        let imported = try ModelManager.shared.importCloudModel(at: fileURL)
        defer { ModelManager.shared.removeCloudModel(identifier: imported.id) }
        #expect(imported.id != original.id && ModelManager.shared.cloudModel(identifier: imported.id) != nil)
        #expect(imported.deviceId == Storage.deviceId && imported.model_identifier == original.model_identifier)
        #expect(imported.endpoint == original.endpoint && imported.token == original.token)
        #expect(imported.headers == original.headers && imported.bodyFields == original.bodyFields)
        #expect(imported.context == original.context && imported.capabilities == original.capabilities)
        #expect(imported.comment == original.comment && imported.name == original.name && imported.response_format == original.response_format)
    }

    @Test
    @MainActor
    func `MCP server .fdmcp export/import round-trip persists data`() async throws {
        try await resetEnvironment()
        let baseCount = MCPService.shared.servers.value.count
        let original = ModelContextServer(
            name: "Test MCP", comment: "test-comment", type: .http, endpoint: "https://example.invalid/mcp",
            header: "Authorization: Bearer test", timeout: 15, isEnabled: true,
        )
        original.update(\.objectId, to: "test-mcp-object-id-\(UUID().uuidString)")
        MCPService.shared.insert(original)
        #expect(MCPService.shared.servers.value.count == baseCount + 1)

        let exported = try MCPService.shared.exportServerData(original)
        MCPService.shared.remove(original.id)
        #expect(MCPService.shared.servers.value.count == baseCount)

        let imported = try MCPService.shared.importServer(from: exported)
        #expect(imported.id != original.id && MCPService.shared.server(with: imported.id) != nil)
        #expect(imported.endpoint == original.endpoint && imported.header == original.header && imported.timeout == original.timeout)
        #expect(imported.type == original.type && imported.name == original.name && imported.comment == original.comment)
    }

    @Test
    @MainActor
    func `Chat template .fdtemplate export/import round-trip persists data`() async throws {
        try await resetEnvironment()
        #expect(ChatTemplateManager.shared.templates.isEmpty)

        var original = ChatTemplate()
        original.id = UUID()
        original.name = "Test Template"
        original.prompt = "You are a helpful assistant."
        original.inheritApplicationPrompt = false
        original.avatar = Data([0x01, 0x02, 0x03])

        ChatTemplateManager.shared.addTemplate(original)
        #expect(ChatTemplateManager.shared.templates.count == 1)

        let exported = try ChatTemplateManager.shared.exportTemplateData(original)
        ChatTemplateManager.shared.remove(for: original.id)
        #expect(ChatTemplateManager.shared.templates.isEmpty)

        let imported = try ChatTemplateManager.shared.importTemplate(from: exported)
        #expect(imported.id != original.id && ChatTemplateManager.shared.template(for: imported.id) != nil)
        #expect(imported.name == original.name && imported.prompt == original.prompt)
        #expect(imported.inheritApplicationPrompt == original.inheritApplicationPrompt && imported.avatar == original.avatar)
    }
}
