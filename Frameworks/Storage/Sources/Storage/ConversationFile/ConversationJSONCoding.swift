import Foundation

// Encoder and decoder between Codable types and `ConversationJSON`, so model types go straight to the canonical writer.

extension ConversationJSON: Codable {
    public init(from decoder: any Decoder) throws {
        if let direct = decoder as? JSONValueDecoderImpl {
            self = direct.value
            return
        }
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let value = try? container.decode(Bool.self) { self = .bool(value) }
        else if let value = try? container.decode(Int64.self) { self = .int(value) }
        else if let value = try? container.decode(Double.self) { self = .double(value) }
        else if let value = try? container.decode(String.self) { self = .string(value) }
        else if let value = try? container.decode([ConversationJSON].self) { self = .array(value) }
        else { self = .object(try container.decode([String: ConversationJSON].self)) }
    }

    public func encode(to encoder: any Encoder) throws {
        if let direct = encoder as? JSONValueEncoderImpl {
            direct.store(.value(self))
            return
        }
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case let .bool(value): try container.encode(value)
        case let .int(value): try container.encode(value)
        case let .double(value): try container.encode(value)
        case let .string(value): try container.encode(value)
        case let .array(value): try container.encode(value)
        case let .object(value): try container.encode(value)
        }
    }
}

public enum ConversationJSONCoding {
    public static func encode(_ value: some Encodable) throws -> ConversationJSON {
        if let direct = value as? ConversationJSON { return direct }
        let encoder = JSONValueEncoderImpl(codingPath: [])
        try value.encode(to: encoder)
        return encoder.resolved() ?? .object([:])
    }

    public static func decode<T: Decodable>(_: T.Type, from value: ConversationJSON) throws -> T {
        if T.self == ConversationJSON.self { return value as! T }
        return try T(from: JSONValueDecoderImpl(value: value, codingPath: []))
    }
}

// MARK: - Encoder

final class JSONValueEncoderImpl: Encoder {
    final class ObjectBox { var fields: [String: Node] = [:] }
    final class ArrayBox { var items: [Node] = [] }
    enum Node {
        case value(ConversationJSON)
        case object(ObjectBox)
        case array(ArrayBox)
        case encoder(JSONValueEncoderImpl)

        func resolve() -> ConversationJSON? {
            switch self {
            case let .value(value): value
            case let .object(box): .object(box.fields.compactMapValues { $0.resolve() })
            case let .array(box): .array(box.items.map { $0.resolve() ?? .object([:]) })
            case let .encoder(encoder): encoder.resolved()
            }
        }
    }

    let codingPath: [any CodingKey]
    var userInfo: [CodingUserInfoKey: Any] = [:]
    private(set) var node: Node?

    init(codingPath: [any CodingKey]) { self.codingPath = codingPath }

    func store(_ node: Node) { self.node = node }
    func resolved() -> ConversationJSON? { node?.resolve() }

    func objectBox() -> ObjectBox {
        if case let .object(box) = node { return box }
        let box = ObjectBox()
        node = .object(box)
        return box
    }

    func arrayBox() -> ArrayBox {
        if case let .array(box) = node { return box }
        let box = ArrayBox()
        node = .array(box)
        return box
    }

    func container<Key: CodingKey>(keyedBy _: Key.Type) -> KeyedEncodingContainer<Key> {
        KeyedEncodingContainer(KeyedEncoder<Key>(box: objectBox(), codingPath: codingPath))
    }

    func unkeyedContainer() -> any UnkeyedEncodingContainer { UnkeyedEncoder(box: arrayBox(), codingPath: codingPath) }
    func singleValueContainer() -> any SingleValueEncodingContainer { SingleEncoder(encoder: self) }

    static func encodeNode(_ value: some Encodable, codingPath: [any CodingKey]) throws -> Node {
        if let direct = value as? ConversationJSON { return .value(direct) }
        let child = JSONValueEncoderImpl(codingPath: codingPath)
        try value.encode(to: child)
        return .encoder(child)
    }

    struct KeyedEncoder<Key: CodingKey>: KeyedEncodingContainerProtocol {
        let box: ObjectBox
        let codingPath: [any CodingKey]

