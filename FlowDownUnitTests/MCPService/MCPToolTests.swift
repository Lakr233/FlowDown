import ChatClientKit
@testable import FlowDown
import Foundation
import MCP
import Storage
import Testing

@Suite(.serialized, .globalAppState)
struct MCPToolDiscoveryTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    @Test
    func `getAllTools maps hosts ignores disabled or failing servers and sorts deterministically`() async throws {
        let fixture = MCPServiceFixture(factories: [
            "https://alpha.example.com/mcp": { MCPTestSpy(toolNames: ["search"]) },
            "not-a-valid-url": { MCPTestSpy(toolNames: ["echo"]) },
            "https://beta.example.com/mcp": { MCPTestSpy(toolNames: ["broken"], listToolError: FlowDown.MCPError.connectionFailed) },
            "https://disabled.example.com/mcp": { MCPTestSpy(toolNames: ["hidden"]) },
        ])
        defer { fixture.tearDown() }

        let host = fixture.createServer(name: "Host Server", endpoint: "https://alpha.example.com/mcp", isEnabled: true)
        let fallback = fixture.createServer(name: "Fallback Server", endpoint: "not-a-valid-url", isEnabled: true)
        let failing = fixture.createServer(name: "Failing Server", endpoint: "https://beta.example.com/mcp", isEnabled: true)
        let disabled = fixture.createServer(name: "Disabled Server", endpoint: "https://disabled.example.com/mcp", isEnabled: false)

        _ = try await MCPTest.testConnection(host.id)
        _ = try await MCPTest.testConnection(fallback.id)
        await #expect(throws: (any Error).self) { _ = try await MCPTest.testConnection(failing.id) }
        _ = try await MCPTest.testConnection(disabled.id)

        let tools = await fixture.service.getAllTools()
        #expect(tools.contains { $0.serverID == host.id && $0.serverName == "alpha.example.com" && $0.name == "search" })
        #expect(tools.contains { $0.serverID == fallback.id && $0.serverName == fallback.id && $0.name == "echo" })
        #expect(!tools.contains { $0.serverID == failing.id } && !tools.contains { $0.serverID == disabled.id })
    }

    @Test
    func `getAllTools lists tools by server then name whatever the connection order`() async throws {
        let fixture = MCPServiceFixture(factories: [
            "https://zeta.example.com/mcp": { MCPTestSpy(toolNames: ["list_events", "add_event"]) },
            "https://alpha.example.com/mcp": { MCPTestSpy(toolNames: ["search", "fetch_page"]) },
        ])
        defer { fixture.tearDown() }

        let zeta = fixture.createServer(name: "Zeta Server", endpoint: "https://zeta.example.com/mcp", isEnabled: true)
        let alpha = fixture.createServer(name: "Alpha Server", endpoint: "https://alpha.example.com/mcp", isEnabled: true)
        _ = try await MCPTest.testConnection(zeta.id)
        _ = try await MCPTest.testConnection(alpha.id)

        let ids: Set<ModelContextServer.ID> = [zeta.id, alpha.id]
        let listing = await fixture.service.getAllTools().filter { ids.contains($0.serverID) }.map { "\($0.serverName)/\($0.name)" }
        #expect(listing == ["alpha.example.com/fetch_page", "alpha.example.com/search", "zeta.example.com/add_event", "zeta.example.com/list_events"])
    }

    @Test
    func `listServerTools wraps discovered tools and callTool requires a connection`() async throws {
        let fixture = MCPServiceFixture(factories: [
            "https://tools.example.com/mcp": { MCPTestSpy(toolNames: ["translate"], toolDescriptions: ["translate": "translate text"]) },
            "https://offline.example.com/mcp": { MCPTestSpy(connectError: FlowDown.MCPError.connectionFailed) },
        ])
        defer { fixture.tearDown() }

        let connected = fixture.createServer(name: "Connected Server", endpoint: "https://tools.example.com/mcp", isEnabled: true)
        let unconnected = fixture.createServer(name: "Unconnected Server", endpoint: "https://offline.example.com/mcp", isEnabled: true)
        _ = try await MCPTest.testConnection(connected.id)

        let tool = try #require(await fixture.service.listServerTools().first { $0.toolInfo.serverID == connected.id && $0.toolInfo.name == "translate" })
        #expect(tool.functionName == "translate" && tool.toolInfo.description == "translate text")
        await #expect(throws: FlowDown.MCPError.connectionFailed) { _ = try await fixture.service.callTool(name: "translate", from: unconnected.id) }
    }
}

struct MCPToolStrictSchemaTests {
    private let strictFalse: AnyCodingValue = .bool(false)

    @Test
    func strictSchemaNormalization_closesObjectsAndDefinitionsAndOmitsSkippedOptionals() async throws {
        let nested = try await strictParameters(for: ["type": "object", "properties": ["filter": ["type": "object", "properties": ["q": ["type": "string"]]]]])
        let filter = try object(in: nested, path: ["properties", "filter"])
        let query = try object(in: filter, path: ["properties", "q"])
        #expect(nested["additionalProperties"] == strictFalse && filter["additionalProperties"] == strictFalse && filter["required"] == ["q"])
        #expect(!query.keys.contains("additionalProperties"))

        let rootOpen = try await strictParameters(for: ["type": "object", "properties": ["name": ["type": "string"]], "required": ["name"], "additionalProperties": true])
        #expect(rootOpen["additionalProperties"] == strictFalse)

        let withDefs = try await strictParameters(for: [
            "type": "object", "properties": ["item": ["$ref": "#/$defs/Item"]], "required": ["item"],
            "$defs": ["Item": ["type": "object", "properties": ["name": ["type": "string"], "note": ["type": "string"]], "required": ["name"]]],
        ])
        let item = try object(in: withDefs, path: ["$defs", "Item"])
        #expect(item["additionalProperties"] == strictFalse && item["required"] == ["name", "note"])

        let tool = try await tool(for: [
            "type": "object",
            "properties": ["query": ["type": "string"], "limit": ["type": "integer"], "cursor": ["type": ["string", "null"]]],
            "required": ["query", "cursor"],
        ])
        #expect(tool.callArguments(from: #"{"query":"swift","limit":null,"cursor":null}"#) == ["query": .string("swift"), "cursor": .null])
    }

    private func tool(for inputSchema: Value) async throws -> MCPTool {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        return MCPTool(toolInfo: MCPToolInfo(name: "search", inputSchema: inputSchema, serverID: "strict-schema-server", serverName: "strict.example.com"), mcpService: .shared)
    }

    private func strictParameters(for inputSchema: Value) async throws -> [String: AnyCodingValue] {
        guard case let .function(_, _, parameters, strict) = try await tool(for: inputSchema).definition else {
            Issue.record("Expected a function tool definition.")
            return [:]
        }
        #expect(strict == true)
        return try #require(parameters)
    }

    private func object(in root: [String: AnyCodingValue], path: [String]) throws -> [String: AnyCodingValue] {
        var current = root
        for key in path {
            guard case let .object(next) = current[key] else { throw URLError(.cannotDecodeContentData) }
            current = next
        }
        return current
    }
}
