import CryptoKit
import Foundation
import SQLite3
@testable import Storage
import class Storage.Attachment
import Testing
import WCDBSwift

struct LegacySQLiteReaderTests {
    private static let baseDate = Date(timeIntervalSince1970: 1_765_000_000.25)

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
        let storage = try Storage.makeForTesting(databaseDir: dir)
        defer { storage.db.close() }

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
        try storage.db.insert(model1, intoTable: CloudModel.tableName)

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
        try storage.db.insert(model2, intoTable: CloudModel.tableName)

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
        try storage.db.insert(modelRemoved, intoTable: CloudModel.tableName)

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
        try storage.db.insert(mcp1, intoTable: ModelContextServer.tableName)

        let mcpRemoved = ModelContextServer(name: "Old MCP", endpoint: "https://old-mcp.example.com")
        mcpRemoved.update(\.objectId, to: mcpRemovedId)
        mcpRemoved.update(\.deviceId, to: "dev-a")
        mcpRemoved.update(\.creation, to: baseDate.addingTimeInterval(50))
        mcpRemoved.update(\.modified, to: baseDate.addingTimeInterval(55))
        mcpRemoved.update(\.removed, to: true)
        try storage.db.insert(mcpRemoved, intoTable: ModelContextServer.tableName)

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
        try storage.db.insert(tpl1, intoTable: ChatTemplateRecord.tableName)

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
        try storage.db.insert(tpl2, intoTable: ChatTemplateRecord.tableName)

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
        try storage.db.insert(tplRemoved, intoTable: ChatTemplateRecord.tableName)

        let convActive = Conversation(deviceId: "dev-a")
        convActive.update(\.objectId, to: convActiveId)
        convActive.update(\.title, to: "Rich V8 Thread")
        convActive.update(\.creation, to: baseDate.addingTimeInterval(100))
        convActive.update(\.modified, to: baseDate.addingTimeInterval(200))
        convActive.update(\.icon, to: Data([0xFF, 0xD8, 0xFF, 0xE0]))
        convActive.update(\.isFavorite, to: true)
        convActive.update(\.shouldAutoRename, to: false)
        convActive.update(\.modelId, to: model1Id)
        try storage.db.insert(convActive, intoTable: Conversation.tableName)

        let convRemoved = Conversation(deviceId: "dev-a")
        convRemoved.update(\.objectId, to: convRemovedId)
        convRemoved.update(\.title, to: "Deleted Thread")
        convRemoved.update(\.creation, to: baseDate.addingTimeInterval(90))
        convRemoved.update(\.modified, to: baseDate.addingTimeInterval(95))
        convRemoved.update(\.removed, to: true)
        try storage.db.insert(convRemoved, intoTable: Conversation.tableName)

        let convUpper = Conversation(deviceId: "dev-a")
        convUpper.update(\.objectId, to: convUpperId)
        convUpper.update(\.title, to: "Uppercase UUID Thread")
        convUpper.update(\.creation, to: baseDate.addingTimeInterval(120))
        convUpper.update(\.modified, to: baseDate.addingTimeInterval(130))
        try storage.db.insert(convUpper, intoTable: Conversation.tableName)

        let msgUser = Message(deviceId: "dev-a")
        msgUser.update(\.objectId, to: msgUserId)
        msgUser.update(\.conversationId, to: convActiveId)
        msgUser.update(\.creation, to: baseDate.addingTimeInterval(101))
        msgUser.update(\.modified, to: baseDate.addingTimeInterval(102))
        msgUser.update(\.role, to: .user)
        msgUser.update(\.document, to: "Hello\0with-embedded-nul and emoji")
        try storage.db.insert(msgUser, intoTable: Message.tableName)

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
        try storage.db.insert(msgWeb, intoTable: Message.tableName)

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
        try storage.db.insert(msgTool, intoTable: Message.tableName)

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
        try storage.db.insert(msgAssistant, intoTable: Message.tableName)

        let msgRemoved = Message(deviceId: "dev-a")
        msgRemoved.update(\.objectId, to: msgRemovedId)
        msgRemoved.update(\.conversationId, to: convActiveId)
        msgRemoved.update(\.creation, to: baseDate.addingTimeInterval(115))
        msgRemoved.update(\.modified, to: baseDate.addingTimeInterval(116))
        msgRemoved.update(\.role, to: .user)
        msgRemoved.update(\.document, to: "Deleted message")
        msgRemoved.update(\.removed, to: true)
        try storage.db.insert(msgRemoved, intoTable: Message.tableName)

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
        try storage.db.insert(att1, intoTable: Attachment.tableName)