        mutating func encodeNil(forKey key: Key) throws { box.fields[key.stringValue] = .value(.null) }
        mutating func encode(_ value: Bool, forKey key: Key) throws { box.fields[key.stringValue] = .value(.bool(value)) }
        mutating func encode(_ value: String, forKey key: Key) throws { box.fields[key.stringValue] = .value(.string(value)) }
        mutating func encode(_ value: Double, forKey key: Key) throws { box.fields[key.stringValue] = .value(.double(value)) }
        mutating func encode(_ value: Float, forKey key: Key) throws { box.fields[key.stringValue] = .value(.double(Double(value))) }
        mutating func encode(_ value: Int, forKey key: Key) throws { box.fields[key.stringValue] = .value(.int(Int64(value))) }
        mutating func encode(_ value: Int8, forKey key: Key) throws { box.fields[key.stringValue] = .value(.int(Int64(value))) }
        mutating func encode(_ value: Int16, forKey key: Key) throws { box.fields[key.stringValue] = .value(.int(Int64(value))) }
        mutating func encode(_ value: Int32, forKey key: Key) throws { box.fields[key.stringValue] = .value(.int(Int64(value))) }
        mutating func encode(_ value: Int64, forKey key: Key) throws { box.fields[key.stringValue] = .value(.int(value)) }
        mutating func encode(_ value: UInt, forKey key: Key) throws { box.fields[key.stringValue] = .value(.int(Int64(value))) }
        mutating func encode(_ value: UInt8, forKey key: Key) throws { box.fields[key.stringValue] = .value(.int(Int64(value))) }
        mutating func encode(_ value: UInt16, forKey key: Key) throws { box.fields[key.stringValue] = .value(.int(Int64(value))) }
        mutating func encode(_ value: UInt32, forKey key: Key) throws { box.fields[key.stringValue] = .value(.int(Int64(value))) }
        mutating func encode(_ value: UInt64, forKey key: Key) throws { box.fields[key.stringValue] = .value(.int(Int64(value))) }
        mutating func encode(_ value: some Encodable, forKey key: Key) throws {
            box.fields[key.stringValue] = try JSONValueEncoderImpl.encodeNode(value, codingPath: codingPath + [key])
        }

        mutating func nestedContainer<NestedKey: CodingKey>(keyedBy _: NestedKey.Type, forKey key: Key) -> KeyedEncodingContainer<NestedKey> {
            let nested = ObjectBox()
            box.fields[key.stringValue] = .object(nested)
            return KeyedEncodingContainer(KeyedEncoder<NestedKey>(box: nested, codingPath: codingPath + [key]))
        }

        mutating func nestedUnkeyedContainer(forKey key: Key) -> any UnkeyedEncodingContainer {
            let nested = ArrayBox()
            box.fields[key.stringValue] = .array(nested)
            return UnkeyedEncoder(box: nested, codingPath: codingPath + [key])
        }

        mutating func superEncoder() -> any Encoder { superEncoder(forKey: Key(stringValue: "super")!) }
        mutating func superEncoder(forKey key: Key) -> any Encoder {
            let child = JSONValueEncoderImpl(codingPath: codingPath + [key])
            box.fields[key.stringValue] = .encoder(child)
            return child
        }
    }

    struct IndexKey: CodingKey {
        var stringValue: String { "Index \(intValue ?? 0)" }
        var intValue: Int?
        init(_ index: Int) { intValue = index }
        init?(stringValue _: String) { nil }
        init?(intValue: Int) { self.intValue = intValue }
    }

    struct UnkeyedEncoder: UnkeyedEncodingContainer {
        let box: ArrayBox
        let codingPath: [any CodingKey]
        var count: Int { box.items.count }

        mutating func encodeNil() throws { box.items.append(.value(.null)) }
        mutating func encode(_ value: Bool) throws { box.items.append(.value(.bool(value))) }
        mutating func encode(_ value: String) throws { box.items.append(.value(.string(value))) }
        mutating func encode(_ value: Double) throws { box.items.append(.value(.double(value))) }
        mutating func encode(_ value: Float) throws { box.items.append(.value(.double(Double(value)))) }
        mutating func encode(_ value: Int) throws { box.items.append(.value(.int(Int64(value)))) }
        mutating func encode(_ value: Int8) throws { box.items.append(.value(.int(Int64(value)))) }
        mutating func encode(_ value: Int16) throws { box.items.append(.value(.int(Int64(value)))) }
        mutating func encode(_ value: Int32) throws { box.items.append(.value(.int(Int64(value)))) }
        mutating func encode(_ value: Int64) throws { box.items.append(.value(.int(value))) }
        mutating func encode(_ value: UInt) throws { box.items.append(.value(.int(Int64(value)))) }
        mutating func encode(_ value: UInt8) throws { box.items.append(.value(.int(Int64(value)))) }
        mutating func encode(_ value: UInt16) throws { box.items.append(.value(.int(Int64(value)))) }
        mutating func encode(_ value: UInt32) throws { box.items.append(.value(.int(Int64(value)))) }
        mutating func encode(_ value: UInt64) throws { box.items.append(.value(.int(Int64(value)))) }
        mutating func encode(_ value: some Encodable) throws {
            box.items.append(try JSONValueEncoderImpl.encodeNode(value, codingPath: codingPath + [IndexKey(count)]))
        }

