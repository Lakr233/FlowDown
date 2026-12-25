import CryptoKit
import Foundation
import SQLite3
@testable import Storage
import class Storage.Attachment
import Testing

struct LegacySQLiteReaderTests {
    private static let baseDate = Date(timeIntervalSince1970: 1_765_000_000.25)

    /// A damaged database can have any number where a date or a duration was. `Int64` traps on their milliseconds.
    @Test
    func `numbers that no date has are not read as one`() throws {
        var handle: OpaquePointer?
        defer { sqlite3_close_v2(handle) }
        try #require(sqlite3_open_v2(":memory:", &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
        var prepared: OpaquePointer?
        defer { sqlite3_finalize(prepared) }
        let impossible = ["1e300", "-1e300", "9e999", "1e16", "9223372036854775807", "-9223372036854775808"]
        let possible = ["0", "-62135769600.0", "64092211200", "1765000000.25"]
        try #require(sqlite3_prepare_v2(handle, "SELECT " + (impossible + possible).joined(separator: ", "), -1, &prepared, nil) == SQLITE_OK)
        let statement = try #require(prepared)
        try #require(sqlite3_step(statement) == SQLITE_ROW)
        for index in impossible.indices {
            #expect(LegacySQLiteReader.optionalDate(statement, Int32(index)) == nil)
            #expect(LegacySQLiteReader.columnDouble(statement, Int32(index), default: 7) == 7)
        }
        for (index, text) in possible.enumerated() {
            let column = Int32(impossible.count + index)
            #expect(LegacySQLiteReader.optionalDate(statement, column)?.timeIntervalSince1970 == Double(text))
            #expect(LegacySQLiteReader.columnDouble(statement, column, default: 7) == Double(text))
        }

        #expect(LegacyConversationConverter.thinkingMilliseconds(1e300) == nil && LegacyConversationConverter.thinkingMilliseconds(1.5) == 1500)
        for seconds in [1e300, -1e300, .infinity, -.infinity, .nan] {
            let ms = ConversationTimestamp.milliseconds(of: Date(timeIntervalSince1970: seconds))
            #expect(abs(ms) == 1_000_000_000_000_000_000)
            var status = Message.WebSearchStatus()
            status.currentQueryBeginDate = Date(timeIntervalSince1970: seconds)
            status.proccessProgress = seconds
            guard case let .object(fields) = LegacyConversationConverter.Builder.webSearchJSON(status) else {
                Issue.record("not an object")
                continue
            }
            #expect(fields["proccessProgressPermille"] == .int(0) && fields["currentQueryBeginDate"] == .int(ms))
        }
        #expect(ConversationTimestamp.milliseconds(of: Self.baseDate) == 1_765_000_000_250)
    }

    // MARK: Helpers

    private static func sha256(of url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func directoryDigests(of dir: URL) throws -> [String: String] {
        let fm = FileManager.default
        let names = try fm.contentsOfDirectory(atPath: dir.path).sorted()
        var result: [String: String] = [:]
        for name in names {
            result[name] = try sha256(of: dir.appendingPathComponent(name))
        }
        return result
    }

    private static func execSQLite(_ statements: [String], at dbURL: URL) throws {
        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(dbURL.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        guard rc == SQLITE_OK, let db = handle else {
            let msg = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "code \(rc)"
            if let handle { sqlite3_close_v2(handle) }
            throw NSError(domain: "LegacySQLiteReaderTests", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: msg])
        }
        defer { sqlite3_close_v2(db) }
        for sql in statements {
            var errmsg: UnsafeMutablePointer<CChar>?
            let execRC = sqlite3_exec(db, sql, nil, nil, &errmsg)
            if execRC != SQLITE_OK {
                let msg = errmsg.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(db))
                if let errmsg { sqlite3_free(errmsg) }
                throw NSError(domain: "LegacySQLiteReaderTests", code: Int(execRC), userInfo: [NSLocalizedDescriptionKey: "\(sql): \(msg)"])
            }
        }
    }