        let att2 = Attachment(deviceId: "dev-a")
        att2.update(\.objectId, to: att2Id)
        att2.update(\.messageId, to: msgUserId)
        att2.update(\.type, to: "text")
        att2.update(\.name, to: "notes.txt")
        att2.update(\.storageSuffix, to: "txt")
        att2.update(\.representedDocument, to: "Attachment text payload")
        att2.update(\.creation, to: baseDate.addingTimeInterval(101))
        att2.update(\.modified, to: baseDate.addingTimeInterval(101))
        try storage.db.insert(att2, intoTable: Attachment.tableName)

        let upperMsg = Message(deviceId: "dev-a")
        upperMsg.update(\.objectId, to: "E1111111-1111-4111-8111-111111111111")
        upperMsg.update(\.conversationId, to: convUpperId)
        upperMsg.update(\.creation, to: baseDate.addingTimeInterval(121))
        upperMsg.update(\.modified, to: baseDate.addingTimeInterval(121))
        upperMsg.update(\.role, to: .user)
        upperMsg.update(\.document, to: "Case insensitive lookup")
        try storage.db.insert(upperMsg, intoTable: Message.tableName)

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

    // MARK: 2. Full V8 Parity Against WCDB + Immutable Zero-Mutation Guarantee

    @Test
    func `V8 database matches WCDB across all migration queries, overlays, and converted bytes without mutating disk`() throws {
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

            let wcdb = try Storage.makeForTesting(name: "WCDBV8", databaseDir: seedDir, readOnly: true)
            defer { wcdb.db.close() }
            let reader = LegacySQLiteReader(databaseDir: cleanDir)
            defer { reader.close() }

            #expect(reader.hasBackingDatabase)
            #expect(try reader.inferredSchemaVersion() == 8)
            #expect(!reader.usedSnapshotCopy)

            // 1. Small-file migration queries
            #expect(try reader.legacyAllCloudModels() == wcdb.legacyAllCloudModels())
            #expect(try reader.legacyAllMCPServers() == wcdb.legacyAllMCPServers())
            #expect(try reader.legacyAllChatTemplates() == wcdb.legacyAllChatTemplates())

            // 2. Conversation summaries & identifiers
            #expect(try reader.legacyAllConversationSummaries() == wcdb.legacyAllConversationSummaries())
            #expect(try reader.legacyConversationIdentifiers() == wcdb.legacyConversationIdentifiers())

            // 3. Model lookup (including local models & case-insensitive resolution)
            let wcdbLookup = try wcdb.legacyModelLookup(localModels: ["local-1": "Qwen-0.8B"])
            let sqliteLookup = try reader.legacyModelLookup(localModels: ["local-1": "Qwen-0.8B"])
            for probe in [ids.model1Id, ids.model1Id.uppercased(), ids.model2Id, ids.modelRemovedId, "local-1", "unknown"] {
                #expect(sqliteLookup(probe) == wcdbLookup(probe), "modelLookup mismatch for \(probe)")
            }

            // 4. Snapshots + converted .fdconv byte-for-byte parity (including lowercase lookup of uppercase UUID!)
            for convId in [ids.convActiveId, ids.convRemovedId, ids.convUpperId, ids.convUpperId.lowercased(), "does-not-exist"] {
                let wcdbSnap = try wcdb.legacyConversationSnapshot(identifier: convId)
                let sqliteSnap = try reader.legacyConversationSnapshot(identifier: convId)
                #expect((wcdbSnap == nil) == (sqliteSnap == nil))
                if let w = wcdbSnap, let s = sqliteSnap {
                    #expect(s.conversation == w.conversation)
                    #expect(s.messages == w.messages)
                    #expect(s.attachments == w.attachments)
                    let wConv = try LegacyConversationConverter.convert(w, models: wcdbLookup)
                    let sConv = try LegacyConversationConverter.convert(s, models: sqliteLookup)
                    #expect(sConv.isDeleted == wConv.isDeleted)
                    #expect(sConv.relativePath == wConv.relativePath)
                    #expect(sConv.jsonl == wConv.jsonl)
                    #expect(sConv.attachments == wConv.attachments)
                }
            }

            // 5. Reverse CloudKit deletion lookups
            #expect(reader.legacyConversationLowerIds(forMessageLowerIds: [ids.msgUserId.lowercased(), ids.msgRemovedId.lowercased()])
                == wcdb.legacyConversationLowerIds(forMessageLowerIds: [ids.msgUserId.lowercased(), ids.msgRemovedId.lowercased()]))
            #expect(reader.legacyMessageLowerIds(forAttachmentLowerIds: [ids.att1Id.lowercased(), ids.att2Id.lowercased()])
                == wcdb.legacyMessageLowerIds(forAttachmentLowerIds: [ids.att1Id.lowercased(), ids.att2Id.lowercased()]))

            // 6. Overlay & fallback helpers (exact order and fields)
            #expect(reader.conversationList() == wcdb.conversationList())
            #expect(reader.conversationWith(identifier: ids.convActiveId) == wcdb.conversationWith(identifier: ids.convActiveId))
            #expect(reader.conversationWith(identifier: ids.convRemovedId) == nil)
            #expect(try reader.conversationActiveIdentifiers() == wcdb.conversationActiveIdentifiers())
            let rSplit = try reader.conversationIdentifiersByRemoval()
            let wSplit = try wcdb.conversationIdentifiersByRemoval()
            #expect(rSplit.active == wSplit.active && rSplit.removed == wSplit.removed)

            #expect(reader.listMessages(within: ids.convActiveId) == wcdb.listMessages(within: ids.convActiveId))
            let rAtts = reader.attachment(for: ids.msgUserId)
            let wAtts = wcdb.attachment(for: ids.msgUserId)
            #expect(rAtts.map(\.objectId) == wAtts.map(\.objectId))
            #expect(rAtts.map(\.imageRepresentation) == wAtts.map(\.imageRepresentation))
            #expect(rAtts.map(\.previewImageData) == wAtts.map(\.previewImageData))
            #expect(rAtts.map(\.representedDocument) == wAtts.map(\.representedDocument))
            #expect(rAtts.allSatisfy { $0.data.isEmpty })

            #expect(reader.cloudModelList() == wcdb.cloudModelList())
            #expect(reader.cloudModel(with: ids.model1Id) == wcdb.cloudModel(with: ids.model1Id))
            #expect(reader.cloudModel(with: ids.modelRemovedId) == nil)

            #expect(reader.modelContextServerList().map(\.objectId) == wcdb.modelContextServerList().map(\.objectId))
            let rMCP = try #require(reader.modelContextServerWith(ids.mcp1Id))
            let wMCP = try #require(wcdb.modelContextServerWith(ids.mcp1Id))
            #expect(rMCP.name == wMCP.name && rMCP.header == wMCP.header && rMCP.lastConnected == wMCP.lastConnected && rMCP.connectionStatus == wMCP.connectionStatus && rMCP.capabilities == wMCP.capabilities && rMCP.toolsEnabled == wMCP.toolsEnabled)
            #expect(reader.modelContextServerWith(ids.mcpRemovedId) == nil)

            #expect(reader.templateList() == wcdb.templateList())
            #expect(reader.template(with: ids.tpl1Id) == wcdb.template(with: ids.tpl1Id))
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
                let db = Database(at: dbURL.path)
                defer { db.close() }
                try MigrationV0ToV1().migrate(db: db)

                let model = CloudModelV1(
                    id: "v1-model-id",
                    model_identifier: "gpt-4-turbo",
                    creation: Self.baseDate,
                    endpoint: "https://v1.example.com/v1/chat/completions",
                    token: "v1-tok",
                    headers: ["X-V1": "yes"],
                    capabilities: [.visual],
                    comment: "V1 model",
                )
                try db.insert(model, intoTable: CloudModelV1.tableName)

                let mcp = ModelContextServerV1()
                mcp.id = "v1-mcp-id"
                mcp.name = "V1 MCP"
                mcp.endpoint = "https://v1-mcp.example.com"
                mcp.header = "Bearer v1-mcp"
                mcp.toolsEnabled = .init(value: ["ping": true])
                mcp.capabilities = .init(["tools"])
                try db.insert(mcp, intoTable: ModelContextServerV1.tableName)

                let conv = ConversationV1()
                conv.id = 42
                conv.title = "Ancient V1 Chat"
                conv.creation = Self.baseDate.addingTimeInterval(100)
                conv.isFavorite = true
                conv.shouldAutoRename = false
                try db.insert(conv, intoTable: ConversationV1.tableName)

                let msg1 = MessageV1()
                msg1.id = 101
                msg1.conversationId = 42
                msg1.creation = Self.baseDate.addingTimeInterval(105)
                msg1.role = .user
                msg1.document = "V1 question"
                try db.insert(msg1, intoTable: MessageV1.tableName)

                let msg2 = MessageV1()
                msg2.id = 102
                msg2.conversationId = 42
                msg2.creation = Self.baseDate.addingTimeInterval(110)
                msg2.role = .assistant
                msg2.document = "V1 answer"
                try db.insert(msg2, intoTable: MessageV1.tableName)

                // Orphan message belonging to non-existent conversation 999 must not leak into conv 42.
                let orphanMsg = MessageV1()
                orphanMsg.id = 103
                orphanMsg.conversationId = 999
                orphanMsg.creation = Self.baseDate.addingTimeInterval(112)
                orphanMsg.role = .user
                orphanMsg.document = "Orphan"
                try db.insert(orphanMsg, intoTable: MessageV1.tableName)

                let att1 = AttachmentV1()
                att1.id = 7
                att1.messageId = 101
                att1.type = "text"
                att1.name = "first.txt"
                att1.storageSuffix = "txt"
                att1.representedDocument = "First V1 doc"
                try db.insert(att1, intoTable: AttachmentV1.tableName)

                let att2 = AttachmentV1()
                att2.id = 9
                att2.messageId = 101
                att2.type = "image"
                att2.name = "second.png"
                att2.storageSuffix = "png"
                att2.imageRepresentation = Data([0x89, 0x50, 0x4E, 0x47])
                try db.insert(att2, intoTable: AttachmentV1.tableName)

                try db.insert(MemoryV1(content: "V1 memory ignored"), intoTable: MemoryV1.tableName)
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

    // MARK: 8. Message Texts, Activity, Attachment Names & SyncSettings Decoupling (PR 3)

    @Test
    func `listMessageTexts, messageActivity, and attachmentNames match WCDB Storage with HiddenReplyFilter`() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LegacySQLiteTextParity-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let filter = HiddenReplyFilter(
            failurePrefix: "[FlowDown Error]",
            placeholders: ["Thinking finished without output any content."],
        )

        let convId: String
        let msgUserId: String
        let msgImageOnlyId: String
        do {
            let storage = try Storage.makeForTesting(databaseDir: root)
            defer { storage.db.close() }

            let conv = storage.conversationMake { $0.update(\.title, to: "Parity Text Chat") }
            convId = conv.id

            let user = storage.makeMessage(with: conv.id) {
                $0.update(\.role, to: .user)
                $0.update(\.document, to: "Question with files")
                $0.update(\.creation, to: Self.baseDate.addingTimeInterval(1))
            }
            msgUserId = user.objectId
            _ = storage.attachmentMake(with: user.objectId) {
                $0.update(\.type, to: "document")
                $0.update(\.name, to: "notes.txt")
                $0.update(\.creation, to: Self.baseDate.addingTimeInterval(1.1))
            }
            _ = storage.attachmentMake(with: user.objectId) {
                $0.update(\.type, to: "image")
                $0.update(\.name, to: "   ")
                $0.update(\.creation, to: Self.baseDate.addingTimeInterval(1.2))
            }
            let removedAtt = storage.attachmentMake(with: user.objectId) {
                $0.update(\.type, to: "document")
                $0.update(\.name, to: "deleted.txt")
                $0.update(\.creation, to: Self.baseDate.addingTimeInterval(1.3))
            }
            try storage.db.update(
                table: Attachment.tableName,
                on: [Attachment.Properties.removed],
                with: [true],
                where: Attachment.Properties.objectId == removedAtt.objectId,
            )

            _ = storage.makeMessage(with: conv.id) {
                $0.update(\.role, to: .assistant)
                $0.update(\.document, to: "Thinking finished without output any content.")
                $0.update(\.reasoningContent, to: "Deep thought process")
                $0.update(\.creation, to: Self.baseDate.addingTimeInterval(2))
            }
            _ = storage.makeMessage(with: conv.id) {
                $0.update(\.role, to: .assistant)
                $0.update(\.document, to: "[FlowDown Error] HTTP 503")
                $0.update(\.creation, to: Self.baseDate.addingTimeInterval(3))
            }
            let imageOnly = storage.makeMessage(with: conv.id) {
                $0.update(\.role, to: .assistant)
                $0.update(\.document, to: "   ")
                $0.update(\.creation, to: Self.baseDate.addingTimeInterval(4))
            }
            msgImageOnlyId = imageOnly.objectId
            _ = storage.attachmentMake(with: imageOnly.objectId) {
                $0.update(\.type, to: "image")
                $0.update(\.name, to: "chart.png")
                $0.update(\.creation, to: Self.baseDate.addingTimeInterval(4.1))
            }
            _ = storage.makeMessage(with: conv.id) {
                $0.update(\.role, to: .assistant)
                $0.update(\.document, to: "Final answer")
                $0.update(\.reasoningContent, to: "Summary thought")
                $0.update(\.creation, to: Self.baseDate.addingTimeInterval(5))
            }
            _ = storage.makeMessage(with: conv.id) {
                $0.update(\.role, to: .system)
                $0.update(\.document, to: "System prompt")
                $0.update(\.creation, to: Self.baseDate)
            }
        }
        try Self.execSQLite(["PRAGMA wal_checkpoint(TRUNCATE)", "PRAGMA journal_mode = DELETE"], at: root.appendingPathComponent("database.db"))

        let wcdb = try Storage.makeForTesting(databaseDir: root, readOnly: true)
        defer { wcdb.closeForTesting() }

        let wcdbOpensBefore = Storage.wcdbOpenCount
        let reader = LegacySQLiteReader(databaseDir: root)
        defer { reader.close() }

        let roles: Set<Message.Role> = [.user, .assistant]
        for includesReasoning in [false, true] {
            for hiding: HiddenReplyFilter? in [nil, filter] {
                let expected = wcdb.listMessageTexts(within: convId, roles: roles, includesReasoning: includesReasoning, hiding: hiding)
                let actual = reader.listMessageTexts(within: convId, roles: roles, includesReasoning: includesReasoning, hiding: hiding)
                #expect(actual == expected, "listMessageTexts parity (reasoning=\(includesReasoning), filtered=\(hiding != nil))")
            }
        }
        for hiding: HiddenReplyFilter? in [nil, filter] {
            let expected = wcdb.messageActivity(roles: roles, hiding: hiding)
            let actual = reader.messageActivity(roles: roles, hiding: hiding)
            #expect(actual == expected, "messageActivity parity (filtered=\(hiding != nil))")
        }
        let expectedNames = wcdb.attachmentNames(forMessages: [msgUserId, msgImageOnlyId])
        let actualNames = reader.attachmentNames(forMessages: [msgUserId, msgImageOnlyId])
        #expect(actualNames == expectedNames)
        #expect(actualNames[msgUserId] == ["notes.txt", "image"])
        #expect(actualNames[msgImageOnlyId] == ["chart.png"])

        // Zero additional WCDB opens occurred while querying via LegacySQLiteReader.
        #expect(Storage.wcdbOpenCount == wcdbOpensBefore)
    }

    @Test
    func `SyncSettings preserves 5.x UserDefaults key and decouples LegacyCloudKitPuller from SyncEngine and UploadQueue`() {
        let original = UserDefaults.standard.object(forKey: SyncSettings.syncEnabledDefaultsKey)
        defer {
            if let original {
                UserDefaults.standard.set(original, forKey: SyncSettings.syncEnabledDefaultsKey)
            } else {
                UserDefaults.standard.removeObject(forKey: SyncSettings.syncEnabledDefaultsKey)
            }
        }

        #expect(SyncSettings.syncEnabledDefaultsKey == "com.flowdown.storage.sync.manually.enabled")
        #expect(SyncEngine.syncEnabledDefaultsKey == SyncSettings.syncEnabledDefaultsKey)
        #expect(SyncSettings.retiredTables == ["Memory"])
        #expect(SyncEngine.retiredTables == SyncSettings.retiredTables)
        #expect(SyncSettings.isCloudSyncSupported == SyncEngine.isCloudSyncSupported)

        SyncSettings.setSyncEnabled(true)
        #expect(UserDefaults.standard.bool(forKey: "com.flowdown.storage.sync.manually.enabled") == true)
        #expect(SyncEngine.isSyncEnabled == true)
        SyncEngine.setSyncEnabled(false)
        #expect(SyncSettings.isSyncEnabled == false)

        let parsed = SyncSettings.parseCKRecordID("11111111-1111-4111-8111-111111111111:Conversation")
        #expect(parsed?.objectId == "11111111-1111-4111-8111-111111111111")
        #expect(parsed?.tableName == "Conversation")
        let uploadParsed = UploadQueue.parseCKRecordID("11111111-1111-4111-8111-111111111111:Conversation")
        #expect(uploadParsed?.objectId == parsed?.objectId && uploadParsed?.tableName == parsed?.tableName)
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
