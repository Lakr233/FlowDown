import Foundation

/// A cloud model file as far as Files may have it: without its key. Used by the extension on local data, and by the app
/// before a model goes into the copy.
public enum FilesModelFile {
    /// `data` is what Files gets, and holds no key. `isCleaned`: a key was taken out of it, so putting it in the place of
    /// the original would lose the key.
    case usable(FilesModelPayload, data: Data, isCleaned: Bool)
    /// `keepsKey`: the key cannot be taken out; otherwise the file is damaged. `name`: the model's name, when it is known
    /// and does not contain the key.
    case unusable(keepsKey: Bool, FilesModelPayload?, name: String?)

    /// `storedSecrets`: the model's keys in the Keychain, when the caller can read them. They must not be anywhere in the file either.
    public init(data: Data, storedSecrets: [ModelSecret] = []) {
        guard let payload = try? FilesModelPayload(data: data) else {
            self = .unusable(keepsKey: false, nil, name: nil)
            return
        }
        guard CloudModelSecretSanitizer.hasPlaintextSecrets(in: data) else {
            let stored = Set(storedSecrets.flatMap { Self.secretValues(in: Data(), takenOut: $0) })
            guard stored.isEmpty || !Self.contains(stored, in: data) else {
                self = .unusable(keepsKey: true, payload, name: Self.contains(stored, in: payload.displayName) ? nil : payload.displayName)
                return
            }
            self = .usable(payload, data: data, isCleaned: false)
            return
        }
        guard let file = payload.decodedFile else {
            self = .unusable(keepsKey: true, payload, name: nil)
            return
        }
        let sanitized = CloudModelSecretSanitizer.sanitize(file, isInAppEdit: true)
        // Taking the key out of its field leaves it in the name, the comment, a URL's path or the middle of a text.
        let secrets = Self.secretValues(in: data, takenOut: sanitized.secret)
            .union(storedSecrets.flatMap { Self.secretValues(in: Data(), takenOut: $0) })
        guard let cleaned = try? sanitized.file.encode(),
              !CloudModelSecretSanitizer.hasPlaintextSecrets(in: cleaned),
              !Self.contains(secrets, in: cleaned)
        else {
            let name = payload.displayName
            self = .unusable(keepsKey: true, payload, name: Self.contains(secrets, in: name) ? nil : name)
            return
        }
        self = .usable(payload, data: cleaned, isCleaned: true)
    }

    /// What can be left of a model file where others may read it: nothing that is, or may be, a key. Nil when that is not sure.
    public static func withoutKey(_ data: Data) -> Data? {
        guard case let .usable(_, data, _) = FilesModelFile(data: data), !CloudModelSecretSanitizer.hasPlaintextSecrets(in: data) else { return nil }
        return data
    }

    /// The model in what another app wrote. A file that is not one, or in which a field cannot be read, is told apart from
    /// one with a key.
    public static func edited(_ data: Data) throws -> FilesModelPayload {
        let payload = try FilesModelPayload(data: data)
        guard CloudModelSecretSanitizer.hasPlaintextSecrets(in: data) else { return payload }
        guard let file = payload.decodedFile else { throw FilesChangeError.invalidDocument("a field of the .fdmodel file cannot be read") }
        if case .usable(_, _, isCleaned: true) = FilesModelFile(data: data) { throw FilesChangeError.plaintextSecrets }
        let sanitized = CloudModelSecretSanitizer.sanitize(file, isInAppEdit: true)
        guard sanitized.didExtractSecrets || !secretValues(in: data, takenOut: nil).isEmpty else {
            throw FilesChangeError.invalidDocument("a field of the .fdmodel file cannot be read")
        }
        throw FilesChangeError.plaintextSecrets
    }

    // MARK: Finding The Key

    /// The secrets of a model file: what `CloudModelSecretSanitizer.sanitize` took out of it, and what its bytes have
    /// under other credential keys. Without the ones under 8 characters: a word like "none" is in many texts.
    static func secretValues(in data: Data, takenOut secret: ModelSecret?) -> Set<String> {
        var values: Set<String> = []
        func add(_ text: String) {
            // The key of "Bearer <key>" alone too.
            let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
            for value in [text.trimmingCharacters(in: .whitespacesAndNewlines)] + (words.count == 2 ? [words[1]] : []) {
                for value in [value, value.removingPercentEncoding ?? value]
                    where value.count >= 8 && value != CloudModelSecretSanitizer.secretPlaceholder
                {
                    values.insert(value)
                }
            }
        }
        func addCredentials(in value: Any, underCredentialKey: Bool) {
            if let text = value as? String, underCredentialKey { add(text) }
            for (key, value) in value as? [String: Any] ?? [:] {
                addCredentials(in: value, underCredentialKey: underCredentialKey || CloudModelSecretSanitizer.isCredentialKey(key))
            }
            for value in value as? [Any] ?? [] { addCredentials(in: value, underCredentialKey: underCredentialKey) }
        }

        if let secret {
            add(secret.token)
            for (name, value) in secret.headers where CloudModel.defaultHeaders[name] != value {
                // The address of the server (`Host`, `Referer`) is no secret.
                let address = value.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                if !CloudModelSecretSanitizer.isCredentialKey(name), secret.boundEndpointOrigin?.contains(address) == true { continue }
                add(value)
            }
            for userinfo in [secret.endpointUserinfo, secret.modelListEndpointUserinfo].compactMap(\.self) {
                add(userinfo)
                userinfo.split(separator: ":", maxSplits: 1).forEach { add(String($0)) }
            }
            for values in [secret.endpointQuerySecrets, secret.modelListEndpointQuerySecrets, secret.bodyFieldSecrets] {
                values?.values.forEach(add)
            }
        }
        if let contents = contents(of: data) { addCredentials(in: contents, underCredentialKey: false) }
        return values
    }

