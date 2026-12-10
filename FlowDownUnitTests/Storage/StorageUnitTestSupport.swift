import CloudKit
import Foundation
import MarkdownParser
import SQLite3
@testable import Storage
import class Storage.Attachment
import Testing

enum StorageUnitTestSupport {
    static let coreTables = [Conversation.tableName, Message.tableName, Attachment.tableName]

    static func makeTempDir(_ name: String = "StorageTests") throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("\(name)/\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func makeDefaults(_ name: String = "StorageTests") throws -> (defaults: UserDefaults, suite: String) {
        let suite = "\(name).\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
    }

    static func withStorage(_ body: (Storage) throws -> Void) throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try body(Storage.makeForTesting(databaseDir: dir))
    }

    static func randomBytes(_ count: Int) -> Data { Data((0 ..< count).map { _ in UInt8.random(in: .min ... .max) }) }
    static func randomBlobs(size: Int = RemovedContentFixture.blobSize, count: Int = 3) -> [Data] { (0 ..< count).map { _ in randomBytes(size) } }
    static func makeCloudModel(id: String = "synced-model", token: String = "synced-token") -> CloudModel {
        CloudModel(deviceId: Storage.deviceId, model_identifier: id, endpoint: "https://example.com/v1/chat/completions", token: token)
    }

    static func writeFiles(_ files: [String: Data], in root: URL) throws {
        for (path, data) in files {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
        }
    }

    static func importDatabase(from archive: URL, into target: Storage) async throws {
        try await withCheckedContinuation { cont in target.importDatabase(from: archive) { cont.resume(returning: $0) } }.get()
    }

    static func addBlobMessage(to convID: String, title: String, document: String? = nil, rich: Bool = false, in storage: Storage) -> (RemovedContentFixture.Pair, Attachment) {
        let blobs = randomBlobs()
        let doc = document ?? "\(title) document"
        let msg = storage.makeMessage(with: convID) {
            $0.update(\.role, to: .user)
            $0.update(\.document, to: doc)
            guard rich else { return }
            var search = Message.WebSearchStatus()
            search.queries = ["query"]
            $0.update(\.reasoningContent, to: "\(title) reasoning")
            $0.assign(\.documentNodes, to: MarkdownParser().parse("**\(title)** nodes").document)
            $0.assign(\.webSearchStatus, to: search)
            $0.assign(\.toolStatus, to: Message.ToolStatus(name: "tool", state: 1, message: "tool result"))
            $0.assign(\.metadata, to: Data("metadata".utf8))
        }
        let att = storage.attachmentMake(with: msg.id) {
            $0.update(\.type, to: "image")
            $0.update(\.name, to: rich ? title : doc)
            $0.update(\.data, to: blobs[0])
            $0.update(\.previewImageData, to: blobs[1])
            $0.update(\.imageRepresentation, to: blobs[2])
            if rich { $0.update(\.representedDocument, to: "\(title) text") }
        }
        return ((msg.id, att.id, blobs), att)
    }
}

enum SQLiteProbe {
    struct Failure: Error, CustomStringConvertible { let description: String }
    static let jsonColumns: Set<String> = ["documentNodes", "webSearchStatus", "toolStatus"]
    static func text(_ value: Int) -> Data { Data(String(value).utf8) }

