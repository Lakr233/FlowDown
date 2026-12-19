import Foundation

/// A JSON value that keeps integers and fractions apart, so a line can be parsed, inspected and written back without
/// Foundation's number bridging deciding what a number looks like.
public enum ConversationJSON: Hashable, Sendable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([ConversationJSON])
    case object([String: ConversationJSON])
}

public extension ConversationJSON {
    var objectValue: [String: ConversationJSON]? { if case let .object(value) = self { value } else { nil } }
    var arrayValue: [ConversationJSON]? { if case let .array(value) = self { value } else { nil } }
    var stringValue: String? { if case let .string(value) = self { value } else { nil } }
    var boolValue: Bool? { if case let .bool(value) = self { value } else { nil } }
    var isNull: Bool { self == .null }

    /// Integer value of an integer literal, or of a fraction literal that holds an exact integer.
    var int64Value: Int64? {
        switch self {
        case let .int(value): value
        case let .double(value):
            if value.isFinite, value.rounded() == value, abs(value) < 9.2e18 { Int64(value) } else { nil }
        default: nil
        }
    }

    var doubleValue: Double? {
        switch self {
        case let .int(value): Double(value)
        case let .double(value): value
        default: nil
        }
    }

    subscript(key: String) -> ConversationJSON? { objectValue?[key] }
}

// MARK: - Canonical Writer

public extension ConversationJSON {
    /// One canonical encoding: object keys sorted by their UTF-8 bytes, no whitespace, `/` not escaped, strings escaped
    /// the way `JSON.stringify` escapes them, integral numbers below 2^53 written as integers. The same value gives the
    /// same bytes on every device and system version.
    func canonicalData() -> Data {
        var buffer: [UInt8] = []
        buffer.reserveCapacity(256)
        Self.write(self, into: &buffer)
        return Data(buffer)
    }

    func canonicalString() -> String { String(decoding: canonicalData(), as: UTF8.self) }

    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    private static func write(_ value: ConversationJSON, into buffer: inout [UInt8]) {
        switch value {
        case .null: buffer.append(contentsOf: [0x6E, 0x75, 0x6C, 0x6C])
        case let .bool(flag): buffer.append(contentsOf: flag ? Array("true".utf8) : Array("false".utf8))
        case let .int(number): buffer.append(contentsOf: Array(String(number).utf8))
        case let .double(number): buffer.append(contentsOf: Array(formatDouble(number).utf8))
        case let .string(text): writeString(text, into: &buffer)
        case let .array(items):
            buffer.append(0x5B)
            for (index, item) in items.enumerated() {
                if index > 0 { buffer.append(0x2C) }
                write(item, into: &buffer)
            }
            buffer.append(0x5D)
        case let .object(fields):
            buffer.append(0x7B)
            for (index, key) in sortedKeys(fields).enumerated() {
                if index > 0 { buffer.append(0x2C) }
                writeString(key, into: &buffer)
                buffer.append(0x3A)
                write(fields[key]!, into: &buffer)
            }
            buffer.append(0x7D)
        }
    }

    static func sortedKeys(_ fields: [String: ConversationJSON]) -> [String] {
        fields.keys.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
    }

    static func formatDouble(_ number: Double) -> String {
        guard number.isFinite else { return "null" }
        if number.rounded() == number, abs(number) < 9_007_199_254_740_992 { return String(Int64(number)) }
        return number.description
    }

    private static func writeString(_ text: String, into buffer: inout [UInt8]) {
        buffer.append(0x22)
        for byte in text.utf8 {
            switch byte {
            case 0x22: buffer.append(contentsOf: [0x5C, 0x22])
            case 0x5C: buffer.append(contentsOf: [0x5C, 0x5C])
            case 0x08: buffer.append(contentsOf: [0x5C, 0x62])
            case 0x0C: buffer.append(contentsOf: [0x5C, 0x66])
            case 0x0A: buffer.append(contentsOf: [0x5C, 0x6E])
            case 0x0D: buffer.append(contentsOf: [0x5C, 0x72])
            case 0x09: buffer.append(contentsOf: [0x5C, 0x74])
            case 0x00 ..< 0x20:
                buffer.append(contentsOf: [0x5C, 0x75, 0x30, 0x30, hexDigits[Int(byte >> 4)], hexDigits[Int(byte & 0x0F)]])
            default: buffer.append(byte)
            }
        }
        buffer.append(0x22)
    }
}

// MARK: - Parser