        mutating func nestedContainer<NestedKey: CodingKey>(keyedBy _: NestedKey.Type) -> KeyedEncodingContainer<NestedKey> {
            let nested = ObjectBox()
            box.items.append(.object(nested))
            return KeyedEncodingContainer(KeyedEncoder<NestedKey>(box: nested, codingPath: codingPath + [IndexKey(count - 1)]))
        }

        mutating func nestedUnkeyedContainer() -> any UnkeyedEncodingContainer {
            let nested = ArrayBox()
            box.items.append(.array(nested))
            return UnkeyedEncoder(box: nested, codingPath: codingPath + [IndexKey(count - 1)])
        }

        mutating func superEncoder() -> any Encoder {
            let child = JSONValueEncoderImpl(codingPath: codingPath + [IndexKey(count)])
            box.items.append(.encoder(child))
            return child
        }
    }

    struct SingleEncoder: SingleValueEncodingContainer {
        let encoder: JSONValueEncoderImpl
        var codingPath: [any CodingKey] { encoder.codingPath }

        mutating func encodeNil() throws { encoder.store(.value(.null)) }
        mutating func encode(_ value: Bool) throws { encoder.store(.value(.bool(value))) }
        mutating func encode(_ value: String) throws { encoder.store(.value(.string(value))) }
        mutating func encode(_ value: Double) throws { encoder.store(.value(.double(value))) }
        mutating func encode(_ value: Float) throws { encoder.store(.value(.double(Double(value)))) }
        mutating func encode(_ value: Int) throws { encoder.store(.value(.int(Int64(value)))) }
        mutating func encode(_ value: Int8) throws { encoder.store(.value(.int(Int64(value)))) }
        mutating func encode(_ value: Int16) throws { encoder.store(.value(.int(Int64(value)))) }
        mutating func encode(_ value: Int32) throws { encoder.store(.value(.int(Int64(value)))) }
        mutating func encode(_ value: Int64) throws { encoder.store(.value(.int(value))) }
        mutating func encode(_ value: UInt) throws { encoder.store(.value(.int(Int64(value)))) }
        mutating func encode(_ value: UInt8) throws { encoder.store(.value(.int(Int64(value)))) }
        mutating func encode(_ value: UInt16) throws { encoder.store(.value(.int(Int64(value)))) }
        mutating func encode(_ value: UInt32) throws { encoder.store(.value(.int(Int64(value)))) }
        mutating func encode(_ value: UInt64) throws { encoder.store(.value(.int(Int64(value)))) }
        mutating func encode(_ value: some Encodable) throws {
            encoder.store(try JSONValueEncoderImpl.encodeNode(value, codingPath: codingPath))
        }
    }
}

// MARK: - Decoder

final class JSONValueDecoderImpl: Decoder {
    let value: ConversationJSON
    let codingPath: [any CodingKey]
    var userInfo: [CodingUserInfoKey: Any] { [:] }

    init(value: ConversationJSON, codingPath: [any CodingKey]) {
        self.value = value
        self.codingPath = codingPath
    }

    func mismatch(_ type: Any.Type, _ path: [any CodingKey], _ found: ConversationJSON) -> DecodingError {
        .typeMismatch(type, .init(codingPath: path, debugDescription: "Expected \(type), found \(found.canonicalString().prefix(80))"))
    }

    func container<Key: CodingKey>(keyedBy _: Key.Type) throws -> KeyedDecodingContainer<Key> {
        guard case let .object(fields) = value else { throw mismatch([String: ConversationJSON].self, codingPath, value) }
        return KeyedDecodingContainer(KeyedDecoder<Key>(fields: fields, codingPath: codingPath))
    }