    static func copyDatabaseFiles(from src: URL, to dst: URL) throws {
        for name in ["database.db-wal", "database.db"] where FileManager.default.fileExists(atPath: src.appendingPathComponent(name).path) {
            try FileManager.default.copyItem(at: src.appendingPathComponent(name), to: dst.appendingPathComponent(name))
        }
    }
    static func copyDatabase(of dir: URL) throws -> URL {
        let dst = try StorageUnitTestSupport.makeTempDir("SQLiteCopy")
        try copyDatabaseFiles(from: dir, to: dst)
        return dst
    }
    static func withCopy<T>(of dir: URL, _ body: (URL) throws -> T) throws -> T {
        let copy = try copyDatabase(of: dir)
        defer { try? FileManager.default.removeItem(at: copy) }
        return try body(copy)
    }
    static func databaseFiles(in dir: URL) throws -> [String: Data] {
        try Dictionary(uniqueKeysWithValues: ["database.db", "database.db-wal"].compactMap { name -> (String, Data)? in
            let file = dir.appendingPathComponent(name)
            return FileManager.default.fileExists(atPath: file.path) ? (name, try Data(contentsOf: file)) : nil
        })
    }
    static func withHandle<T>(in dir: URL, readOnly: Bool = false, _ body: (OpaquePointer) throws -> T) throws -> T {
        var handle: OpaquePointer?
        let path = dir.appendingPathComponent("database.db").path
        guard sqlite3_open_v2(path, &handle, readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let handle else {
            sqlite3_close(handle)
            throw Failure(description: "open \(path)")
        }
        defer { sqlite3_close(handle) }
        sqlite3_busy_timeout(handle, 5000)
        return try body(handle)
    }
    static func execute(_ statements: [String], in dir: URL) throws {
        try withHandle(in: dir) { handle in
            for sql in statements {
                var err: UnsafeMutablePointer<CChar>?
                guard sqlite3_exec(handle, sql, nil, nil, &err) == SQLITE_OK else {
                    let msg = err.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(handle))
                    sqlite3_free(err)
                    throw Failure(description: "\(sql): \(msg)")
                }
            }
        }
    }
    private static func query<Cell>(_ sql: String, in dir: URL, readOnly: Bool = false, decode: (OpaquePointer, Int32) -> Cell) throws -> ([String], [[Cell]]) {
        try withHandle(in: dir, readOnly: readOnly) { handle in
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw Failure(description: String(cString: sqlite3_errmsg(handle))) }
            defer { sqlite3_finalize(stmt) }
            let count = sqlite3_column_count(stmt)
            var rows: [[Cell]] = []
            while true {
                let step = sqlite3_step(stmt)
                if step == SQLITE_DONE { return ((0 ..< count).map { String(cString: sqlite3_column_name(stmt, $0)) }, rows) }
                guard step == SQLITE_ROW else { throw Failure(description: String(cString: sqlite3_errmsg(handle))) }
                rows.append((0 ..< count).map { decode(stmt, $0) })
            }
        }
    }
    private static func queryData(_ sql: String, in dir: URL) throws -> ([String], [[Data]]) {
        try query(sql, in: dir) { stmt, col in sqlite3_column_blob(stmt, col).map { Data(bytes: $0, count: Int(sqlite3_column_bytes(stmt, col))) } ?? Data() }
    }
    static func int(_ sql: String, in dir: URL, readOnly: Bool = true) throws -> Int {
        try #require(query(sql, in: dir, readOnly: readOnly) { Int(sqlite3_column_int64($0, $1)) }.1.first?.first)
    }
    static func count(_ table: String, where condition: String = "1", in dir: URL) throws -> Int { try int("SELECT COUNT(*) FROM \(table) WHERE \(condition)", in: dir) }
    static func textRows(_ sql: String, in dir: URL) throws -> [[String]] { try query(sql, in: dir) { stmt, col in sqlite3_column_text(stmt, col).map { String(cString: $0) } ?? "NULL" }.1 }
    static func dataRows(_ sql: String, in dir: URL) throws -> [[Data]] { try queryData(sql, in: dir).1 }
    static func userVersion(ofCopyOf dir: URL) throws -> Int { try withCopy(of: dir) { try int("PRAGMA user_version", in: $0, readOnly: false) } }
    static func setUserVersion(_ version: Int, in dir: URL) throws { try execute(["PRAGMA user_version = \(version)"], in: dir) }
    static func schema(ofCopyOf dir: URL) throws -> Set<String> {
        try withCopy(of: dir) { copy in
            var lines: Set<String> = []
            for obj in try textRows("SELECT type, name, tbl_name, sql FROM sqlite_master", in: copy) {
                lines.insert(obj.joined(separator: " | "))
                if obj[0] == "table" {
                    for col in try textRows("PRAGMA table_info(\"\(obj[1])\")", in: copy) { lines.insert("column \(obj[1]).\(col.dropFirst().joined(separator: " "))") }
                }
            }
            return lines
        }
    }
    static func differences(_ sql: String, between first: URL, and second: URL) throws -> [String] {
        let ((c1, r1), (c2, r2)) = try (queryData(sql, in: first), queryData(sql, in: second))
        guard c1 == c2 else { return ["columns \(c1) and \(c2)"] }
        guard r1.count == r2.count else { return ["\(r1.count) and \(r2.count) rows"] }
        func norm(_ data: Data, col: String) throws -> Data {
            jsonColumns.contains(col) ? try JSONSerialization.data(withJSONObject: JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed), options: [.sortedKeys, .fragmentsAllowed]) : data
        }
        return try zip(r1, r2).enumerated().flatMap { row, pair in
            try c1.enumerated().compactMap { col, name in try norm(pair.0[col], col: name) == norm(pair.1[col], col: name) ? nil : "\(row) \(name)" }
        }
    }
}