public struct ConversationJSONParseError: Error, CustomStringConvertible, Sendable {
    public let offset: Int
    public let reason: String
    public var description: String { "JSON parse error at byte \(offset): \(reason)" }
}

public extension ConversationJSON {
    /// Parses one JSON text. Integer literals that fit in Int64 become `.int`; every other number becomes `.double`.
    /// Duplicate object keys keep the last value, as `JSON.parse` does.
    static func parse(_ data: Data) throws -> ConversationJSON {
        try data.withUnsafeBytes { raw -> ConversationJSON in
            var parser = ConversationJSONParser(bytes: raw.bindMemory(to: UInt8.self))
            return try parser.parseDocument()
        }
    }

    static func parse(_ text: String) throws -> ConversationJSON { try parse(Data(text.utf8)) }
}

private struct ConversationJSONParser {
    let bytes: UnsafeBufferPointer<UInt8>
    var index = 0
    var depth = 0
    static let maxDepth = 512

    init(bytes: UnsafeBufferPointer<UInt8>) { self.bytes = bytes }

    func fail(_ reason: String) -> ConversationJSONParseError { ConversationJSONParseError(offset: index, reason: reason) }

    mutating func parseDocument() throws -> ConversationJSON {
        skipWhitespace()
        let value = try parseValue()
        skipWhitespace()
        guard index == bytes.count else { throw fail("trailing characters") }
        return value
    }

    mutating func skipWhitespace() {
        while index < bytes.count {
            switch bytes[index] {
            case 0x20, 0x09, 0x0A, 0x0D: index += 1
            default: return
            }
        }
    }

    mutating func parseValue() throws -> ConversationJSON {
        guard index < bytes.count else { throw fail("unexpected end") }
        switch bytes[index] {
        case 0x7B: return try parseObject()
        case 0x5B: return try parseArray()
        case 0x22: return .string(try parseString())
        case 0x74:
            try expectLiteral("true")
            return .bool(true)
        case 0x66:
            try expectLiteral("false")
            return .bool(false)
        case 0x6E:
            try expectLiteral("null")
            return .null
        case 0x2D, 0x30 ... 0x39: return try parseNumber()
        default: throw fail("unexpected character")
        }
    }

    mutating func expectLiteral(_ literal: String) throws {
        let expected = Array(literal.utf8)
        guard index + expected.count <= bytes.count else { throw fail("unexpected end") }
        for offset in 0 ..< expected.count where bytes[index + offset] != expected[offset] {
            throw fail("invalid literal")
        }
        index += expected.count
    }

    mutating func parseObject() throws -> ConversationJSON {
        depth += 1
        guard depth <= Self.maxDepth else { throw fail("nesting too deep") }
        defer { depth -= 1 }
        index += 1
        var fields: [String: ConversationJSON] = [:]
        skipWhitespace()
        if index < bytes.count, bytes[index] == 0x7D {
            index += 1
            return .object(fields)
        }
        while true {
            skipWhitespace()
            guard index < bytes.count, bytes[index] == 0x22 else { throw fail("expected key") }
            let key = try parseString()
            skipWhitespace()
            guard index < bytes.count, bytes[index] == 0x3A else { throw fail("expected colon") }
            index += 1
            skipWhitespace()
            fields[key] = try parseValue()
            skipWhitespace()
            guard index < bytes.count else { throw fail("unexpected end") }
            if bytes[index] == 0x2C {
                index += 1
                continue
            }
            if bytes[index] == 0x7D {
                index += 1
                return .object(fields)
            }
            throw fail("expected comma or closing brace")
        }
    }

    mutating func parseArray() throws -> ConversationJSON {
        depth += 1
        guard depth <= Self.maxDepth else { throw fail("nesting too deep") }
        defer { depth -= 1 }
        index += 1
        var items: [ConversationJSON] = []
        skipWhitespace()
        if index < bytes.count, bytes[index] == 0x5D {
            index += 1
            return .array(items)
        }
        while true {
            skipWhitespace()
            items.append(try parseValue())
            skipWhitespace()
            guard index < bytes.count else { throw fail("unexpected end") }
            if bytes[index] == 0x2C {
                index += 1
                continue
            }
            if bytes[index] == 0x5D {
                index += 1
                return .array(items)
            }
            throw fail("expected comma or closing bracket")
        }
    }

