import Foundation

public final class Attachment: Identifiable, Codable, TableNamed, Updatable {
    public static let tableName: String = "Attachment"
    public var id: String { objectId }

    public package(set) var objectId: String = UUID().uuidString
    public package(set) var deviceId: String = Storage.deviceId
    public package(set) var messageId: String = ""
    public package(set) var data: Data = .init()
    public package(set) var previewImageData: Data = .init()
    public package(set) var imageRepresentation: Data = .init()
    public package(set) var representedDocument: String = ""
    public package(set) var type: String = ""
    public package(set) var name: String = ""
    public package(set) var storageSuffix: String = ""
    public package(set) var removed: Bool = false
    public package(set) var creation: Date = .now
    public var modified: Date = .now

    // In-memory metadata for large truncated text attachments (never encoded into SQLite).
    public var conversationFile: String? = nil
    public var isTruncated: Bool = false
    public var totalLines: Int? = nil
    public var totalCharacters: Int? = nil
    public var originalByteCount: Int64? = nil

    public enum CodingKeys: String, CodingKey {
        case objectId, deviceId, messageId, data, previewImageData, imageRepresentation
        case representedDocument, type, name, storageSuffix, removed, creation, modified
    }

    public init(deviceId: String) { self.deviceId = deviceId }
    public func markModified(_ date: Date = .now) { modified = date }
}