final class SyncTestEnv {
    static let zoneID = CKRecordZone.ID(zoneName: "FlowDownSync", ownerName: CKCurrentUserDefaultName)
    static let recordType: CKRecord.RecordType = "SyncObject"

    let directory: URL
    let storage: Storage
    let engine: SyncEngine
    let mock: MockSyncEngine
    private let ownsDirectory: Bool

    init(directory existing: URL? = nil, storage existingStorage: Storage? = nil) throws {
        ownsDirectory = existingStorage == nil && existing == nil
        directory = try existingStorage?.databaseDir ?? existing ?? StorageUnitTestSupport.makeTempDir("SyncTests")
        storage = try existingStorage ?? Storage.makeForTesting(databaseDir: directory)
        let id = "iCloud.wiki.qaq.flowdown.tests.\(UUID().uuidString)"
        engine = SyncEngine(storage: storage, containerIdentifier: id, mode: .mock, automaticallySync: false)
        mock = Self.makeMock(engine: engine, containerID: id)
    }

    func tearDown() { if ownsDirectory { try? FileManager.default.removeItem(at: directory) } }
    static func with(isolation: isolated (any Actor)? = #isolation, _ body: (SyncTestEnv) async throws -> Void) async throws {
        let env = try SyncTestEnv()
        defer { env.tearDown() }
        try await body(env)
    }
    static func makeMock(engine: SyncEngine, containerID: String = "iCloud.wiki.qaq.flowdown.tests.\(UUID().uuidString)") -> MockSyncEngine {
        MockSyncEngine(database: MockCloudContainer.createContainer(identifier: containerID).privateCloudDatabase, parentSyncEngine: engine, state: MockSyncEngineState(), delegate: engine)
    }
    static func recordName(objectId: String, tableName: String) -> String { "\(objectId)\(UploadQueue.CKRecordIDSeparator)\(tableName)" }
    static func recordID(_ recordName: String) -> CKRecord.ID { CKRecord.ID(recordName: recordName, zoneID: zoneID) }
    static func recordID(objectId: String, tableName: String) -> CKRecord.ID { recordID(recordName(objectId: objectId, tableName: tableName)) }
    static func objectId(of recordID: CKRecord.ID) -> String? { UploadQueue.parseCKRecordID(recordID.recordName)?.objectId }
    static func metadata(recordName: String) -> SyncMetadata { SyncMetadata(record: CKRecord(recordType: recordType, recordID: recordID(recordName))) }
    static func findMetadata(recordName: String, in storage: Storage) throws -> SyncMetadata? {
        try storage.findSyncMetadata(zoneName: zoneID.zoneName, ownerName: zoneID.ownerName, recordName: recordName)
    }
    static func sentSaveRecordID(queueId: UploadQueue.ID, objectId: String) -> CKRecord.ID {
        recordID("\(queueId)\(SyncEngine.CKRecordSentQueueIdSeparator)\(objectId)\(SyncEngine.CKRecordSentQueueIdSeparator)\(Storage.deviceId)")
    }
    static func serverRecord(recordName: String, payload: Data?, modifiedMilliseconds: Int64) -> CKRecord {
        let record = CKRecord(recordType: recordType, recordID: recordID(recordName))
        record.encryptedValues["payload"] = payload
        record.lastModifiedMilliseconds = modifiedMilliseconds
        return record
    }
    static func serverRecord(for object: any Syncable, tableName: String, modifiedDeltaMs: Int64 = 0) throws -> CKRecord {
        serverRecord(recordName: recordName(objectId: object.objectId, tableName: tableName), payload: try object.encodePayload(), modifiedMilliseconds: object.modified.millisecondsSince1970 + modifiedDeltaMs)
    }
    func nextBatch(using overrideMock: MockSyncEngine? = nil) async -> CKSyncEngine.RecordZoneChangeBatch? {
        await engine.nextRecordZoneChangeBatch(reason: .manual, options: CKSyncEngine.SendChangesOptions(), syncEngine: overrideMock ?? mock)
    }
    func nextBatchForQueue(_ queue: [UploadQueue], deletionsAsSaves: Bool = false, freshMock: Bool = false) async -> CKSyncEngine.RecordZoneChangeBatch? {
        let target = freshMock ? Self.makeMock(engine: engine) : mock
        target.state.add(pendingRecordZoneChanges: queue.map {
            $0.changes == .delete && !deletionsAsSaves ? .deleteRecord(Self.recordID($0.ckRecordID)) : .saveRecord(Self.sentSaveRecordID(queueId: $0.id, objectId: $0.objectId))
        })
        return await nextBatch(using: target)
    }
    func fetch(modifications: [CKRecord] = [], deletions: [CKRecord.ID] = []) async {
        await engine.handleEvent(.fetchedRecordZoneChanges(modifications: modifications, deletions: deletions.map { (recordID: $0, recordType: Self.recordType) }), syncEngine: mock)
    }
    func fetchRecordNames(modifications: [String] = [], deletions: [String] = []) async {
        await fetch(modifications: modifications.map { CKRecord(recordType: Self.recordType, recordID: Self.recordID($0)) }, deletions: deletions.map(Self.recordID))
    }
    @discardableResult
    static func markUploaded<T: Syncable>(_ object: T, in storage: Storage) throws -> String {
        try storage.pendingUploadDequeueDeleted(by: [(objectId: object.objectId, tableName: T.tableName)])
        let name = recordName(objectId: object.objectId, tableName: T.tableName)
        try storage.syncMetadataUpdate([metadata(recordName: name)])
        #expect(try storage.pendingUploadList(tables: [T.tableName]).allSatisfy { $0.objectId != object.objectId } && findMetadata(recordName: name, in: storage) != nil)
        return name
    }
}