    /// Whether one of `values` is somewhere in a string of `value`, also when that string is percent-encoded or JSON.
    static func contains(_ values: Set<String>, in value: Any) -> Bool {
        if let data = value as? Data {
            guard let contents = contents(of: data) else { return true }
            return contains(values, in: contents)
        }
        if let text = value as? String {
            for text in [text, text.removingPercentEncoding ?? text] where values.contains(where: { text.contains($0) }) { return true }
            guard let nested = try? JSONSerialization.jsonObject(with: Data(text.utf8)) else { return false }
            return contains(values, in: nested)
        }
        if let dict = value as? [String: Any] {
            return dict.contains { contains(values, in: $0.key) || contains(values, in: $0.value) }
        }
        return (value as? [Any])?.contains { contains(values, in: $0) } ?? false
    }

    private static func contents(of data: Data) -> Any? {
        (try? PropertyListSerialization.propertyList(from: data, format: nil)) ?? (try? JSONSerialization.jsonObject(with: data))
    }
}

/// The contents of a model file: a property list, or JSON, which keeps what this version does not know.
public enum FilesModelPayload {
    case plist(CloudModelFile)
    case json([String: Any])

    public init(data: Data) throws {
        if let file = try? CloudModelFile.decode(from: data) {
            self = .plist(file)
        } else if let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let objectId = dict["objectId"] as? String, SmallFileKind.isValidObjectId(objectId)
        {
            self = .json(dict)
        } else {
            throw FilesChangeError.invalidDocument("the .fdmodel file cannot be read")
        }
    }

    public func encoded() throws -> Data {
        switch self {
        case let .plist(file): try file.encode()
        case let .json(dict): try JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys, .withoutEscapingSlashes])
        }
    }

    /// The model, whichever form the file has.
    var decodedFile: CloudModelFile? {
        switch self {
        case let .plist(file): file
        case let .json(dict): (try? JSONSerialization.data(withJSONObject: dict)).flatMap { try? JSONDecoder().decode(CloudModelFile.self, from: $0) }
        }
    }

    /// With another id or name, changed at `modifiedMs`.
    public func updating(objectId: String? = nil, name: String? = nil, modifiedMs: Int64) -> FilesModelPayload {
        switch self {
        case var .plist(file):
            if let objectId { file.objectId = objectId }
            if let name { file.name = name }
            file.modifiedMs = modifiedMs
            file.modified = Date(timeIntervalSince1970: TimeInterval(modifiedMs) / 1000.0)
            return .plist(file)
        case var .json(dict):
            if let objectId { dict["objectId"] = objectId }
            if let name { dict["name"] = name }
            dict["modifiedMs"] = modifiedMs
            return .json(dict)
        }
    }

    public var objectId: String {
        switch self {
        case let .plist(file): file.objectId
        case let .json(dict): (dict["objectId"] as? String) ?? ""
        }
    }

    public var displayName: String {
        switch self {
        case let .plist(file):
            let trimmed = file.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
            let modelId = file.model_identifier.trimmingCharacters(in: .whitespacesAndNewlines)
            return modelId.isEmpty ? file.objectId : modelId
        case let .json(dict):
            if let name = dict["name"] as? String, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return name.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let modelId = dict["model_identifier"] as? String, !modelId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return modelId.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return objectId
        }
    }

    public var creationDate: Date? {
        switch self {
        case let .plist(file): file.creation
        case let .json(dict): Self.parseDate(dict["creation"])
        }
    }

    public var effectiveModifiedMs: Int64 {
        switch self {
        case let .plist(file):
            return file.effectiveModifiedMs
        case let .json(dict):
            if let ms = Self.parseInt64(dict["modifiedMs"]) { return ms }
            if let date = Self.parseDate(dict["modified"]) { return ConversationTimestamp.milliseconds(of: date) }
            if let date = Self.parseDate(dict["creation"]) { return ConversationTimestamp.milliseconds(of: date) }
            return 0
        }
    }

    public var modificationDate: Date? {
        let ms = effectiveModifiedMs
        return ms > 0 ? Date(timeIntervalSince1970: TimeInterval(ms) / 1000.0) : nil
    }

    private static func parseInt64(_ raw: Any?) -> Int64? {
        if let n = raw as? Int64 { return n }
        if let n = raw as? Int { return Int64(n) }
        if let n = raw as? NSNumber { return n.int64Value }
        return nil
    }

    private static func parseDate(_ raw: Any?) -> Date? {
        if let d = raw as? Date { return d }
        if let n = raw as? TimeInterval { return Date(timeIntervalSince1970: n) }
        if let str = raw as? String, let ms = ConversationTimestamp.milliseconds(of: str) {
            return Date(timeIntervalSince1970: TimeInterval(ms) / 1000.0)
        }
        return nil
    }
}
