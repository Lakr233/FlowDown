//
//  ModelToolArguments.swift
//  FlowDown
//

import Foundation

/// A call's arguments as a tool reads them: the JSON object the model
/// wrote, with the `reason` FlowDown asks every call for already taken off.
struct ModelToolArguments: @unchecked Sendable {
    /// The arguments as JSON text, as the tool would have received them.
    let json: String
    /// The decoded object; nil when the model wrote anything but an object.
    let object: [String: Any]?

    init(json: String) {
        self.json = json
        object = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any]
    }

    init(object: [String: Any]) {
        self.object = object
        if let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
           let encoded = String(data: data, encoding: .utf8)
        {
            json = encoded
        } else {
            json = "{}"
        }
    }

    subscript(key: String) -> Any? {
        object?[key]
    }

    /// Whether `key` is present with a non-null value.
    func hasKey(_ key: String) -> Bool {
        guard let value = object?[key] else { return false }
        return !(value is NSNull)
    }

    /// The string under `key`, nil when it is missing, null, or not a string.
    func string(_ key: String) -> String? {
        guard let value = object?[key], !(value is NSNull) else { return nil }
        return value as? String
    }

    /// The string under `key` (preserving an explicit empty string `""`),
    /// nil when the key is omitted, null, or not a string.
    func optionalString(_ key: String) -> String? {
        string(key)
    }

    /// The string under `key` with surrounding white space removed, nil
    /// when that leaves it empty.
    func nonEmptyString(_ key: String) -> String? {
        guard let value = string(key)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty
        else { return nil }
        return value
    }

    /// The integer under `key`, rejecting JSON booleans and non-integral floats.
    func optionalInt(_ key: String) -> Int? {
        guard let value = object?[key], !(value is NSNull) else { return nil }
        if let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() {
            return nil
        }
        if let intValue = value as? Int {
            return intValue
        }
        if let doubleValue = value as? Double,
           doubleValue.isFinite,
           doubleValue.rounded() == doubleValue,
           doubleValue >= Double(Int.min),
           doubleValue <= Double(Int.max)
        {
            return Int(doubleValue)
        }
        return nil
    }

    /// The JSON boolean under `key`, rejecting numbers and strings.
    func optionalBool(_ key: String) -> Bool? {
        guard let value = object?[key], !(value is NSNull) else { return nil }
        if let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() {
            return number.boolValue
        }
        return nil
    }
}
