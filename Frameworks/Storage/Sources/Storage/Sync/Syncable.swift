import Foundation
import WCDBSwift

public protocol TableNamed {
    static var tableName: String { get }
}

enum SyncColumn {
    static var objectId: Column { Column(named: "objectId") }
    static var creation: Column { Column(named: "creation") }
    static var modified: Column { Column(named: "modified") }
    static var removed: Column { Column(named: "removed") }
}

package protocol Syncable: AnyObject, TableCodable, Codable, TableNamed {
    var objectId: String { get }
    var deviceId: String { get }
    var creation: Date { get set }
    var modified: Date { get set }
    var removed: Bool { get set }
    func markModified(_ date: Date)
    func encodePayload() throws -> Data
    static func decodePayload(_ data: Data) throws -> Self
    func clearContentForExport()
}

package extension Syncable {
    func encodePayload() throws -> Data { try Storage.encodePayloadSyncable(self) }
    static func decodePayload(_ data: Data) throws -> Self { try Storage.decodePayloadSyncable(Self.self, data) }
    func clearContentForExport() {}
}

public extension ColumnCodableBase where Self: RawRepresentable, RawValue == String {
    static var columnType: ColumnType { .text }
}

public extension ColumnEncodable where Self: RawRepresentable, RawValue == String {
    func archivedValue() -> WCDBSwift.Value { .init(rawValue) }
}

public extension ColumnDecodable where Self: RawRepresentable, RawValue == String {
    init?(with value: WCDBSwift.Value) { self.init(rawValue: value.stringValue) }
}

public protocol JSONBlobColumnCodable: Codable, ColumnCodable {}

public extension JSONBlobColumnCodable {
    init?(with value: WCDBSwift.Value) {
        guard let object = try? JSONDecoder().decode(Self.self, from: value.dataValue) else { return nil }
        self = object
    }

    func archivedValue() -> WCDBSwift.Value {
        do {
            return .init(try JSONEncoder().encode(self))
        } catch {
            assertionFailure("Failed to encode \(Self.self): \(error)")
            return .init(Data())
        }
    }

    static var columnType: WCDBSwift.ColumnType { .BLOB }
}

package protocol Int32ColumnEnum: RawRepresentable, Codable, Equatable, ColumnCodable, ExpressionConvertible where RawValue == Int {}

package extension Int32ColumnEnum {
    init?(with value: WCDBSwift.Value) { self.init(rawValue: value.intValue) }
    func archivedValue() -> WCDBSwift.Value { Value(Int32(rawValue)) }
    static var columnType: WCDBSwift.ColumnType { .integer32 }
    func asExpression() -> WCDBSwift.Expression { WCDBSwift.Expression(integerLiteral: rawValue) }
}

extension KeyedDecodingContainer {
    func decodeOrDefault<T: Decodable>(_ key: Key, default defaultValue: @autoclosure () -> T) throws -> T {
        try decodeIfPresent(T.self, forKey: key) ?? defaultValue()
    }
}

extension Hasher {
    mutating func combineAll(_ values: (any Hashable)...) {
        for value in values { value.hash(into: &self) }
    }
}

extension CloudModel: Syncable {}
extension ModelContextServer: Syncable {}
extension Conversation: Syncable {}
extension Message: Syncable {}
extension Attachment: Syncable {}
extension ChatTemplateRecord: Syncable {}
extension ConversationSummary: Syncable {}
extension Memory: Syncable {}