    func unkeyedContainer() throws -> any UnkeyedDecodingContainer {
        guard case let .array(items) = value else { throw mismatch([ConversationJSON].self, codingPath, value) }
        return UnkeyedDecoder(items: items, codingPath: codingPath)
    }

    func singleValueContainer() throws -> any SingleValueDecodingContainer { SingleDecoder(value: value, codingPath: codingPath) }

    static func decodeValue<T: Decodable>(_: T.Type, from value: ConversationJSON, codingPath: [any CodingKey]) throws -> T {
        if T.self == ConversationJSON.self { return value as! T }
        return try T(from: JSONValueDecoderImpl(value: value, codingPath: codingPath))
    }

    static func primitive<T>(_ type: T.Type, _ value: ConversationJSON, _ path: [any CodingKey]) throws -> T {
        func fail() -> DecodingError {
            .typeMismatch(type, .init(codingPath: path, debugDescription: "Expected \(type), found \(value.canonicalString().prefix(80))"))
        }
        switch type {
        case is Bool.Type:
            guard case let .bool(flag) = value else { throw fail() }
            return flag as! T
        case is String.Type:
            guard case let .string(text) = value else { throw fail() }
            return text as! T
        case is Double.Type:
            guard let number = value.doubleValue else { throw fail() }
            return number as! T
        case is Float.Type:
            guard let number = value.doubleValue else { throw fail() }
            return Float(number) as! T
        default:
            guard let number = value.int64Value else { throw fail() }
            switch type {
            case is Int.Type: return Int(number) as! T
            case is Int8.Type:
                guard let v = Int8(exactly: number) else { throw fail() }
                return v as! T
            case is Int16.Type:
                guard let v = Int16(exactly: number) else { throw fail() }
                return v as! T
            case is Int32.Type:
                guard let v = Int32(exactly: number) else { throw fail() }
                return v as! T
            case is Int64.Type: return number as! T
            case is UInt.Type:
                guard let v = UInt(exactly: number) else { throw fail() }
                return v as! T
            case is UInt8.Type:
                guard let v = UInt8(exactly: number) else { throw fail() }
                return v as! T
            case is UInt16.Type:
                guard let v = UInt16(exactly: number) else { throw fail() }
                return v as! T
            case is UInt32.Type:
                guard let v = UInt32(exactly: number) else { throw fail() }
                return v as! T
            case is UInt64.Type:
                guard let v = UInt64(exactly: number) else { throw fail() }
                return v as! T
            default: throw fail()
            }
        }
    }

    struct KeyedDecoder<Key: CodingKey>: KeyedDecodingContainerProtocol {
        let fields: [String: ConversationJSON]
        let codingPath: [any CodingKey]
        var allKeys: [Key] { fields.keys.compactMap { Key(stringValue: $0) } }

        func contains(_ key: Key) -> Bool { fields[key.stringValue] != nil }

        func field(_ key: Key) throws -> ConversationJSON {
            guard let value = fields[key.stringValue] else {
                throw DecodingError.keyNotFound(key, .init(codingPath: codingPath, debugDescription: "No value for \(key.stringValue)"))
            }
            return value
        }

