import Foundation

package extension Date {
    var millisecondsSince1970: Int64 { Int64((timeIntervalSince1970 * 1000.0).rounded()) }

    init(millisecondsSince1970: Int64) {
        self = Date(timeIntervalSince1970: TimeInterval(millisecondsSince1970) / 1000.0)
    }
}

private enum SyncPayloadCoder {
    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        encoder.dataEncodingStrategy = .base64
        return encoder
    }()

    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        decoder.dataDecodingStrategy = .base64
        return decoder
    }()
}

struct FlowDownPayloadHeader {
    static let CompressionThreshold: Int = 1024
    static let magic: [UInt8] = [0x46, 0x6C, 0x6F, 0x77, 0x44, 0x6F, 0x77, 0x6E] // "FlowDown"
    static let version: UInt8 = 1

    enum Algorithm: UInt8, CaseIterable {
        case none = 0, lzfse = 1, zlib = 2, lz4 = 3, lzma = 4

        var compressionAlgorithm: NSData.CompressionAlgorithm? {
            switch self {
            case .lzfse: .lzfse
            case .zlib: .zlib
            case .lz4: .lz4
            case .lzma: .lzma
            case .none: nil
            }
        }
    }

    var compressionAlgorithm: Algorithm

    func encode() -> Data {
        var data = Data(Self.magic)
        data.append(Self.version)
        data.append(compressionAlgorithm.rawValue)
        return data
    }

    static func decode(from data: Data) throws -> (header: FlowDownPayloadHeader, payloadOffset: Int) {
        func headerError(_ code: Int, _ message: String) -> NSError {
            NSError(domain: "CompressionHeader", code: code, userInfo: [NSLocalizedDescriptionKey: message])
        }
        guard data.count >= 10 else { throw headerError(-1, "Data too short") }
        guard Array(data[0 ..< 8]) == Self.magic else { throw headerError(-2, "Invalid magic number") }
        guard data[8] == Self.version else { throw headerError(-3, "Unsupported version") }
        guard let alg = Algorithm(rawValue: data[9]) else { throw headerError(-4, "Unknown algorithm") }
        return (FlowDownPayloadHeader(compressionAlgorithm: alg), 10)
    }
}

extension Storage {
    static func encodePayloadSyncable(_ value: some Codable) throws -> Data {
        let jsonData = try SyncPayloadCoder.encoder.encode(value)
        if jsonData.count >= FlowDownPayloadHeader.CompressionThreshold,
           let compressed = try? (jsonData as NSData).compressed(using: .lzfse) as Data
        {
            return FlowDownPayloadHeader(compressionAlgorithm: .lzfse).encode() + compressed
        }
        return FlowDownPayloadHeader(compressionAlgorithm: .none).encode() + jsonData
    }

    static func decodePayloadSyncable<T: Codable>(_: T.Type, _ data: Data) throws -> T {
        guard !data.isEmpty else {
            throw NSError(domain: "Storage.decodePayloadSyncable", code: -100, userInfo: [NSLocalizedDescriptionKey: "Empty data"])
        }
        let (header, offset) = try FlowDownPayloadHeader.decode(from: data)
        let payload = data.subdata(in: offset ..< data.count)
        let jsonData: Data
        if let alg = header.compressionAlgorithm.compressionAlgorithm {
            do {
                jsonData = try (payload as NSData).decompressed(using: alg) as Data
            } catch {
                throw NSError(domain: "Storage.decodePayloadSyncable", code: -2, userInfo: [NSLocalizedDescriptionKey: "Decompression failed"])
            }
        } else {
            jsonData = payload
        }
        return try SyncPayloadCoder.decoder.decode(T.self, from: jsonData)
    }
}

public protocol TableNamed {
    static var tableName: String { get }
}

package protocol LegacySyncPayloadObject: AnyObject, Codable, TableNamed {
    var objectId: String { get }
    var modified: Date { get set }
    func encodePayload() throws -> Data
    static func decodePayload(_ data: Data) throws -> Self
}

package extension LegacySyncPayloadObject {
    func encodePayload() throws -> Data { try Storage.encodePayloadSyncable(self) }
    static func decodePayload(_ data: Data) throws -> Self { try Storage.decodePayloadSyncable(Self.self, data) }
}

extension CloudModel: LegacySyncPayloadObject {}
extension ModelContextServer: LegacySyncPayloadObject {}
extension Conversation: LegacySyncPayloadObject {}
extension Message: LegacySyncPayloadObject {}
extension Attachment: LegacySyncPayloadObject {}
extension ChatTemplateRecord: LegacySyncPayloadObject {}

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
