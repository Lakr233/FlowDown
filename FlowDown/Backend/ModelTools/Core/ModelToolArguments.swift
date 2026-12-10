import Foundation

struct ModelToolArguments: @unchecked Sendable {
    let json: String
    let object: [String: Any]?

    init(json: String) {
        self.json = json
        object = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any]
    }

    init(object: [String: Any]) {
        self.object = object
        json = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }

    subscript(key: String) -> Any? { object?[key] }
    func hasKey(_ key: String) -> Bool { object?[key].map { !($0 is NSNull) } ?? false }
    func string(_ key: String) -> String? { hasKey(key) ? object?[key] as? String : nil }
    func optionalString(_ key: String) -> String? { string(key) }
    func nonEmptyString(_ key: String) -> String? { string(key)?.nilIfEmpty }
    func optionalInt(_ key: String) -> Int? { hasKey(key) ? object?[key].flatMap(Self.extractInt) : nil }
    func optionalBool(_ key: String) -> Bool? { (object?[key] as? NSNumber).flatMap { $0.isBool ? $0.boolValue : nil } }

    static func extractInt(_ value: Any) -> Int? {
        if let number = value as? NSNumber, number.isBool { return nil }
        if let intValue = value as? Int { return intValue }
        if let d = value as? Double, d.isFinite, d.rounded() == d, d >= Double(Int.min), d <= Double(Int.max) { return Int(d) }
        return nil
    }

    func requireObject() throws {
        guard object != nil else { throw ModelToolError.invalidArguments(String(localized: "Invalid input parameters")) }
    }

    func requireNonEmpty(_ key: String, error: @autoclosure () -> String) throws -> String {
        guard let value = nonEmptyString(key) else { throw ModelToolError.invalidArguments(error()) }
        return value
    }

    func presentNonEmpty(_ key: String, error: @autoclosure () -> String) throws -> String? {
        hasKey(key) ? try requireNonEmpty(key, error: error()) : nil
    }

    func presentBool(_ key: String, error: @autoclosure () -> String) throws -> Bool? {
        guard hasKey(key) else { return nil }
        guard let value = optionalBool(key) else { throw ModelToolError.invalidArguments(error()) }
        return value
    }

    func presentInt(_ key: String, min: Int? = nil, error: @autoclosure () -> String) throws -> Int? {
        guard hasKey(key) else { return nil }
        guard let value = optionalInt(key), min.map({ value >= $0 }) ?? true else { throw ModelToolError.invalidArguments(error()) }
        return value
    }

    func presentDate(_ key: String, calendar: Calendar) throws -> ModelToolDateParser.ParsedDate? {
        guard hasKey(key) else { return nil }
        guard let raw = nonEmptyString(key), let parsed = ModelToolDateParser.parse(raw, calendar: calendar) else {
            throw ModelToolDateParser.invalidDateError(field: key)
        }
        return parsed
    }

    func fieldUpdate<T: Equatable>(_ key: String, error: @autoclosure () -> String, parse: (String) throws -> T) throws -> ModelToolFieldUpdate<T> {
        guard hasKey(key) else { return .unchanged }
        guard let raw = string(key) else { throw ModelToolError.invalidArguments(error()) }
        guard raw.nilIfEmpty != nil else { return .clear }
        return try .set(parse(raw))
    }
}
