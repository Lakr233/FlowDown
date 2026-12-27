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
        #expect(!query.keys.contains("additionalProperties") && !query.keys.contains("required"))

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

    @Test
    func strictSchemaNormalization_wrapsOptionalEnumsAndRefsInAnyOfWithoutNullEnumTrap() async throws {
        let params = try await strictParameters(for: [
            "type": "object",
            "properties": [
                "mode": ["type": "string", "enum": ["fast", "deep"], "description": "Required mode"],
                "sort": ["type": "string", "enum": ["asc", "desc"], "description": "Sort direction"],
                "broken_enum": ["type": ["string", "null"], "enum": ["a", "b"], "description": "Broken nullable enum"],
                "filter": ["$ref": "#/$defs/Filter", "description": "Optional filter"],
            ],
            "required": ["mode", "broken_enum"],
            "$defs": [
                "Filter": ["type": "object", "properties": ["tag": ["type": "string"]]],
            ],
        ])
        #expect(params["required"] == .array([.string("broken_enum"), .string("filter"), .string("mode"), .string("sort")]))

        // Required enum stays direct without null.
        let mode = try object(in: params, path: ["properties", "mode"])
        #expect(mode["type"] == .string("string") && mode["enum"] == .array([.string("fast"), .string("deep")]) && mode["anyOf"] == nil)

        // Optional enum wraps in anyOf with description hoisted and no forbidden sibling keywords.
        let sort = try object(in: params, path: ["properties", "sort"])
        #expect(sort["type"] == nil && sort["enum"] == nil && sort["required"] == nil && sort["description"] == .string("Sort direction"))
        guard case let .array(sortBranches)? = sort["anyOf"], sortBranches.count == 2 else {
            Issue.record("Expected 2 anyOf branches for optional enum sort: \(sort)")
            return
        }
        #expect(sortBranches[0] == .object(["type": .string("string"), "enum": .array([.string("asc"), .string("desc")])]))
        #expect(sortBranches[1] == .object(["type": .string("null")]))

        // Pre-existing nullable enum with ["string", "null"] and non-null enum is also repaired into anyOf.
        let broken = try object(in: params, path: ["properties", "broken_enum"])
        #expect(broken["type"] == nil && broken["enum"] == nil && broken["description"] == .string("Broken nullable enum"))
        guard case let .array(brokenBranches)? = broken["anyOf"], brokenBranches.count == 2 else {
            Issue.record("Expected 2 anyOf branches for broken_enum: \(broken)")
            return
        }
        #expect(brokenBranches[0] == .object(["type": .string("string"), "enum": .array([.string("a"), .string("b")])]))
        #expect(brokenBranches[1] == .object(["type": .string("null")]))

        // Optional $ref hoists description onto anyOf wrapper so $ref branch has no sibling keywords.
        let filter = try object(in: params, path: ["properties", "filter"])
        #expect(filter["$ref"] == nil && filter["description"] == .string("Optional filter"))
        guard case let .array(filterBranches)? = filter["anyOf"], filterBranches.count == 2 else {
            Issue.record("Expected 2 anyOf branches for optional $ref: \(filter)")
            return
        }
        #expect(filterBranches[0] == .object(["$ref": .string("#/$defs/Filter")]))
        #expect(filterBranches[1] == .object(["type": .string("null")]))
    }

    @Test
    func strictSchemaNormalization_stripsRequiredRefSiblingsAndResetsEmptyObjectRequired() async throws {
        let params = try await strictParameters(for: [
            "type": "object",
            "properties": [
                "item": ["$ref": "#/$defs/Item", "description": "Required item ref", "title": "Item"],
                "empty_obj": ["type": "object", "required": ["ghost"]],
            ],
            "required": ["item", "empty_obj"],
            "$defs": [
                "Item": ["type": "object", "properties": ["id": ["type": "string"]], "required": ["id"]],
            ],
        ])

        let item = try object(in: params, path: ["properties", "item"])
        #expect(Set(item.keys) == ["$ref"])
        #expect(item["$ref"] == .string("#/$defs/Item"))

        let emptyObj = try object(in: params, path: ["properties", "empty_obj"])
        #expect(emptyObj["properties"] == .object([:]))
        #expect(emptyObj["required"] == .array([]))
        #expect(emptyObj["additionalProperties"] == strictFalse)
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