struct StoredObjects {
    var conversations: [String: Conversation] = [:]
    var messages: [String: Message] = [:]
    var attachments: [String: Attachment] = [:]
    var contents: [String: Data] = [:]

    static func load(from storage: Storage) throws -> StoredObjects {
        let lastID = try #require(storage.pendingUploadList(tables: StorageUnitTestSupport.coreTables).map(\.id).max())
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var result = StoredObjects()
        for entry in storage.pendingUploadList(queueIds: Array(0 ... lastID), queryRealObject: true) {
            result.contents["UploadQueue \(entry.id)"] = Data("\(entry.tableName) \(entry.objectId) \(entry.changes) \(entry.state) \(entry.failCount)".utf8)
            let key = "\(entry.tableName) \(entry.objectId)"
            if let obj = entry.realObject {
                result.contents[key] = try encoder.encode(obj)
                switch obj {
                case let conv as Conversation: result.conversations[conv.objectId] = conv
                case let msg as Message: result.messages[msg.objectId] = msg
                case let att as Attachment: result.attachments[att.objectId] = att
                default: Issue.record("no row for the queued upload of \(key)")
                }
            } else { Issue.record("no row for the queued upload of \(key)") }
        }
        return result
    }
}

struct RemovedContentFixture {
    typealias Pair = (message: String, attachment: String, blobs: [Data])
    static let blobSize = 128 * 1024

    let conversation: String
    let inUse: Pair
    let removed: Pair
    let removedAttachmentPayload: Data
    let removedConversation: String
    let cascaded: Pair
    let orphan: (conversation: String, pair: Pair)?

    var expectedChanges: [String: UploadQueue.Changes] {
        [
            conversation: .insert, inUse.message: .insert, inUse.attachment: .insert,
            removed.message: .delete, removed.attachment: .delete,
            removedConversation: .delete, cascaded.message: .delete, cascaded.attachment: .delete,
        ].merging(orphan.map { [$0.conversation: .delete, $0.pair.message: .insert, $0.pair.attachment: .insert] } ?? [:]) { _, new in new }
    }