    private static func seedRichV8Database(in dir: URL) throws -> (
        convActiveId: String,
        convRemovedId: String,
        convUpperId: String,
        msgUserId: String,
        msgAssistantId: String,
        msgWebSearchId: String,
        msgToolId: String,
        msgRemovedId: String,
        att1Id: String,
        att2Id: String,
        model1Id: String,
        model2Id: String,
        modelRemovedId: String,
        mcp1Id: String,
        mcpRemovedId: String,
        tpl1Id: String,
        tpl2Id: String,
        tplRemovedId: String,
    ) {
        let seeder = try SQLiteTestSeeder(databaseDir: dir)
        defer { seeder.close() }

        let model1Id = "11111111-1111-4111-8111-111111111111"
        let model2Id = "22222222-2222-4222-8222-222222222222"
        let modelRemovedId = "33333333-3333-4333-8333-333333333333"
        let mcp1Id = "44444444-4444-4444-8444-444444444444"
        let mcpRemovedId = "55555555-5555-4555-8555-555555555555"
        let tpl1Id = "66666666-6666-4666-8666-666666666666"
        let tpl2Id = "77777777-7777-4777-8777-777777777777"
        let tplRemovedId = "88888888-8888-4888-8888-888888888888"

        let convActiveId = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
        let convRemovedId = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"
        let convUpperId = "CCCCCCCC-CCCC-4CCC-8CCC-CCCCCCCCCCCC"

        let msgUserId = "a1111111-1111-4111-8111-111111111111"
        let msgAssistantId = "a2222222-2222-4222-8222-222222222222"
        let msgWebSearchId = "a3333333-3333-4333-8333-333333333333"
        let msgToolId = "a4444444-4444-4444-8444-444444444444"
        let msgRemovedId = "a5555555-5555-4555-8555-555555555555"
        let att1Id = "d1111111-1111-4111-8111-111111111111"
        let att2Id = "d2222222-2222-4222-8222-222222222222"

        let model1 = CloudModel(
            deviceId: "dev-a",
            objectId: model1Id,
            model_identifier: "gpt-4.1",
            model_list_endpoint: "https://api.example.com/v1/models",
            creation: baseDate.addingTimeInterval(10),
            endpoint: "https://api.example.com/v1/responses",
            token: "test-token-alpha",
            headers: ["X-Custom": "alpha", "X-Title": "FlowDown"],
            bodyFields: "{\"temperature\":0.3}",
            context: .long_200k,
            capabilities: [.visual, .tool, .preservedThinking],
            comment: "Responses API model",
            name: "Alpha Responses",
            response_format: .responses,
        )
        model1.update(\.modified, to: baseDate.addingTimeInterval(15))
        try seeder.insert(model1)

        let model2 = CloudModel(
            deviceId: "dev-a",
            objectId: model2Id,
            model_identifier: "claude-sonnet",
            creation: baseDate.addingTimeInterval(20),
            endpoint: "https://chat.example.org/v1/chat/completions",
            token: "",
            headers: [:],
            bodyFields: "",
            context: .medium_64k,
            capabilities: [.auditory, .developerRole],
            comment: "Keyless gateway",
            name: "Beta Chat",
            response_format: .chatCompletions,
        )
        model2.update(\.modified, to: baseDate.addingTimeInterval(25))
        try seeder.insert(model2)

        let modelRemoved = CloudModel(
            deviceId: "dev-a",
            objectId: modelRemovedId,
            model_identifier: "z-removed-model",
            creation: baseDate.addingTimeInterval(30),
            endpoint: "https://removed.example.com/v1/chat/completions",
            token: "removed-tok",
            name: "Removed",
        )
        modelRemoved.update(\.removed, to: true)
        modelRemoved.update(\.modified, to: baseDate.addingTimeInterval(35))
        try seeder.insert(modelRemoved)

        let mcp1 = ModelContextServer(
            name: "Docs MCP",
            comment: "Read docs",
            type: .http,
            endpoint: "https://mcp.example.com/sse",
            header: "Authorization: Bearer mcp-alpha",
            timeout: 45,
            isEnabled: true,
            toolsEnabled: .init(value: ["search": true, "fetch": false]),
            resourcesEnabled: .init(value: ["kb": true]),
            templateEnabled: .init(value: ["summary": true]),
            lastConnected: baseDate.addingTimeInterval(42),
            connectionStatus: .connected,
            capabilities: .init(["tools", "resources"]),
        )
        mcp1.update(\.objectId, to: mcp1Id)
        mcp1.update(\.deviceId, to: "dev-a")
        mcp1.update(\.creation, to: baseDate.addingTimeInterval(40))
        mcp1.update(\.modified, to: baseDate.addingTimeInterval(45))
        try seeder.insert(mcp1)

        let mcpRemoved = ModelContextServer(name: "Old MCP", endpoint: "https://old-mcp.example.com")
        mcpRemoved.update(\.objectId, to: mcpRemovedId)
        mcpRemoved.update(\.deviceId, to: "dev-a")
        mcpRemoved.update(\.creation, to: baseDate.addingTimeInterval(50))
        mcpRemoved.update(\.modified, to: baseDate.addingTimeInterval(55))
        mcpRemoved.update(\.removed, to: true)
        try seeder.insert(mcpRemoved)

        let tpl1 = ChatTemplateRecord(
            deviceId: "dev-a",
            objectId: tpl1Id,
            name: "Second By Sort",
            avatar: Data([0x89, 0x50, 0x4E, 0x47]),
            prompt: "Be thorough.",
            inheritApplicationPrompt: false,
            sortIndex: 2.0,
            creation: baseDate.addingTimeInterval(60),
        )
        tpl1.markModified(baseDate.addingTimeInterval(65))
        try seeder.insert(tpl1)

        let tpl2 = ChatTemplateRecord(
            deviceId: "dev-a",
            objectId: tpl2Id,
            name: "First By Sort",
            avatar: Data(),
            prompt: "Be brief.",
            inheritApplicationPrompt: true,
            sortIndex: 1.0,
            creation: baseDate.addingTimeInterval(70),
        )
        tpl2.markModified(baseDate.addingTimeInterval(75))
        try seeder.insert(tpl2)

        let tplRemoved = ChatTemplateRecord(
            deviceId: "dev-a",
            objectId: tplRemovedId,
            name: "Removed Tpl",
            prompt: "Gone",
            sortIndex: 0.0,
            creation: baseDate.addingTimeInterval(80),
        )
        tplRemoved.update(\.removed, to: true)
        tplRemoved.markModified(baseDate.addingTimeInterval(85))
        try seeder.insert(tplRemoved)

        let convActive = Conversation(deviceId: "dev-a")
        convActive.update(\.objectId, to: convActiveId)
        convActive.update(\.title, to: "Rich V8 Thread")
        convActive.update(\.creation, to: baseDate.addingTimeInterval(100))
        convActive.update(\.modified, to: baseDate.addingTimeInterval(200))
        convActive.update(\.icon, to: Data([0xFF, 0xD8, 0xFF, 0xE0]))
        convActive.update(\.isFavorite, to: true)
        convActive.update(\.shouldAutoRename, to: false)
        convActive.update(\.modelId, to: model1Id)
        try seeder.insert(convActive)

        let convRemoved = Conversation(deviceId: "dev-a")
        convRemoved.update(\.objectId, to: convRemovedId)
        convRemoved.update(\.title, to: "Deleted Thread")
        convRemoved.update(\.creation, to: baseDate.addingTimeInterval(90))
        convRemoved.update(\.modified, to: baseDate.addingTimeInterval(95))
        convRemoved.update(\.removed, to: true)
        try seeder.insert(convRemoved)

        let convUpper = Conversation(deviceId: "dev-a")
        convUpper.update(\.objectId, to: convUpperId)
        convUpper.update(\.title, to: "Uppercase UUID Thread")
        convUpper.update(\.creation, to: baseDate.addingTimeInterval(120))
        convUpper.update(\.modified, to: baseDate.addingTimeInterval(130))
        try seeder.insert(convUpper)

        let msgUser = Message(deviceId: "dev-a")
        msgUser.update(\.objectId, to: msgUserId)
        msgUser.update(\.conversationId, to: convActiveId)
        msgUser.update(\.creation, to: baseDate.addingTimeInterval(101))
        msgUser.update(\.modified, to: baseDate.addingTimeInterval(102))
        msgUser.update(\.role, to: .user)
        msgUser.update(\.document, to: "Hello\0with-embedded-nul and emoji")
        try seeder.insert(msgUser)

        var searchStatus = Message.WebSearchStatus()
        searchStatus.id = UUID(uuidString: "99999999-9999-4999-8999-999999999999")!
        searchStatus.queries = ["sqlite immutable uri", "wal snapshot"]
        searchStatus.currentQuery = 1
        searchStatus.currentQueryBeginDate = Date(timeIntervalSince1970: 1_765_000_105.5)
        searchStatus.numberOfWebsites = 2
        searchStatus.numberOfResults = 2
        searchStatus.proccessProgress = 1.0
        searchStatus.searchResults = [
            .init(title: "SQLite URI", url: URL(string: "https://sqlite.org/uri.html")!),
            .init(title: "WAL Mode", url: URL(string: "https://sqlite.org/wal.html")!),
        ]

        let msgWeb = Message(deviceId: "dev-a")
        msgWeb.update(\.objectId, to: msgWebSearchId)
        msgWeb.update(\.conversationId, to: convActiveId)
        msgWeb.update(\.creation, to: baseDate.addingTimeInterval(105))
        msgWeb.update(\.modified, to: baseDate.addingTimeInterval(106))
        msgWeb.update(\.role, to: .webSearch)
        msgWeb.update(\.webSearchStatus, to: searchStatus)
        try seeder.insert(msgWeb)

        var toolStatus = Message.ToolStatus(name: "fetch_doc", state: 1, message: "OK")
        toolStatus.id = UUID(uuidString: "88888888-8888-4888-8888-888888888881")!
        let toolMeta = Data("{\"tool_call_group\":\"grp-1\",\"tool_call_index\":0,\"tool_request\":{\"id\":\"call_1\",\"name\":\"fetch_doc\",\"args\":\"{}\"},\"model_output\":\"done\"}".utf8)
        let msgTool = Message(deviceId: "dev-a")
        msgTool.update(\.objectId, to: msgToolId)
        msgTool.update(\.conversationId, to: convActiveId)
        msgTool.update(\.creation, to: baseDate.addingTimeInterval(107))
        msgTool.update(\.modified, to: baseDate.addingTimeInterval(108))
        msgTool.update(\.role, to: .toolHint)
        msgTool.update(\.toolStatus, to: toolStatus)
        msgTool.update(\.document, to: "Tool done")
        msgTool.update(\.metadata, to: toolMeta)
        try seeder.insert(msgTool)

        let assistantMeta = Data("{\"model_id\":\"\(model1Id)\",\"previous_versions\":[{\"id\":\"pv-1\",\"document\":\"Draft 1\",\"reasoningContent\":\"Think 1\",\"thinkingDuration\":1.5,\"version_created_at\":1765000109}]}".utf8)
        let msgAssistant = Message(deviceId: "dev-a")
        msgAssistant.update(\.objectId, to: msgAssistantId)
        msgAssistant.update(\.conversationId, to: convActiveId)
        msgAssistant.update(\.creation, to: baseDate.addingTimeInterval(110))
        msgAssistant.update(\.modified, to: baseDate.addingTimeInterval(112))
        msgAssistant.update(\.role, to: .assistant)
        msgAssistant.update(\.thinkingDuration, to: 2.75)
        msgAssistant.update(\.reasoningContent, to: "Step 1 -> Step 2")
        msgAssistant.update(\.isThinkingFold, to: true)
        msgAssistant.update(\.document, to: "Final answer")
        msgAssistant.update(\.metadata, to: assistantMeta)
        try seeder.insert(msgAssistant)

        let msgRemoved = Message(deviceId: "dev-a")
        msgRemoved.update(\.objectId, to: msgRemovedId)
        msgRemoved.update(\.conversationId, to: convActiveId)
        msgRemoved.update(\.creation, to: baseDate.addingTimeInterval(115))
        msgRemoved.update(\.modified, to: baseDate.addingTimeInterval(116))
        msgRemoved.update(\.role, to: .user)
        msgRemoved.update(\.document, to: "Deleted message")
        msgRemoved.update(\.removed, to: true)
        try seeder.insert(msgRemoved)

        // Two attachments with identical creation time so SQLite rowid tie-breaking is exercised.
        let att1 = Attachment(deviceId: "dev-a")
        att1.update(\.objectId, to: att1Id)
        att1.update(\.messageId, to: msgUserId)
        att1.update(\.type, to: "image")
        att1.update(\.name, to: "first.png")
        att1.update(\.storageSuffix, to: "png")
        att1.update(\.data, to: Data(repeating: 0xAA, count: 1024))
        att1.update(\.previewImageData, to: Data([0x01, 0x02, 0x03]))
        att1.update(\.imageRepresentation, to: Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A]))
        att1.update(\.creation, to: baseDate.addingTimeInterval(101))
        att1.update(\.modified, to: baseDate.addingTimeInterval(101))
        try seeder.insert(att1)

        let att2 = Attachment(deviceId: "dev-a")
        att2.update(\.objectId, to: att2Id)
        att2.update(\.messageId, to: msgUserId)
        att2.update(\.type, to: "text")
        att2.update(\.name, to: "notes.txt")
        att2.update(\.storageSuffix, to: "txt")
        att2.update(\.representedDocument, to: "Attachment text payload")
        att2.update(\.creation, to: baseDate.addingTimeInterval(101))
        att2.update(\.modified, to: baseDate.addingTimeInterval(101))
        try seeder.insert(att2)

        let upperMsg = Message(deviceId: "dev-a")
        upperMsg.update(\.objectId, to: "E1111111-1111-4111-8111-111111111111")
        upperMsg.update(\.conversationId, to: convUpperId)
        upperMsg.update(\.creation, to: baseDate.addingTimeInterval(121))
        upperMsg.update(\.modified, to: baseDate.addingTimeInterval(121))
        upperMsg.update(\.role, to: .user)
        upperMsg.update(\.document, to: "Case insensitive lookup")
        try seeder.insert(upperMsg)

        return (
            convActiveId, convRemovedId, convUpperId,
            msgUserId, msgAssistantId, msgWebSearchId, msgToolId, msgRemovedId,
            att1Id, att2Id,
            model1Id, model2Id, modelRemovedId,
            mcp1Id, mcpRemovedId,
            tpl1Id, tpl2Id, tplRemovedId,
        )
    }

    // MARK: 1. Absent Database (Fresh 6.0 Install)

    @Test
    func `absent database creates zero files and returns empty results`() throws {
        try StorageTestSupport.withTemporaryDirectory { root in
            let absentDir = root.appendingPathComponent("NeverCreated.db", isDirectory: true)
            let reader = LegacySQLiteReader(databaseDir: absentDir)
            #expect(!reader.hasBackingDatabase)
            #expect(!reader.isOpen)
            #expect(try reader.legacyAllCloudModels().isEmpty)
            #expect(try reader.legacyAllMCPServers().isEmpty)
            #expect(try reader.legacyAllChatTemplates().isEmpty)
            #expect(try reader.legacyAllConversationSummaries().isEmpty)
            #expect(try reader.legacyConversationIdentifiers().isEmpty)
            #expect(try reader.legacyConversationSnapshot(identifier: "any") == nil)
            let lookup = try reader.legacyModelLookup(localModels: ["mlx-1": "Qwen"])
            #expect(lookup("mlx-1")?.provider == LegacyModelInfo.localProvider)
            #expect(lookup("missing") == nil)
            #expect(reader.legacyConversationLowerIds(forMessageLowerIds: ["a"]).isEmpty)
            #expect(reader.legacyMessageLowerIds(forAttachmentLowerIds: ["b"]).isEmpty)
            #expect(reader.conversationList().isEmpty)
            #expect(reader.conversationWith(identifier: "any") == nil)
            #expect(try reader.conversationActiveIdentifiers().isEmpty)
            let split = try reader.conversationIdentifiersByRemoval()
            #expect(split.active.isEmpty && split.removed.isEmpty)
            #expect(reader.listMessages(within: "any").isEmpty)
            #expect(reader.attachment(for: "any").isEmpty)
            #expect(reader.cloudModelList().isEmpty)
            #expect(reader.cloudModel(with: "any") == nil)
            #expect(reader.modelContextServerList().isEmpty)
            #expect(reader.modelContextServerWith("any") == nil)
            #expect(reader.templateList().isEmpty)
            #expect(reader.template(with: "any") == nil)
            #expect(try reader.inferredSchemaVersion() == nil)
            #expect(!FileManager.default.fileExists(atPath: absentDir.path))
        }
    }

    // MARK: 2. Full V8 Read-Only Queries + Immutable Zero-Mutation Guarantee

    @Test
    func `V8 database reads all migration queries, overlays, and converted bytes without mutating disk`() throws {
        try StorageTestSupport.withTemporaryDirectory { root in
            let seedDir = root.appendingPathComponent("SeedV8", isDirectory: true)
            let cleanDir = root.appendingPathComponent("Clean V8 #?% Dir", isDirectory: true)
            try FileManager.default.createDirectory(at: seedDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: cleanDir, withIntermediateDirectories: true)

            let ids = try Self.seedRichV8Database(in: seedDir)
            try Self.execSQLite(["PRAGMA wal_checkpoint(TRUNCATE)", "PRAGMA journal_mode = DELETE"], at: seedDir.appendingPathComponent("database.db"))
            try FileManager.default.copyItem(
                at: seedDir.appendingPathComponent("database.db"),
                to: cleanDir.appendingPathComponent("database.db"),
            )

            // Make cleanDir read-only (0o555) to prove Path A (`immutable=1`) works even on read-only folders.
            let beforeDigests = try Self.directoryDigests(of: cleanDir)
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: cleanDir.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cleanDir.path) }

            let reader = LegacySQLiteReader(databaseDir: cleanDir)
            defer { reader.close() }

            #expect(reader.hasBackingDatabase)
            #expect(try reader.inferredSchemaVersion() == 8)
            #expect(!reader.usedSnapshotCopy)

            // 1. Small-file migration queries
            let allModels = try reader.legacyAllCloudModels()
            #expect(allModels.count == 3)
            let m1 = try #require(allModels.first(where: { $0.objectId == ids.model1Id }))
            #expect(m1.model_identifier == "gpt-4.1" && m1.response_format == .responses && m1.context == .long_200k)
            #expect(m1.headers == ["X-Custom": "alpha", "X-Title": "FlowDown"] && m1.capabilities == [.visual, .tool, .preservedThinking])
            #expect(m1.bodyFields == "{\"temperature\":0.3}" && m1.name == "Alpha Responses" && !m1.removed)
            #expect(allModels.first(where: { $0.objectId == ids.modelRemovedId })?.removed == true)

            let allMCPs = try reader.legacyAllMCPServers()
            #expect(allMCPs.count == 2)
            let mcp1 = try #require(allMCPs.first(where: { $0.objectId == ids.mcp1Id }))
            #expect(mcp1.name == "Docs MCP" && mcp1.header == "Authorization: Bearer mcp-alpha" && mcp1.timeout == 45)
            #expect(mcp1.toolsEnabled.value == ["search": true, "fetch": false] && mcp1.capabilities.array == ["tools", "resources"])

            let allTemplates = try reader.legacyAllChatTemplates()
            #expect(allTemplates.count == 3)
            #expect(allTemplates.first(where: { $0.objectId == ids.tpl1Id })?.avatar == Data([0x89, 0x50, 0x4E, 0x47]))

            // 2. Conversation summaries & identifiers
            let summaries = try reader.legacyAllConversationSummaries()
            #expect(summaries.count == 3)
            #expect(Set(try reader.legacyConversationIdentifiers()) == Set([ids.convActiveId, ids.convRemovedId, ids.convUpperId]))

            // 3. Model lookup (including local models & case-insensitive resolution)
            let sqliteLookup = try reader.legacyModelLookup(localModels: ["local-1": "Qwen-0.8B"])
            #expect(sqliteLookup(ids.model1Id) == LegacyModelInfo(model: "gpt-4.1", provider: "api.example.com", api: "openai-responses"))
            #expect(sqliteLookup(ids.model1Id.uppercased()) == LegacyModelInfo(model: "gpt-4.1", provider: "api.example.com", api: "openai-responses"))
            #expect(sqliteLookup(ids.model2Id) == LegacyModelInfo(model: "claude-sonnet", provider: "chat.example.org", api: "openai-completions"))
            #expect(sqliteLookup("local-1") == LegacyModelInfo(model: "Qwen-0.8B", provider: LegacyModelInfo.localProvider, api: ""))
            #expect(sqliteLookup("unknown") == nil)

            // 4. Snapshots + deterministic .fdconv conversion (including lowercase lookup of uppercase UUID & embedded NUL)
            let activeSnap = try #require(try reader.legacyConversationSnapshot(identifier: ids.convActiveId))
            #expect(activeSnap.conversation.title == "Rich V8 Thread" && activeSnap.conversation.isFavorite && !activeSnap.conversation.shouldAutoRename)
            #expect(activeSnap.messages.count == 5)
            let userMsgRow = try #require(activeSnap.messages.first(where: { $0.objectId == ids.msgUserId }))
            #expect(userMsgRow.document == "Hello\0with-embedded-nul and emoji")
            let webMsgRow = try #require(activeSnap.messages.first(where: { $0.objectId == ids.msgWebSearchId }))
            #expect(webMsgRow.webSearchStatus.queries == ["sqlite immutable uri", "wal snapshot"] && webMsgRow.webSearchStatus.searchResults.count == 2)
            #expect(activeSnap.attachments.map(\.objectId) == [ids.att1Id, ids.att2Id])
            #expect(activeSnap.attachments[0].rowId < activeSnap.attachments[1].rowId)
            let activeConv1 = try LegacyConversationConverter.convert(activeSnap, models: sqliteLookup)
            let activeConv2 = try LegacyConversationConverter.convert(activeSnap, models: sqliteLookup)
            #expect(!activeConv1.isDeleted && activeConv1.jsonl == activeConv2.jsonl && activeConv1.attachments == activeConv2.attachments)

            let removedSnap = try #require(try reader.legacyConversationSnapshot(identifier: ids.convRemovedId))
            let removedConv = try LegacyConversationConverter.convert(removedSnap, models: sqliteLookup)
            #expect(removedConv.isDeleted)

            let upperExact = try #require(try reader.legacyConversationSnapshot(identifier: ids.convUpperId))
            let upperLower = try #require(try reader.legacyConversationSnapshot(identifier: ids.convUpperId.lowercased()))
            #expect(upperExact.conversation == upperLower.conversation && upperExact.messages == upperLower.messages && upperExact.attachments == upperLower.attachments)
            #expect(try reader.legacyConversationSnapshot(identifier: "does-not-exist") == nil)

            // 5. Reverse CloudKit deletion lookups
            #expect(reader.legacyConversationLowerIds(forMessageLowerIds: [ids.msgUserId.lowercased(), ids.msgRemovedId.lowercased()]) == [ids.convActiveId.lowercased()])
            #expect(reader.legacyMessageLowerIds(forAttachmentLowerIds: [ids.att1Id.lowercased(), ids.att2Id.lowercased()]) == [ids.msgUserId.lowercased()])

            // 6. Overlay & fallback helpers (exact order and fields)
            #expect(reader.conversationList().map(\.objectId) == [ids.convUpperId, ids.convActiveId])
            #expect(reader.conversationWith(identifier: ids.convActiveId)?.title == "Rich V8 Thread")
            #expect(reader.conversationWith(identifier: ids.convRemovedId) == nil)
            #expect(try reader.conversationActiveIdentifiers() == Set([ids.convActiveId, ids.convUpperId]))
            let rSplit = try reader.conversationIdentifiersByRemoval()
            #expect(rSplit.active == Set([ids.convActiveId, ids.convUpperId]) && rSplit.removed == Set([ids.convRemovedId]))

            #expect(reader.listMessages(within: ids.convActiveId).map(\.objectId) == [ids.msgUserId, ids.msgWebSearchId, ids.msgToolId, ids.msgAssistantId])
            let rAtts = reader.attachment(for: ids.msgUserId)
            #expect(rAtts.map(\.objectId) == [ids.att1Id, ids.att2Id])
            #expect(rAtts[0].imageRepresentation == Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A]))
            #expect(rAtts[0].previewImageData == Data([0x01, 0x02, 0x03]))
            #expect(rAtts[1].representedDocument == "Attachment text payload")
            #expect(rAtts.allSatisfy { $0.data.isEmpty })

            #expect(Set(reader.cloudModelList().map(\.objectId)) == Set([ids.model1Id, ids.model2Id]))
            #expect(reader.cloudModel(with: ids.model1Id)?.name == "Alpha Responses")
            #expect(reader.cloudModel(with: ids.modelRemovedId) == nil)

            #expect(reader.modelContextServerList().map(\.objectId) == [ids.mcp1Id])
            let rMCP = try #require(reader.modelContextServerWith(ids.mcp1Id))
            #expect(rMCP.name == "Docs MCP" && rMCP.header == "Authorization: Bearer mcp-alpha" && rMCP.lastConnected == Self.baseDate.addingTimeInterval(42) && rMCP.connectionStatus == .connected && rMCP.capabilities == .init(["tools", "resources"]) && rMCP.toolsEnabled == .init(value: ["search": true, "fetch": false]))
            #expect(reader.modelContextServerWith(ids.mcpRemovedId) == nil)

            #expect(reader.templateList().map(\.objectId) == [ids.tpl2Id, ids.tpl1Id])
            #expect(reader.template(with: ids.tpl1Id)?.name == "Second By Sort")
            #expect(reader.template(with: ids.tplRemovedId) == nil)

            // 7. Zero mutation & zero sidecars in original folder
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cleanDir.path)
            #expect(try Self.directoryDigests(of: cleanDir) == beforeDigests)
            #expect(try FileManager.default.contentsOfDirectory(atPath: cleanDir.path).sorted() == ["database.db"])
        }
    }

    // MARK: 3. V1 Database In-Memory Read-Only Support (Zero Writes)

    @Test
    func `V1 legacy database reads deterministically in memory without modifying file`() throws {
        try StorageTestSupport.withTemporaryDirectory { root in
            let v1Dir = root.appendingPathComponent("V1Legacy", isDirectory: true)
            try FileManager.default.createDirectory(at: v1Dir, withIntermediateDirectories: true)
            let dbURL = v1Dir.appendingPathComponent("database.db")

            do {
                let seeder = try SQLiteTestSeeder(databaseDir: v1Dir, version: .v1)
                defer { seeder.close() }

                try seeder.insertV1CloudModel(
                    id: "v1-model-id",
                    modelIdentifier: "gpt-4-turbo",
                    creation: Self.baseDate,
                    endpoint: "https://v1.example.com/v1/chat/completions",
                    token: "v1-tok",
                    headers: ["X-V1": "yes"],
                    capabilities: [.visual],
                    comment: "V1 model",
                )
                try seeder.insertV1MCPServer(
                    id: "v1-mcp-id",
                    name: "V1 MCP",
                    endpoint: "https://v1-mcp.example.com",
                    header: "Bearer v1-mcp",
                    toolsEnabled: ["ping": true],
                    capabilities: ["tools"],
                )
                try seeder.insertV1Conversation(
                    id: 42,
                    title: "Ancient V1 Chat",
                    creation: Self.baseDate.addingTimeInterval(100),
                    isFavorite: true,
                    shouldAutoRename: false,
                )
                try seeder.insertV1Message(id: 101, conversationId: 42, creation: Self.baseDate.addingTimeInterval(105), role: .user, document: "V1 question")
                try seeder.insertV1Message(id: 102, conversationId: 42, creation: Self.baseDate.addingTimeInterval(110), role: .assistant, document: "V1 answer")
                // Orphan message belonging to non-existent conversation 999 must not leak into conv 42.
                try seeder.insertV1Message(id: 103, conversationId: 999, creation: Self.baseDate.addingTimeInterval(112), role: .user, document: "Orphan")
                try seeder.insertV1Attachment(id: 7, messageId: 101, type: "text", name: "first.txt", storageSuffix: "txt", representedDocument: "First V1 doc")
                try seeder.insertV1Attachment(id: 9, messageId: 101, type: "image", name: "second.png", storageSuffix: "png", imageRepresentation: Data([0x89, 0x50, 0x4E, 0x47]))
                try seeder.insertV1Memory(content: "V1 memory ignored")
            }

            try Self.execSQLite(["PRAGMA wal_checkpoint(TRUNCATE)", "PRAGMA journal_mode = DELETE"], at: dbURL)
            // Remove any leftover wal/shm if present
            try? FileManager.default.removeItem(atPath: dbURL.path + "-wal")
            try? FileManager.default.removeItem(atPath: dbURL.path + "-shm")
            let beforeDigests = try Self.directoryDigests(of: v1Dir)

            let reader1 = LegacySQLiteReader(databaseDir: v1Dir)
            let reader2 = LegacySQLiteReader(databaseDir: v1Dir)
            defer {
                reader1.close()
                reader2.close()
            }

            #expect(try reader1.inferredSchemaVersion() == 1)
            #expect(try reader1.legacyAllChatTemplates().isEmpty)

            let models = try reader1.legacyAllCloudModels()
            #expect(models.count == 1)
            #expect(models[0].objectId == "v1-model-id")
            #expect(models[0].model_identifier == "gpt-4-turbo")
            #expect(models[0].headers == ["X-V1": "yes"])
            #expect(models[0].capabilities == [.visual])
            #expect(models[0].response_format == .chatCompletions)
            #expect(models[0].bodyFields.isEmpty)

            let mcps = try reader1.legacyAllMCPServers()
            #expect(mcps.count == 1)
            #expect(mcps[0].objectId == "v1-mcp-id")
            #expect(mcps[0].header == "Bearer v1-mcp")
            #expect(mcps[0].toolsEnabled.value == ["ping": true])
            #expect(mcps[0].creation == Date(timeIntervalSince1970: 0))

            let summaries1 = try reader1.legacyAllConversationSummaries()
            let summaries2 = try reader2.legacyAllConversationSummaries()
            #expect(summaries1 == summaries2)
            #expect(summaries1.count == 1)
            let convUUID = summaries1[0].objectId
            #expect(UUID(uuidString: convUUID) != nil)
            #expect(summaries1[0].title == "Ancient V1 Chat")
            #expect(try reader1.legacyConversationIdentifiers() == [convUUID])

            // Deterministic conversion across two independent readers + case-insensitive lookup.
            let snap1 = try #require(try reader1.legacyConversationSnapshot(identifier: convUUID))
            let snap2 = try #require(try reader2.legacyConversationSnapshot(identifier: convUUID.lowercased()))
            #expect(snap1.conversation == snap2.conversation)
            #expect(snap1.messages == snap2.messages)
            #expect(snap1.attachments == snap2.attachments)
            #expect(snap1.messages.count == 2)
            #expect(snap1.attachments.count == 2)
            #expect(snap1.attachments[0].name == "first.txt")
            #expect(snap1.attachments[1].name == "second.png")
            // V1 attachments step by +0.1s from parent message creation matching MigrationV1ToV2.
            let msg1Creation = try #require(snap1.messages.first(where: { $0.role == "user" })).creation
            #expect(abs(snap1.attachments[0].creation.timeIntervalSince(msg1Creation)) < 0.0001)
            #expect(abs(snap1.attachments[1].creation.timeIntervalSince(msg1Creation) - 0.1) < 0.0001)

            let conv1 = try LegacyConversationConverter.convert(snap1, models: try reader1.legacyModelLookup())
            let conv2 = try LegacyConversationConverter.convert(snap2, models: try reader2.legacyModelLookup())
            #expect(conv1.jsonl == conv2.jsonl)
            #expect(conv1.attachments == conv2.attachments)

            // Overlay helpers work on V1 too.
            #expect(reader1.conversationList().map(\.objectId) == [convUUID])
            #expect(reader1.conversationWith(identifier: convUUID)?.isFavorite == true)
            let v1Msgs = reader1.listMessages(within: convUUID)
            #expect(v1Msgs.map(\.document) == ["V1 question", "V1 answer"])
            #expect(reader1.attachment(for: v1Msgs[0].objectId).map(\.name) == ["first.txt", "second.png"])

            // Original V1 database is byte-for-byte untouched with zero sidecars.
            #expect(try Self.directoryDigests(of: v1Dir) == beforeDigests)
            #expect(try FileManager.default.contentsOfDirectory(atPath: v1Dir.path).sorted() == ["database.db"])
        }
    }

    // MARK: 4. V2, V3, V4 (bodyFields & legacy body_fields), V5, V6, V7 Schema Compatibility

    @Test
    func `V2 through V7 historical schemas with missing columns and post-V4 optional tables read cleanly`() throws {
        try StorageTestSupport.withTemporaryDirectory { root in
            // V2: missing Message.metadata, missing CloudModel.bodyFields / response_format / name, missing ChatTemplate.
            let v2Dir = root.appendingPathComponent("V2DB", isDirectory: true)
            try FileManager.default.createDirectory(at: v2Dir, withIntermediateDirectories: true)
            let v2DB = v2Dir.appendingPathComponent("database.db")
            try Self.execSQLite([
                "PRAGMA user_version = 2",
                """
                CREATE TABLE Conversation (
                    objectId TEXT NOT NULL UNIQUE, deviceId TEXT NOT NULL, title TEXT NOT NULL DEFAULT '',
                    creation REAL NOT NULL, icon BLOB NOT NULL DEFAULT X'', isFavorite INTEGER NOT NULL DEFAULT 0,
                    shouldAutoRename INTEGER NOT NULL DEFAULT 1, modelId TEXT, removed INTEGER DEFAULT 0, modified REAL NOT NULL
                )
                """,
                """
                CREATE TABLE Message (
                    objectId TEXT NOT NULL UNIQUE, deviceId TEXT NOT NULL, conversationId TEXT NOT NULL,
                    creation REAL NOT NULL, role TEXT NOT NULL DEFAULT 'system', thinkingDuration REAL NOT NULL DEFAULT 0,
                    reasoningContent TEXT NOT NULL DEFAULT '', isThinkingFold INTEGER NOT NULL DEFAULT 0,
                    document TEXT NOT NULL DEFAULT '', documentNodes BLOB NOT NULL DEFAULT X'',
                    webSearchStatus BLOB NOT NULL DEFAULT X'', toolStatus BLOB NOT NULL DEFAULT X'',
                    removed INTEGER DEFAULT 0, modified REAL NOT NULL
                )
                """,
                """
                CREATE TABLE Attachment (
                    objectId TEXT NOT NULL UNIQUE, deviceId TEXT NOT NULL, messageId TEXT NOT NULL DEFAULT '',
                    data BLOB NOT NULL DEFAULT X'', previewImageData BLOB NOT NULL DEFAULT X'',
                    imageRepresentation BLOB NOT NULL DEFAULT X'', representedDocument TEXT NOT NULL DEFAULT '',
                    type TEXT NOT NULL DEFAULT '', name TEXT NOT NULL DEFAULT '', storageSuffix TEXT NOT NULL DEFAULT '',
                    removed INTEGER DEFAULT 0, creation REAL NOT NULL, modified REAL NOT NULL
                )
                """,
                """
                CREATE TABLE CloudModel (
                    objectId TEXT NOT NULL UNIQUE, deviceId TEXT NOT NULL, model_identifier TEXT NOT NULL DEFAULT '',
                    model_list_endpoint TEXT NOT NULL DEFAULT '', creation REAL NOT NULL, endpoint TEXT NOT NULL DEFAULT '',
                    token TEXT NOT NULL DEFAULT '', headers BLOB NOT NULL DEFAULT '{}', capabilities BLOB NOT NULL DEFAULT '[]',
                    context INTEGER NOT NULL DEFAULT 8000, comment TEXT NOT NULL DEFAULT '',
                    removed INTEGER DEFAULT 0, modified REAL NOT NULL
                )
                """,
                """
                CREATE TABLE ModelContextServer (
                    objectId TEXT NOT NULL UNIQUE, deviceId TEXT NOT NULL, name TEXT NOT NULL DEFAULT '',
                    comment TEXT NOT NULL DEFAULT '', type TEXT NOT NULL DEFAULT 'http', endpoint TEXT NOT NULL DEFAULT '',
                    header TEXT NOT NULL DEFAULT '', timeout INTEGER NOT NULL DEFAULT 60, isEnabled INTEGER NOT NULL DEFAULT 1,
                    toolsEnabled BLOB NOT NULL DEFAULT '{"value":{}}', templateEnabled BLOB NOT NULL DEFAULT '{"value":{}}',
                    resourcesEnabled BLOB NOT NULL DEFAULT '{"value":{}}', lastConnected REAL,
                    connectionStatus TEXT NOT NULL DEFAULT 'disconnected', capabilities TEXT NOT NULL DEFAULT '[]',
                    removed INTEGER DEFAULT 0, creation REAL NOT NULL, modified REAL NOT NULL
                )
                """,
                "INSERT INTO CloudModel VALUES ('m-v2','d','gpt-4','https://api.example/models',1700000000.0,'https://api.example/v1/chat/completions','tok-v2',CAST('{\"X-A\":\"1\"}' AS BLOB),CAST('[\"tool\"]' AS BLOB),64000,'c',0,1700000001.0)",
                "INSERT INTO Conversation VALUES ('c-v2','d','V2 Title',1700000010.0,X'',0,1,NULL,0,1700000020.0)",
                "INSERT INTO Message VALUES ('msg-v2','d','c-v2',1700000011.0,'user',0,'',0,'Hello from V2',X'',X'',X'',0,1700000011.0)",
            ], at: v2DB)

            let v2Reader = LegacySQLiteReader(databaseDir: v2Dir)
            defer { v2Reader.close() }
            #expect(try v2Reader.inferredSchemaVersion() == 2)
            #expect(try v2Reader.legacyAllChatTemplates().isEmpty)
            let v2Models = try v2Reader.legacyAllCloudModels()
            #expect(v2Models.count == 1)
            #expect(v2Models[0].bodyFields.isEmpty)
            #expect(v2Models[0].name.isEmpty)
            #expect(v2Models[0].response_format == .chatCompletions)
            #expect(v2Models[0].headers == ["X-A": "1"])
            #expect(v2Models[0].capabilities == [.tool])
            let v2Snap = try #require(try v2Reader.legacyConversationSnapshot(identifier: "c-v2"))
            #expect(v2Snap.messages.count == 1)
            #expect(v2Snap.messages[0].metadata == nil)
            #expect(v2Snap.messages[0].document == "Hello from V2")
            #expect(v2Snap.messages[0].webSearchStatus.id == LegacySQLiteReader.emptyStatusId)
            #expect(try v2Reader.legacyModelLookup()("m-v2")?.api == "openai-completions")

            // V3: adds Message.metadata; still missing CloudModel.bodyFields / response_format and ChatTemplate.
            let v3Dir = root.appendingPathComponent("V3DB", isDirectory: true)
            try FileManager.default.copyItem(at: v2Dir, to: v3Dir)
            try Self.execSQLite([
                "PRAGMA user_version = 3",
                "ALTER TABLE Message ADD COLUMN metadata BLOB",
                "UPDATE Message SET metadata = CAST('{\"model_id\":\"m-v2\"}' AS BLOB) WHERE objectId = 'msg-v2'",
            ], at: v3Dir.appendingPathComponent("database.db"))
            let v3Reader = LegacySQLiteReader(databaseDir: v3Dir)
            defer { v3Reader.close() }
            #expect(try v3Reader.inferredSchemaVersion() == 3)
            let v3Snap = try #require(try v3Reader.legacyConversationSnapshot(identifier: "c-v2"))
            #expect(v3Snap.messages[0].metadata == Data("{\"model_id\":\"m-v2\"}".utf8))

            // V4 (4.1 legacy `body_fields` column name + `response_format` + user_version reset to 0 by old shrink!).
            let v4SnakeDir = root.appendingPathComponent("V4SnakeDB", isDirectory: true)
            try FileManager.default.copyItem(at: v3Dir, to: v4SnakeDir)
            try Self.execSQLite([
                "PRAGMA user_version = 0",
                "ALTER TABLE CloudModel ADD COLUMN body_fields TEXT NOT NULL DEFAULT ''",
                "ALTER TABLE CloudModel ADD COLUMN response_format TEXT NOT NULL DEFAULT 'chatCompletions'",
                "UPDATE CloudModel SET body_fields = '{\"top_p\":0.9}', response_format = 'responses' WHERE objectId = 'm-v2'",
            ], at: v4SnakeDir.appendingPathComponent("database.db"))
            let v4SnakeReader = LegacySQLiteReader(databaseDir: v4SnakeDir)
            defer { v4SnakeReader.close() }
            #expect(try v4SnakeReader.inferredSchemaVersion() == 4)
            let v4Models = try v4SnakeReader.legacyAllCloudModels()
            #expect(v4Models[0].bodyFields == "{\"top_p\":0.9}")
            #expect(v4Models[0].response_format == .responses)
            #expect(try v4SnakeReader.legacyModelLookup()("m-v2")?.api == "openai-responses")
            #expect(try v4SnakeReader.legacyAllChatTemplates().isEmpty)

            // V5, V6, V7: verify inferred schema versions match table progression.
            let v5Dir = root.appendingPathComponent("V5DB", isDirectory: true)
            try FileManager.default.copyItem(at: v4SnakeDir, to: v5Dir)
            try Self.execSQLite([
                "CREATE TABLE ChatTemplate (objectId TEXT NOT NULL UNIQUE, deviceId TEXT NOT NULL, name TEXT NOT NULL DEFAULT '', avatar BLOB NOT NULL DEFAULT X'', prompt TEXT NOT NULL DEFAULT '', inheritApplicationPrompt INTEGER NOT NULL DEFAULT 1, sortIndex REAL NOT NULL DEFAULT 0, creation REAL NOT NULL, modified REAL NOT NULL, removed INTEGER DEFAULT 0)",
            ], at: v5Dir.appendingPathComponent("database.db"))
            let v5Reader = LegacySQLiteReader(databaseDir: v5Dir)
            defer { v5Reader.close() }
            #expect(try v5Reader.inferredSchemaVersion() == 5)

            let v6Dir = root.appendingPathComponent("V6DB", isDirectory: true)
            try FileManager.default.copyItem(at: v5Dir, to: v6Dir)
            try Self.execSQLite([
                "CREATE TABLE ConversationSummary (objectId TEXT NOT NULL UNIQUE)",
            ], at: v6Dir.appendingPathComponent("database.db"))
            let v6Reader = LegacySQLiteReader(databaseDir: v6Dir)
            defer { v6Reader.close() }
            #expect(try v6Reader.inferredSchemaVersion() == 6)

            let v7Dir = root.appendingPathComponent("V7DB", isDirectory: true)
            try FileManager.default.copyItem(at: v6Dir, to: v7Dir)
            try Self.execSQLite([
                "CREATE TABLE SyncDeferredDeletion (tableName TEXT NOT NULL, recordName TEXT NOT NULL)",
                "CREATE TABLE Memory (objectId TEXT NOT NULL UNIQUE)",
            ], at: v7Dir.appendingPathComponent("database.db"))
            let v7Reader = LegacySQLiteReader(databaseDir: v7Dir)
            defer { v7Reader.close() }
            #expect(try v7Reader.inferredSchemaVersion() == 7)
        }
    }

    // MARK: 5. Uncheckpointed WAL & Hot Rollback Journal Snapshot Path (Zero Sidecar Pollution)

    @Test
    func `uncheckpointed WAL database reads all WAL-only rows via private snapshot with zero original mutation`() throws {
        try StorageTestSupport.withTemporaryDirectory { root in
            let writerDir = root.appendingPathComponent("WALWriter", isDirectory: true)
            let roDir = root.appendingPathComponent("WALReadOnly", isDirectory: true)
            try FileManager.default.createDirectory(at: writerDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: roDir, withIntermediateDirectories: true)

            let seedIds = try Self.seedRichV8Database(in: writerDir)
            let writerDB = writerDir.appendingPathComponent("database.db")

            // Open raw SQLite connection in WAL mode, disable autocheckpoint, insert a new conversation + message ONLY in -wal.
            var writeHandle: OpaquePointer?
            #expect(sqlite3_open_v2(writerDB.path, &writeHandle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
            let db = try #require(writeHandle)
            let walConvId = "ffffffff-ffff-4fff-8fff-ffffffffffff"
            let walMsgId = "f1111111-1111-4111-8111-111111111111"

            func execOnOpen(_ sql: String) throws {
                var err: UnsafeMutablePointer<CChar>?
                let rc = sqlite3_exec(db, sql, nil, nil, &err)
                if rc != SQLITE_OK {
                    let msg = err.map { String(cString: $0) } ?? "rc=\(rc)"
                    if let err { sqlite3_free(err) }
                    throw NSError(domain: "WALTest", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: msg])
                }
            }

            try execOnOpen("PRAGMA journal_mode = WAL")
            try execOnOpen("PRAGMA wal_autocheckpoint = 0")
            try execOnOpen("PRAGMA wal_checkpoint(TRUNCATE)")
            try execOnOpen("INSERT INTO Conversation (objectId, deviceId, title, creation, icon, isFavorite, shouldAutoRename, modelId, removed, modified) VALUES ('\(walConvId)', 'dev-wal', 'Uncheckpointed WAL Chat', 1765000500.0, X'', 1, 0, NULL, 0, 1765000505.0)")
            try execOnOpen("INSERT INTO Message (objectId, deviceId, conversationId, creation, role, thinkingDuration, reasoningContent, isThinkingFold, document, documentNodes, webSearchStatus, toolStatus, removed, modified, metadata) VALUES ('\(walMsgId)', 'dev-wal', '\(walConvId)', 1765000501.0, 'user', 0, '', 0, 'Lives only in WAL!', X'', X'', X'', 0, 1765000501.0, NULL)")

            // Copy database.db + non-empty -wal WITHOUT -shm while writeHandle holds the WAL uncheckpointed.
            try FileManager.default.copyItem(at: writerDB, to: roDir.appendingPathComponent("database.db"))
            try FileManager.default.copyItem(atPath: writerDB.path + "-wal", toPath: roDir.appendingPathComponent("database.db-wal").path)
            sqlite3_close_v2(db)

            let walAttrs = try FileManager.default.attributesOfItem(atPath: roDir.appendingPathComponent("database.db-wal").path)
            #expect(((walAttrs[.size] as? NSNumber)?.int64Value ?? 0) > 0)

            let beforeDigests = try Self.directoryDigests(of: roDir)
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: roDir.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: roDir.path) }

            let reader = LegacySQLiteReader(databaseDir: roDir)
            let summaries = try reader.legacyAllConversationSummaries()
            #expect(reader.usedSnapshotCopy)
            #expect(reader.isOpen)
            let snapshotDir = try #require(reader.activeSnapshotDirectoryURL)
            #expect(FileManager.default.fileExists(atPath: snapshotDir.path))

            // Both base rows AND uncheckpointed WAL rows are visible!
            let summaryIds = Set(summaries.map(\.objectId))
            #expect(summaryIds.contains(seedIds.convActiveId))
            #expect(summaryIds.contains(walConvId))

            let walSnap = try #require(try reader.legacyConversationSnapshot(identifier: walConvId))
            #expect(walSnap.conversation.title == "Uncheckpointed WAL Chat")
            #expect(walSnap.messages.map(\.document) == ["Lives only in WAL!"])

            // Original directory stayed 100% untouched (zero -shm created, identical SHA-256).
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: roDir.path)
            #expect(try FileManager.default.contentsOfDirectory(atPath: roDir.path).sorted() == ["database.db", "database.db-wal"])
            #expect(try Self.directoryDigests(of: roDir) == beforeDigests)

            // Explicit close() releases the handle and deletes the private temp snapshot folder.
            reader.close()
            #expect(!reader.isOpen)
            #expect(reader.activeSnapshotDirectoryURL == nil)
            #expect(!FileManager.default.fileExists(atPath: snapshotDir.path))
        }
    }

    @Test
    func `read-only 0o444 WAL files in 0o555 directory trigger private snapshot recovery fallback without touching originals`() throws {
        try StorageTestSupport.withTemporaryDirectory { root in
            let writerDir = root.appendingPathComponent("WALReadOnlyFilesWriter", isDirectory: true)
            let roDir = root.appendingPathComponent("WALReadOnlyFilesRO", isDirectory: true)
            try FileManager.default.createDirectory(at: writerDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: roDir, withIntermediateDirectories: true)

            let seedIds = try Self.seedRichV8Database(in: writerDir)
            let writerDB = writerDir.appendingPathComponent("database.db")

            var writeHandle: OpaquePointer?
            #expect(sqlite3_open_v2(writerDB.path, &writeHandle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
            let db = try #require(writeHandle)
            let walConvId = "eeee1111-eeee-4eee-8eee-eeeeeeeeeeee"
            let walMsgId = "e1111111-1111-4111-8111-111111111111"

            func execOnOpen(_ sql: String) throws {
                var err: UnsafeMutablePointer<CChar>?
                let rc = sqlite3_exec(db, sql, nil, nil, &err)
                if rc != SQLITE_OK {
                    let msg = err.map { String(cString: $0) } ?? "rc=\(rc)"
                    if let err { sqlite3_free(err) }
                    throw NSError(domain: "WALReadOnlyFilesTest", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: msg])
                }
            }

            try execOnOpen("PRAGMA journal_mode = WAL")
            try execOnOpen("PRAGMA wal_autocheckpoint = 0")
            try execOnOpen("PRAGMA wal_checkpoint(TRUNCATE)")
            try execOnOpen("INSERT INTO Conversation (objectId, deviceId, title, creation, icon, isFavorite, shouldAutoRename, modelId, removed, modified) VALUES ('\(walConvId)', 'dev-ro-wal', 'Read-Only 0444 WAL Chat', 1765000600.0, X'', 0, 1, NULL, 0, 1765000605.0)")
            try execOnOpen("INSERT INTO Message (objectId, deviceId, conversationId, creation, role, thinkingDuration, reasoningContent, isThinkingFold, document, documentNodes, webSearchStatus, toolStatus, removed, modified, metadata) VALUES ('\(walMsgId)', 'dev-ro-wal', '\(walConvId)', 1765000601.0, 'assistant', 0, '', 0, 'Recovered from 0444 WAL copy!', X'', X'', X'', 0, 1765000601.0, NULL)")

            let roDB = roDir.appendingPathComponent("database.db")
            let roWAL = roDir.appendingPathComponent("database.db-wal")
            try FileManager.default.copyItem(at: writerDB, to: roDB)
            try FileManager.default.copyItem(atPath: writerDB.path + "-wal", toPath: roWAL.path)
            sqlite3_close_v2(db)

            let walAttrs = try FileManager.default.attributesOfItem(atPath: roWAL.path)
            #expect(((walAttrs[.size] as? NSNumber)?.int64Value ?? 0) > 0)

            let beforeDigests = try Self.directoryDigests(of: roDir)

            // Mark BOTH database.db and database.db-wal as 0o444 read-only inside a 0o555 read-only directory.
            // `FileManager.copyItem` preserves 0o444 on the private snapshot copy, so initial read-only probing
            // hits SQLite's read-only WAL recovery error and exercises the private snapshot RW recovery fallback.
            try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: roDB.path)
            try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: roWAL.path)
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: roDir.path)
            defer {
                try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: roDir.path)
                try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: roDB.path)
                try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: roWAL.path)
            }

            let reader = LegacySQLiteReader(databaseDir: roDir)
            let summaries = try reader.legacyAllConversationSummaries()
            #expect(reader.usedSnapshotCopy)
            #expect(reader.isOpen)
            let snapshotDir = try #require(reader.activeSnapshotDirectoryURL)
            #expect(FileManager.default.fileExists(atPath: snapshotDir.path))

            let summaryIds = Set(summaries.map(\.objectId))
            #expect(summaryIds.contains(seedIds.convActiveId))
            #expect(summaryIds.contains(walConvId))

            let walSnap = try #require(try reader.legacyConversationSnapshot(identifier: walConvId))
            #expect(walSnap.conversation.title == "Read-Only 0444 WAL Chat")
            #expect(walSnap.messages.map(\.document) == ["Recovered from 0444 WAL copy!"])

            // Original 0o444 files and 0o555 directory stayed 100% untouched (zero -shm created, identical SHA-256).
            #expect(try FileManager.default.contentsOfDirectory(atPath: roDir.path).sorted() == ["database.db", "database.db-wal"])
            #expect(try Self.directoryDigests(of: roDir) == beforeDigests)

            // Closing the reader releases the handle and deletes the private temp snapshot directory.
            reader.close()
            #expect(!reader.isOpen)
            #expect(reader.activeSnapshotDirectoryURL == nil)
            #expect(!FileManager.default.fileExists(atPath: snapshotDir.path))
        }
    }

    @Test
    func `hot rollback journal recovers cleanly on private snapshot without touching original directory`() throws {
        try StorageTestSupport.withTemporaryDirectory { root in
            let writerDir = root.appendingPathComponent("JournalWriter", isDirectory: true)
            let roDir = root.appendingPathComponent("JournalRO", isDirectory: true)
            try FileManager.default.createDirectory(at: writerDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: roDir, withIntermediateDirectories: true)

            let seedIds = try Self.seedRichV8Database(in: writerDir)
            let writerDB = writerDir.appendingPathComponent("database.db")
            try Self.execSQLite(["PRAGMA wal_checkpoint(TRUNCATE)", "PRAGMA journal_mode = DELETE"], at: writerDB)

            // Begin an uncommitted transaction with tiny cache so SQLite spills dirty pages and creates a hot -journal.
            var writeHandle: OpaquePointer?
            #expect(sqlite3_open_v2(writerDB.path, &writeHandle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
            let db = try #require(writeHandle)
            func execOnOpen(_ sql: String) throws {
                var err: UnsafeMutablePointer<CChar>?
                let rc = sqlite3_exec(db, sql, nil, nil, &err)
                if rc != SQLITE_OK {
                    let msg = err.map { String(cString: $0) } ?? "rc=\(rc)"
                    if let err { sqlite3_free(err) }
                    throw NSError(domain: "JournalTest", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: msg])
                }
            }
            try execOnOpen("PRAGMA journal_mode = DELETE")
            try execOnOpen("PRAGMA cache_size = 1")
            try execOnOpen("BEGIN IMMEDIATE")
            let uncommittedId = "99999999-0000-4000-8000-000000000000"
            let padding = String(repeating: "X", count: 8192)
            try execOnOpen("INSERT INTO Conversation (objectId, deviceId, title, creation, icon, isFavorite, shouldAutoRename, modelId, removed, modified) VALUES ('\(uncommittedId)', 'dev', '\(padding)', 1765000900.0, X'', 0, 1, NULL, 0, 1765000900.0)")

            try FileManager.default.copyItem(at: writerDB, to: roDir.appendingPathComponent("database.db"))
            try FileManager.default.copyItem(atPath: writerDB.path + "-journal", toPath: roDir.appendingPathComponent("database.db-journal").path)
            try execOnOpen("ROLLBACK")
            sqlite3_close_v2(db)

            let beforeDigests = try Self.directoryDigests(of: roDir)
            let reader = LegacySQLiteReader(databaseDir: roDir)
            let ids = try reader.legacyConversationIdentifiers()
            #expect(reader.usedSnapshotCopy)
            #expect(ids.contains(seedIds.convActiveId))
            #expect(!ids.contains(uncommittedId))
            let snapDir = try #require(reader.activeSnapshotDirectoryURL)
            reader.close()
            #expect(!FileManager.default.fileExists(atPath: snapDir.path))
            #expect(try Self.directoryDigests(of: roDir) == beforeDigests)
        }
    }

    // MARK: 6. Corrupt Databases, Missing Core Tables & Row Decode Errors

    @Test
    func `corrupt databases, missing core tables, and malformed row columns throw explicit errors`() throws {
        try StorageTestSupport.withTemporaryDirectory { root in
            // Part A: Invalid header / truncated garbage file
            let garbageDir = root.appendingPathComponent("Garbage", isDirectory: true)
            try FileManager.default.createDirectory(at: garbageDir, withIntermediateDirectories: true)
            try Data("corrupt-not-a-sqlite-database-header-0123456789".utf8).write(to: garbageDir.appendingPathComponent("database.db"))
            let garbageReader = LegacySQLiteReader(databaseDir: garbageDir)
            defer { garbageReader.close() }
            #expect(throws: (any Error).self) { _ = try garbageReader.legacyAllCloudModels() }
            #expect(throws: (any Error).self) { _ = try garbageReader.legacyAllMCPServers() }
            #expect(throws: (any Error).self) { _ = try garbageReader.legacyAllChatTemplates() }
            #expect(throws: (any Error).self) { _ = try garbageReader.legacyAllConversationSummaries() }
            #expect(throws: (any Error).self) { _ = try garbageReader.legacyConversationIdentifiers() }
            #expect(throws: (any Error).self) { _ = try garbageReader.legacyConversationSnapshot(identifier: "any") }
            #expect(throws: (any Error).self) { _ = try garbageReader.legacyModelLookup() }
            #expect(throws: (any Error).self) { _ = try garbageReader.conversationActiveIdentifiers() }
            #expect(throws: (any Error).self) { _ = try garbageReader.conversationIdentifiersByRemoval() }
            // Non-throwing overlays degrade safely without crashing.
            #expect(garbageReader.conversationList().isEmpty)
            #expect(garbageReader.cloudModelList().isEmpty)

            // Part B: Valid 100-byte SQLite header with corrupted B-tree pages (fails PRAGMA quick_check(1))
            let btreeDir = root.appendingPathComponent("CorruptBTree", isDirectory: true)
            try FileManager.default.createDirectory(at: btreeDir, withIntermediateDirectories: true)
            _ = try Self.seedRichV8Database(in: btreeDir)
            let btreeDB = btreeDir.appendingPathComponent("database.db")
            try Self.execSQLite(["PRAGMA wal_checkpoint(TRUNCATE)", "PRAGMA journal_mode = DELETE"], at: btreeDB)
            var bytes = try Data(contentsOf: btreeDB)
            if bytes.count > 8192 {
                for idx in 4096 ..< 8192 {
                    bytes[idx] = 0xFF
                }
                try bytes.write(to: btreeDB)
            }
            let btreeReader = LegacySQLiteReader(databaseDir: btreeDir)
            defer { btreeReader.close() }
            #expect(throws: (any Error).self) { _ = try btreeReader.legacyAllConversationSummaries() }
            #expect(throws: (any Error).self) { _ = try btreeReader.legacyAllChatTemplates() }

            // Part C: Missing core tables throw `LegacySQLiteError.missingTable` (c38063d1 invariant)
            let missingCoreDir = root.appendingPathComponent("MissingCore", isDirectory: true)
            try FileManager.default.createDirectory(at: missingCoreDir, withIntermediateDirectories: true)
            let ids = try Self.seedRichV8Database(in: missingCoreDir)
            let missingDB = missingCoreDir.appendingPathComponent("database.db")
            try Self.execSQLite(["PRAGMA wal_checkpoint(TRUNCATE)", "PRAGMA journal_mode = DELETE"], at: missingDB)

            // Corrupt webSearchStatus JSON & corrupt creation date -> exact LegacySnapshotError parity.
            try Self.execSQLite(["UPDATE Message SET webSearchStatus = X'7B6E6F74' WHERE objectId = '\(ids.msgWebSearchId)'"], at: missingDB)
            do {
                let r = LegacySQLiteReader(databaseDir: missingCoreDir)
                defer { r.close() }
                #expect(throws: LegacySnapshotError.undecodableColumn(table: "Message", objectId: ids.msgWebSearchId, column: "webSearchStatus")) {
                    _ = try r.legacyConversationSnapshot(identifier: ids.convActiveId)
                }
            }
            try Self.execSQLite(["UPDATE Message SET webSearchStatus = X'' WHERE objectId = '\(ids.msgWebSearchId)'"], at: missingDB)
            try Self.execSQLite(["UPDATE Message SET creation = 'not-a-timestamp' WHERE objectId = '\(ids.msgUserId)'"], at: missingDB)
            do {
                let r = LegacySQLiteReader(databaseDir: missingCoreDir)
                defer { r.close() }
                #expect(throws: LegacySnapshotError.unreadableDate(table: "Message", objectId: ids.msgUserId, column: "creation")) {
                    _ = try r.legacyConversationSnapshot(identifier: ids.convActiveId)
                }
            }

            // Dropping core tables must throw on every query needing them.
            try Self.execSQLite(["DROP TABLE Attachment"], at: missingDB)
            do {
                let r = LegacySQLiteReader(databaseDir: missingCoreDir)
                defer { r.close() }
                #expect(throws: LegacySQLiteError.missingTable("Attachment")) {
                    _ = try r.legacyConversationSnapshot(identifier: ids.convActiveId)
                }
            }
            try Self.execSQLite(["DROP TABLE CloudModel"], at: missingDB)
            do {
                let r = LegacySQLiteReader(databaseDir: missingCoreDir)
                defer { r.close() }
                #expect(throws: LegacySQLiteError.missingTable("CloudModel")) {
                    _ = try r.legacyModelLookup()
                }
                #expect(throws: LegacySQLiteError.missingTable("CloudModel")) {
                    _ = try r.legacyAllCloudModels()
                }
            }
            try Self.execSQLite(["DROP TABLE ModelContextServer"], at: missingDB)
            do {
                let r = LegacySQLiteReader(databaseDir: missingCoreDir)
                defer { r.close() }
                #expect(throws: LegacySQLiteError.missingTable("ModelContextServer")) {
                    _ = try r.legacyAllMCPServers()
                }
            }
            try Self.execSQLite(["DROP TABLE Message"], at: missingDB)
            do {
                let r = LegacySQLiteReader(databaseDir: missingCoreDir)
                defer { r.close() }
                #expect(throws: LegacySQLiteError.missingTable("Message")) {
                    _ = try r.legacyConversationSnapshot(identifier: ids.convActiveId)
                }
            }
            try Self.execSQLite(["DROP TABLE Conversation"], at: missingDB)
            do {
                let r = LegacySQLiteReader(databaseDir: missingCoreDir)
                defer { r.close() }
                #expect(throws: LegacySQLiteError.missingTable("Conversation")) {
                    _ = try r.legacyConversationIdentifiers()
                }
                #expect(throws: LegacySQLiteError.missingTable("Conversation")) {
                    _ = try r.legacyAllConversationSummaries()
                }
            }
        }
    }

    // MARK: 7. Concurrent Multi-Threaded Reads (TSan Safety)

    @Test
    func `concurrent reads on one LegacySQLiteReader instance are thread-safe`() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LegacySQLiteConcurrent-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let ids = try Self.seedRichV8Database(in: root)
        try Self.execSQLite(["PRAGMA wal_checkpoint(TRUNCATE)", "PRAGMA journal_mode = DELETE"], at: root.appendingPathComponent("database.db"))

        let reader = LegacySQLiteReader(databaseDir: root)
        defer { reader.close() }

        try await withThrowingTaskGroup(of: Void.self) { group in
            for worker in 0 ..< 8 {
                group.addTask {
                    for iteration in 0 ..< 15 {
                        let summaries = try reader.legacyAllConversationSummaries()
                        #expect(summaries.count == 3)
                        let snap = try reader.legacyConversationSnapshot(identifier: (worker + iteration).isMultiple(of: 2) ? ids.convActiveId : ids.convUpperId.lowercased())
                        #expect(snap != nil)
                        let models = try reader.legacyAllCloudModels()
                        #expect(models.count == 3)
                        let mcps = try reader.legacyAllMCPServers()
                        #expect(mcps.count == 2)
                        let templates = try reader.legacyAllChatTemplates()
                        #expect(templates.count == 3)
                        #expect(reader.conversationList().count == 2)
                        #expect(reader.listMessages(within: ids.convActiveId).count == 4)
                    }
                }
            }
            try await group.waitForAll()
        }
    }

    // MARK: 8. Message Texts, Activity, Attachment Names & SyncSettings Decoupling

    @Test
    func `listMessageTexts, messageActivity, and attachmentNames honor HiddenReplyFilter`() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LegacySQLiteTextFilter-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let filter = HiddenReplyFilter(
            failurePrefix: "[FlowDown Error]",
            placeholders: ["Thinking finished without output any content."],
        )

        let convId: String
        let msgUserId: String
        let msgReasoningOnlyId: String
        let msgFailedId: String
        let msgImageOnlyId: String
        let msgFinalId: String
        do {
            let seeder = try SQLiteTestSeeder(databaseDir: root)
            defer { seeder.close() }

            let conv = try seeder.conversationMake { $0.update(\.title, to: "Filter Text Chat") }
            convId = conv.id

            let user = try seeder.makeMessage(with: conv.id) {
                $0.update(\.role, to: .user)
                $0.update(\.document, to: "Question with files")
                $0.update(\.creation, to: Self.baseDate.addingTimeInterval(1))
            }
            msgUserId = user.objectId
            _ = try seeder.attachmentMake(with: user.objectId) {
                $0.update(\.type, to: "document")
                $0.update(\.name, to: "notes.txt")
                $0.update(\.creation, to: Self.baseDate.addingTimeInterval(1.1))
            }
            _ = try seeder.attachmentMake(with: user.objectId) {
                $0.update(\.type, to: "image")
                $0.update(\.name, to: "   ")
                $0.update(\.creation, to: Self.baseDate.addingTimeInterval(1.2))
            }
            _ = try seeder.attachmentMake(with: user.objectId) {
                $0.update(\.type, to: "document")
                $0.update(\.name, to: "deleted.txt")
                $0.update(\.creation, to: Self.baseDate.addingTimeInterval(1.3))
                $0.update(\.removed, to: true)
            }

            let reasoningOnly = try seeder.makeMessage(with: conv.id) {
                $0.update(\.role, to: .assistant)
                $0.update(\.document, to: "Thinking finished without output any content.")
                $0.update(\.reasoningContent, to: "Deep thought process")
                $0.update(\.creation, to: Self.baseDate.addingTimeInterval(2))
            }
            msgReasoningOnlyId = reasoningOnly.objectId

            let failed = try seeder.makeMessage(with: conv.id) {
                $0.update(\.role, to: .assistant)
                $0.update(\.document, to: "[FlowDown Error] HTTP 503")
                $0.update(\.creation, to: Self.baseDate.addingTimeInterval(3))
            }
            msgFailedId = failed.objectId

            let imageOnly = try seeder.makeMessage(with: conv.id) {
                $0.update(\.role, to: .assistant)
                $0.update(\.document, to: "   ")
                $0.update(\.creation, to: Self.baseDate.addingTimeInterval(4))
            }
            msgImageOnlyId = imageOnly.objectId
            _ = try seeder.attachmentMake(with: imageOnly.objectId) {
                $0.update(\.type, to: "image")
                $0.update(\.name, to: "chart.png")
                $0.update(\.creation, to: Self.baseDate.addingTimeInterval(4.1))
            }

            let finalMsg = try seeder.makeMessage(with: conv.id) {
                $0.update(\.role, to: .assistant)
                $0.update(\.document, to: "Final answer")
                $0.update(\.reasoningContent, to: "Summary thought")
                $0.update(\.creation, to: Self.baseDate.addingTimeInterval(5))
            }
            msgFinalId = finalMsg.objectId

            _ = try seeder.makeMessage(with: conv.id) {
                $0.update(\.role, to: .system)
                $0.update(\.document, to: "System prompt")
                $0.update(\.creation, to: Self.baseDate)
            }
        }
        try Self.execSQLite(["PRAGMA wal_checkpoint(TRUNCATE)", "PRAGMA journal_mode = DELETE"], at: root.appendingPathComponent("database.db"))

        let reader = LegacySQLiteReader(databaseDir: root)
        defer { reader.close() }

        let roles: Set<Message.Role> = [.user, .assistant]

        // Unfiltered returns all 5 user/assistant messages; reasoning populated only when includesReasoning == true.
        let unfilteredWithReasoning = reader.listMessageTexts(within: convId, roles: roles, includesReasoning: true, hiding: nil)
        #expect(unfilteredWithReasoning.map(\.id) == [msgUserId, msgReasoningOnlyId, msgFailedId, msgImageOnlyId, msgFinalId])
        #expect(unfilteredWithReasoning[1].reasoningContent == "Deep thought process")
        let unfilteredNoReasoning = reader.listMessageTexts(within: convId, roles: roles, includesReasoning: false, hiding: nil)
        #expect(unfilteredNoReasoning.map(\.id) == [msgUserId, msgReasoningOnlyId, msgFailedId, msgImageOnlyId, msgFinalId])
        #expect(unfilteredNoReasoning.allSatisfy { $0.reasoningContent.isEmpty })

        // Filtered WITH reasoning hides failed reply, keeps placeholder+reasoning (with blanked document), keeps image-only reply.
        let filteredWithReasoning = reader.listMessageTexts(within: convId, roles: roles, includesReasoning: true, hiding: filter)
        #expect(filteredWithReasoning.map(\.id) == [msgUserId, msgReasoningOnlyId, msgImageOnlyId, msgFinalId])
        #expect(filteredWithReasoning[1].document.isEmpty && filteredWithReasoning[1].reasoningContent == "Deep thought process")
        #expect(filteredWithReasoning[2].document.isEmpty)

        // Filtered WITHOUT reasoning hides both failed and placeholder-only replies, keeping user, image-only, and final.
        let filteredNoReasoning = reader.listMessageTexts(within: convId, roles: roles, includesReasoning: false, hiding: filter)
        #expect(filteredNoReasoning.map(\.id) == [msgUserId, msgImageOnlyId, msgFinalId])

        let unfilteredActivity = reader.messageActivity(roles: roles, hiding: nil)
        #expect(unfilteredActivity[convId]?.messageCount == 5)
        #expect(unfilteredActivity[convId]?.latestMessage == Self.baseDate.addingTimeInterval(5))
        let filteredActivity = reader.messageActivity(roles: roles, hiding: filter)
        #expect(filteredActivity[convId]?.messageCount == 3)
        #expect(filteredActivity[convId]?.latestMessage == Self.baseDate.addingTimeInterval(5))

        let actualNames = reader.attachmentNames(forMessages: [msgUserId, msgImageOnlyId])
        #expect(actualNames[msgUserId] == ["notes.txt", "image"])
        #expect(actualNames[msgImageOnlyId] == ["chart.png"])
    }

    @Test
    func `activeSnapshotDirectoryNames protects live WAL snapshot folder until reader closes`() throws {
        try StorageTestSupport.withTemporaryDirectory { root in
            let walDir = root.appendingPathComponent("ProtectedWAL", isDirectory: true)
            let seeder = try SQLiteTestSeeder(databaseDir: walDir)
            try seeder.exec("PRAGMA journal_mode = WAL")
            try seeder.exec("PRAGMA wal_autocheckpoint = 0")
            let conv = try seeder.conversationMake { $0.update(\.title, to: "Live WAL Protection") }
            // Keep uncheckpointed WAL on disk by copying before closing (or leaving WAL uncheckpointed).
            let walCopyDir = root.appendingPathComponent("ProtectedWALCopy", isDirectory: true)
            try FileManager.default.createDirectory(at: walCopyDir, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: seeder.databaseLocation, to: walCopyDir.appendingPathComponent("database.db"))
            let walSrc = URL(fileURLWithPath: seeder.databaseLocation.path + "-wal")
            if FileManager.default.fileExists(atPath: walSrc.path) {
                try FileManager.default.copyItem(at: walSrc, to: walCopyDir.appendingPathComponent("database.db-wal"))
            }
            seeder.close()

            let reader = LegacySQLiteReader(databaseDir: walCopyDir)
            #expect(reader.conversationList().map(\.id) == [conv.id])
            #expect(reader.usedSnapshotCopy)
            let snapDir = try #require(reader.activeSnapshotDirectoryURL)
            let snapName = snapDir.lastPathComponent
            #expect(LegacySQLiteReader.activeSnapshotDirectoryNames.contains(snapName))
            #expect(LegacySQLiteReader.isProtectedTemporaryDirectory(snapName))
            #expect(!LegacySQLiteReader.isProtectedTemporaryDirectory("unrelated-temp-dir"))

            reader.close()
            #expect(!LegacySQLiteReader.activeSnapshotDirectoryNames.contains(snapName))
            #expect(!LegacySQLiteReader.isProtectedTemporaryDirectory(snapName))
        }
    }

    @Test
    func `SyncSettings preserves 5.x UserDefaults key and supports LegacyCloudKitPuller record decoding`() {
        let original = UserDefaults.standard.object(forKey: SyncSettings.syncEnabledDefaultsKey)
        defer {
            if let original {
                UserDefaults.standard.set(original, forKey: SyncSettings.syncEnabledDefaultsKey)
            } else {
                UserDefaults.standard.removeObject(forKey: SyncSettings.syncEnabledDefaultsKey)
            }
        }

        #expect(SyncSettings.syncEnabledDefaultsKey == "com.flowdown.storage.sync.manually.enabled")
        #expect(SyncSettings.retiredTables == ["Memory"])

        SyncSettings.setSyncEnabled(true)
        #expect(UserDefaults.standard.bool(forKey: "com.flowdown.storage.sync.manually.enabled") == true)
        #expect(SyncSettings.isSyncEnabled == true)
        SyncSettings.setSyncEnabled(false)
        #expect(SyncSettings.isSyncEnabled == false)

        let parsed = SyncSettings.parseCKRecordID("11111111-1111-4111-8111-111111111111:Conversation")
        #expect(parsed?.objectId == "11111111-1111-4111-8111-111111111111")
        #expect(parsed?.tableName == "Conversation")
        #expect(SyncSettings.parseCKRecordID("invalid-without-separator") == nil)
        #expect(SyncSettings.parseCKRecordID("too:many:colons") == nil)

        let deletedKey = LegacyDeletedRecordKey(recordName: "obj-1:CloudModel")
        #expect(deletedKey == LegacyDeletedRecordKey(tableName: "CloudModel", objectId: "obj-1"))
        let delta = LegacyCloudKitRecordDecoder.decode(
            records: [],
            deletedRecordNames: ["obj-1:CloudModel", "mem-1:Memory", "malformed"],
        )
        #expect(delta.deletedRecordKeys == [LegacyDeletedRecordKey(tableName: "CloudModel", objectId: "obj-1")])
    }
}
