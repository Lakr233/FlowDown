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

    typealias BlobPair = (message: String, attachment: String, blobs: [Data])
    static let blobSize = 128 * 1024

    static func randomBytes(_ count: Int) -> Data { Data((0 ..< count).map { _ in UInt8.random(in: .min ... .max) }) }
    static func randomBlobs(size: Int = blobSize, count: Int = 3) -> [Data] { (0 ..< count).map { _ in randomBytes(size) } }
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

    static func addBlobMessage(to convID: String, title: String, document: String? = nil, rich: Bool = false, in storage: Storage) -> (BlobPair, Attachment) {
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

enum LegacyCloudKitTestRecord {
    static let zoneID = CKRecordZone.ID(zoneName: "FlowDownSync", ownerName: CKCurrentUserDefaultName)
    static let recordType: CKRecord.RecordType = "SyncObject"

    static func recordName(objectId: String, tableName: String) -> String {
        "\(objectId)\(SyncSettings.ckRecordIDSeparator)\(tableName)"
    }

    static func recordID(_ recordName: String) -> CKRecord.ID {
        CKRecord.ID(recordName: recordName, zoneID: zoneID)
    }

    static func serverRecord(recordName: String, payload: Data?, modifiedMilliseconds: Int64) -> CKRecord {
        let record = CKRecord(recordType: recordType, recordID: recordID(recordName))
        record.encryptedValues["payload"] = payload
        record.lastModifiedMilliseconds = modifiedMilliseconds
        return record
    }

    static func serverRecord(for object: any Syncable, tableName: String, modifiedDeltaMs: Int64 = 0) throws -> CKRecord {
        serverRecord(
            recordName: recordName(objectId: object.objectId, tableName: tableName),
            payload: try object.encodePayload(),
            modifiedMilliseconds: object.modified.millisecondsSince1970 + modifiedDeltaMs,
        )
    }
}