    mutating func parseHex4() throws -> UInt32 {
        guard index + 4 <= bytes.count else { throw fail("bad unicode escape") }
        var value: UInt32 = 0
        for _ in 0 ..< 4 {
            let byte = bytes[index]
            let digit: UInt32 = switch byte {
            case 0x30 ... 0x39: UInt32(byte - 0x30)
            case 0x41 ... 0x46: UInt32(byte - 0x41 + 10)
            case 0x61 ... 0x66: UInt32(byte - 0x61 + 10)
            default: throw fail("bad unicode escape")
            }
            value = value << 4 | digit
            index += 1
        }
        return value
    }

    mutating func parseString() throws -> String {
        index += 1
        let start = index
        // Fast path: no escapes.
        while index < bytes.count {
            let byte = bytes[index]
            if byte == 0x22 {
                let text = String(decoding: UnsafeBufferPointer(rebasing: bytes[start ..< index]), as: UTF8.self)
                index += 1
                return text
            }
            if byte == 0x5C { break }
            if byte < 0x20 { throw fail("control character in string") }
            index += 1
        }
        var buffer = Array(UnsafeBufferPointer(rebasing: bytes[start ..< index]))
        while index < bytes.count {
            let byte = bytes[index]
            switch byte {
            case 0x22:
                index += 1
                return String(decoding: buffer, as: UTF8.self)
            case 0x5C:
                index += 1
                guard index < bytes.count else { throw fail("unexpected end") }
                let escape = bytes[index]
                index += 1
                switch escape {
                case 0x22: buffer.append(0x22)
                case 0x5C: buffer.append(0x5C)
                case 0x2F: buffer.append(0x2F)
                case 0x62: buffer.append(0x08)
                case 0x66: buffer.append(0x0C)
                case 0x6E: buffer.append(0x0A)
                case 0x72: buffer.append(0x0D)
                case 0x74: buffer.append(0x09)
                case 0x75:
                    var scalar = try parseHex4()
                    if (0xD800 ... 0xDBFF).contains(scalar) {
                        if index + 6 <= bytes.count, bytes[index] == 0x5C, bytes[index + 1] == 0x75 {
                            let saved = index
                            index += 2
                            let low = try parseHex4()
                            if (0xDC00 ... 0xDFFF).contains(low) {
                                scalar = 0x10000 + ((scalar - 0xD800) << 10) + (low - 0xDC00)
                            } else {
                                index = saved
                                scalar = 0xFFFD
                            }
                        } else {
                            scalar = 0xFFFD
                        }
                    } else if (0xDC00 ... 0xDFFF).contains(scalar) {
                        scalar = 0xFFFD
                    }
                    buffer.append(contentsOf: Array(String(Character(Unicode.Scalar(scalar)!)).utf8))
                default: throw fail("bad escape")
                }
            default:
                if byte < 0x20 { throw fail("control character in string") }
                buffer.append(byte)
                index += 1
            }
        }
        throw fail("unterminated string")
    }

    mutating func parseNumber() throws -> ConversationJSON {
        let start = index
        var isInteger = true
        if bytes[index] == 0x2D { index += 1 }
        guard index < bytes.count else { throw fail("bad number") }
        if bytes[index] == 0x30 {
            index += 1
        } else if (0x31 ... 0x39).contains(bytes[index]) {
            while index < bytes.count, (0x30 ... 0x39).contains(bytes[index]) { index += 1 }
        } else {
            throw fail("bad number")
        }
        if index < bytes.count, bytes[index] == 0x2E {
            isInteger = false
            index += 1
            guard index < bytes.count, (0x30 ... 0x39).contains(bytes[index]) else { throw fail("bad fraction") }
            while index < bytes.count, (0x30 ... 0x39).contains(bytes[index]) { index += 1 }
        }
        if index < bytes.count, bytes[index] == 0x65 || bytes[index] == 0x45 {
            isInteger = false
            index += 1
            if index < bytes.count, bytes[index] == 0x2B || bytes[index] == 0x2D { index += 1 }
            guard index < bytes.count, (0x30 ... 0x39).contains(bytes[index]) else { throw fail("bad exponent") }
            while index < bytes.count, (0x30 ... 0x39).contains(bytes[index]) { index += 1 }
        }
        let literal = String(decoding: UnsafeBufferPointer(rebasing: bytes[start ..< index]), as: UTF8.self)
        if isInteger, let value = Int64(literal) { return .int(value) }
        guard let value = Double(literal) else { throw fail("bad number") }
        return .double(value)
    }
}