        func decodeNil(forKey key: Key) throws -> Bool { (fields[key.stringValue] ?? .null) == .null }
        func decode(_ type: Bool.Type, forKey key: Key) throws -> Bool { try JSONValueDecoderImpl.primitive(type, field(key), codingPath + [key]) }
        func decode(_ type: String.Type, forKey key: Key) throws -> String { try JSONValueDecoderImpl.primitive(type, field(key), codingPath + [key]) }
        func decode(_ type: Double.Type, forKey key: Key) throws -> Double { try JSONValueDecoderImpl.primitive(type, field(key), codingPath + [key]) }
        func decode(_ type: Float.Type, forKey key: Key) throws -> Float { try JSONValueDecoderImpl.primitive(type, field(key), codingPath + [key]) }
        func decode(_ type: Int.Type, forKey key: Key) throws -> Int { try JSONValueDecoderImpl.primitive(type, field(key), codingPath + [key]) }
        func decode(_ type: Int8.Type, forKey key: Key) throws -> Int8 { try JSONValueDecoderImpl.primitive(type, field(key), codingPath + [key]) }
        func decode(_ type: Int16.Type, forKey key: Key) throws -> Int16 { try JSONValueDecoderImpl.primitive(type, field(key), codingPath + [key]) }
        func decode(_ type: Int32.Type, forKey key: Key) throws -> Int32 { try JSONValueDecoderImpl.primitive(type, field(key), codingPath + [key]) }
        func decode(_ type: Int64.Type, forKey key: Key) throws -> Int64 { try JSONValueDecoderImpl.primitive(type, field(key), codingPath + [key]) }
        func decode(_ type: UInt.Type, forKey key: Key) throws -> UInt { try JSONValueDecoderImpl.primitive(type, field(key), codingPath + [key]) }
        func decode(_ type: UInt8.Type, forKey key: Key) throws -> UInt8 { try JSONValueDecoderImpl.primitive(type, field(key), codingPath + [key]) }
        func decode(_ type: UInt16.Type, forKey key: Key) throws -> UInt16 { try JSONValueDecoderImpl.primitive(type, field(key), codingPath + [key]) }
        func decode(_ type: UInt32.Type, forKey key: Key) throws -> UInt32 { try JSONValueDecoderImpl.primitive(type, field(key), codingPath + [key]) }
        func decode(_ type: UInt64.Type, forKey key: Key) throws -> UInt64 { try JSONValueDecoderImpl.primitive(type, field(key), codingPath + [key]) }
        func decode<T: Decodable>(_ type: T.Type, forKey key: Key) throws -> T {
            try JSONValueDecoderImpl.decodeValue(type, from: field(key), codingPath: codingPath + [key])
        }

        func nestedContainer<NestedKey: CodingKey>(keyedBy _: NestedKey.Type, forKey key: Key) throws -> KeyedDecodingContainer<NestedKey> {
            try JSONValueDecoderImpl(value: field(key), codingPath: codingPath + [key]).container(keyedBy: NestedKey.self)
        }

        func nestedUnkeyedContainer(forKey key: Key) throws -> any UnkeyedDecodingContainer {
            try JSONValueDecoderImpl(value: field(key), codingPath: codingPath + [key]).unkeyedContainer()
        }

        func superDecoder() throws -> any Decoder { JSONValueDecoderImpl(value: fields["super"] ?? .null, codingPath: codingPath) }
        func superDecoder(forKey key: Key) throws -> any Decoder { JSONValueDecoderImpl(value: fields[key.stringValue] ?? .null, codingPath: codingPath + [key]) }
    }

    struct UnkeyedDecoder: UnkeyedDecodingContainer {
        let items: [ConversationJSON]
        let codingPath: [any CodingKey]
        var currentIndex = 0
        var count: Int? { items.count }
        var isAtEnd: Bool { currentIndex >= items.count }

        mutating func next() throws -> ConversationJSON {
            guard !isAtEnd else {
                throw DecodingError.valueNotFound(ConversationJSON.self, .init(codingPath: codingPath, debugDescription: "Unkeyed container is at end"))
            }
            defer { currentIndex += 1 }
            return items[currentIndex]
        }

        var path: [any CodingKey] { codingPath + [JSONValueEncoderImpl.IndexKey(currentIndex)] }

        mutating func decodeNil() throws -> Bool {
            guard !isAtEnd, items[currentIndex] == .null else { return false }
            currentIndex += 1
            return true
        }