    init(in storage: Storage, includeOrphan: Bool = false) throws {
        conversation = storage.conversationMake { $0.update(\.title, to: "In use") }.id
        inUse = StorageUnitTestSupport.addBlobMessage(to: conversation, title: "In use", rich: true, in: storage).0
        let removedBuilt = StorageUnitTestSupport.addBlobMessage(to: conversation, title: "Removed", rich: true, in: storage)
        removed = removedBuilt.0
        removedAttachmentPayload = try removedBuilt.1.encodePayload()
        storage.delete(messageIdentifier: removed.message)
        removedConversation = storage.conversationMake { $0.update(\.title, to: "Removed") }.id
        cascaded = StorageUnitTestSupport.addBlobMessage(to: removedConversation, title: "Cascaded", rich: true, in: storage).0
        storage.conversationRemove(conversationWith: removedConversation)
        if includeOrphan {
            let conv = storage.conversationMake { $0.update(\.title, to: "Removed alone") }.id
            storage.conversationRemove(conversationWith: conv)
            orphan = (conv, StorageUnitTestSupport.addBlobMessage(to: conv, title: "Orphan", rich: true, in: storage).0)
        } else {
            orphan = nil
        }
        let objects = try StoredObjects.load(from: storage)
        let expected = includeOrphan ? 4 : 3
        #expect(objects.conversations.count == (includeOrphan ? 3 : 2) && objects.messages.count == expected && objects.attachments.count == expected && objects.messages.values.filter(\.removed).count == 2 && objects.attachments.values.filter(\.removed).count == 2)
    }

    func expectContentInUse(in storage: Storage) {
        let (convs, msgs, atts) = (storage.conversationList(), storage.listMessages(within: conversation), storage.attachment(for: inUse.message))
        #expect(convs.map(\.id) == [conversation] && convs.map(\.title) == ["In use"])
        #expect(msgs.map(\.id) == [inUse.message] && msgs.map(\.document) == ["In use document"] && msgs.map(\.reasoningContent) == ["In use reasoning"] && msgs.map(\.metadata) == [Data("metadata".utf8)])
        #expect(atts.map(\.id) == [inUse.attachment] && atts.map(\.representedDocument) == ["In use text"] && atts.map { [$0.data, $0.previewImageData, $0.imageRepresentation] } == [inUse.blobs])
    }

    func expectRemovedIdentityPreserved(between first: URL, and second: URL) throws {
        for (table, cols) in [
            ("Message", "objectId, deviceId, conversationId, creation, role, thinkingDuration, isThinkingFold, removed, modified"),
            ("Attachment", "objectId, deviceId, messageId, type, name, storageSuffix, removed, creation, modified"),
        ] {
            let rows = try SQLiteProbe.dataRows("SELECT \(cols) FROM \(table) WHERE removed = 1 ORDER BY objectId", in: first)
            #expect(try rows.count == 2 && rows == SQLiteProbe.dataRows("SELECT \(cols) FROM \(table) WHERE removed = 1 ORDER BY objectId", in: second))
        }
    }

    func expectEmptiedRemovedRows(in storage: Storage) throws {
        let objects = try StoredObjects.load(from: storage)
        for id in [removed.message, cascaded.message] {
            let msg = try #require(objects.messages[id])
            var emptySearch = Message.WebSearchStatus()
            emptySearch.id = msg.webSearchStatus.id
            var emptyTool = Message.ToolStatus()
            emptyTool.id = msg.toolStatus.id
            #expect(msg.removed && msg.document.isEmpty && msg.reasoningContent.isEmpty && msg.documentNodes.isEmpty && msg.metadata == nil && msg.webSearchStatus == emptySearch && msg.toolStatus == emptyTool)
        }
        for id in [removed.attachment, cascaded.attachment] {
            let att = try #require(objects.attachments[id])
            #expect(att.removed && att.data.isEmpty && att.previewImageData.isEmpty && att.imageRepresentation.isEmpty && att.representedDocument.isEmpty)
        }
    }

    func expectSavedPayloads(in batch: CKSyncEngine.RecordZoneChangeBatch) throws {
        var blobs: [String: [Data]] = [:]
        var docs: [String: String] = [:]
        for record in batch.recordsToSave {
            let payload = try #require(record.payloadData)
            switch UploadQueue.parseCKRecordID(record.recordID.recordName)?.tableName {
            case Attachment.tableName:
                let att = try Attachment.decodePayload(payload)
                #expect(!att.removed)
                blobs[att.objectId] = [att.data, att.previewImageData, att.imageRepresentation]
            case Message.tableName:
                let msg = try Message.decodePayload(payload)
                #expect(!msg.removed)
                docs[msg.objectId] = msg.document
            default: #expect(try !Conversation.decodePayload(payload).removed)
            }
        }
        #expect(blobs == (orphan.map { [inUse.attachment: inUse.blobs, $0.pair.attachment: $0.pair.blobs] } ?? [inUse.attachment: inUse.blobs]))
        #expect(docs == (orphan.map { [inUse.message: "In use document", $0.pair.message: "Orphan document"] } ?? [inUse.message: "In use document"]))
    }
}