        mutating func decode(_ type: Bool.Type) throws -> Bool {
            let p = path
            return try JSONValueDecoderImpl.primitive(type, next(), p)
        }
        mutating func decode(_ type: String.Type) throws -> String {
            let p = path
            return try JSONValueDecoderImpl.primitive(type, next(), p)
        }
        mutating func decode(_ type: Double.Type) throws -> Double {
            let p = path
            return try JSONValueDecoderImpl.primitive(type, next(), p)
        }
        mutating func decode(_ type: Float.Type) throws -> Float {
            let p = path
            return try JSONValueDecoderImpl.primitive(type, next(), p)
        }
        mutating func decode(_ type: Int.Type) throws -> Int {
            let p = path
            return try JSONValueDecoderImpl.primitive(type, next(), p)
        }
        mutating func decode(_ type: Int8.Type) throws -> Int8 {
            let p = path
            return try JSONValueDecoderImpl.primitive(type, next(), p)
        }
        mutating func decode(_ type: Int16.Type) throws -> Int16 {
            let p = path
            return try JSONValueDecoderImpl.primitive(type, next(), p)
        }
        mutating func decode(_ type: Int32.Type) throws -> Int32 {
            let p = path
            return try JSONValueDecoderImpl.primitive(type, next(), p)
        }
        mutating func decode(_ type: Int64.Type) throws -> Int64 {
            let p = path
            return try JSONValueDecoderImpl.primitive(type, next(), p)
        }
        mutating func decode(_ type: UInt.Type) throws -> UInt {
            let p = path
            return try JSONValueDecoderImpl.primitive(type, next(), p)
        }
        mutating func decode(_ type: UInt8.Type) throws -> UInt8 {
            let p = path
            return try JSONValueDecoderImpl.primitive(type, next(), p)
        }
        mutating func decode(_ type: UInt16.Type) throws -> UInt16 {
            let p = path
            return try JSONValueDecoderImpl.primitive(type, next(), p)
        }
        mutating func decode(_ type: UInt32.Type) throws -> UInt32 {
            let p = path
            return try JSONValueDecoderImpl.primitive(type, next(), p)
        }
        mutating func decode(_ type: UInt64.Type) throws -> UInt64 {
            let p = path
            return try JSONValueDecoderImpl.primitive(type, next(), p)
        }
        mutating func decode<T: Decodable>(_ type: T.Type) throws -> T {
            let p = path
            return try JSONValueDecoderImpl.decodeValue(type, from: next(), codingPath: p)
        }

        mutating func nestedContainer<NestedKey: CodingKey>(keyedBy _: NestedKey.Type) throws -> KeyedDecodingContainer<NestedKey> {
            let p = path
            return try JSONValueDecoderImpl(value: next(), codingPath: p).container(keyedBy: NestedKey.self)
        }

        mutating func nestedUnkeyedContainer() throws -> any UnkeyedDecodingContainer {
            let p = path
            return try JSONValueDecoderImpl(value: next(), codingPath: p).unkeyedContainer()
        }

        mutating func superDecoder() throws -> any Decoder {
            let p = path
            return try JSONValueDecoderImpl(value: next(), codingPath: p)
        }
    }

    struct SingleDecoder: SingleValueDecodingContainer {
        let value: ConversationJSON
        let codingPath: [any CodingKey]

        func decodeNil() -> Bool { value == .null }
        func decode(_ type: Bool.Type) throws -> Bool { try JSONValueDecoderImpl.primitive(type, value, codingPath) }
        func decode(_ type: String.Type) throws -> String { try JSONValueDecoderImpl.primitive(type, value, codingPath) }
        func decode(_ type: Double.Type) throws -> Double { try JSONValueDecoderImpl.primitive(type, value, codingPath) }
        func decode(_ type: Float.Type) throws -> Float { try JSONValueDecoderImpl.primitive(type, value, codingPath) }
        func decode(_ type: Int.Type) throws -> Int { try JSONValueDecoderImpl.primitive(type, value, codingPath) }
        func decode(_ type: Int8.Type) throws -> Int8 { try JSONValueDecoderImpl.primitive(type, value, codingPath) }
        func decode(_ type: Int16.Type) throws -> Int16 { try JSONValueDecoderImpl.primitive(type, value, codingPath) }
        func decode(_ type: Int32.Type) throws -> Int32 { try JSONValueDecoderImpl.primitive(type, value, codingPath) }
        func decode(_ type: Int64.Type) throws -> Int64 { try JSONValueDecoderImpl.primitive(type, value, codingPath) }
        func decode(_ type: UInt.Type) throws -> UInt { try JSONValueDecoderImpl.primitive(type, value, codingPath) }
        func decode(_ type: UInt8.Type) throws -> UInt8 { try JSONValueDecoderImpl.primitive(type, value, codingPath) }
        func decode(_ type: UInt16.Type) throws -> UInt16 { try JSONValueDecoderImpl.primitive(type, value, codingPath) }
        func decode(_ type: UInt32.Type) throws -> UInt32 { try JSONValueDecoderImpl.primitive(type, value, codingPath) }
        func decode(_ type: UInt64.Type) throws -> UInt64 { try JSONValueDecoderImpl.primitive(type, value, codingPath) }
        func decode<T: Decodable>(_ type: T.Type) throws -> T { try JSONValueDecoderImpl.decodeValue(type, from: value, codingPath: codingPath) }
    }
}
