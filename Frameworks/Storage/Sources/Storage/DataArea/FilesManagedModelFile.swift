import Foundation

/// A subscription model account file (`ManagedModels/<objectId>.fdmm`) validated for the Files app and `FilesCopy`.
///
/// `.fdmm` files never store credentials (tokens stay strictly in this device's Keychain). Validation is fail-closed:
/// corrupt files, files written by a newer format version, or files containing any credential-like key at any nesting
/// depth are refused.
public enum FilesManagedModelFile {
    /// `data` is safe to hand out to Files and contains no credential keys.
    case usable(ManagedModelFile, data: Data)
    /// `keepsKey`: a credential-like key was found in the file; otherwise the file is damaged or from a newer version.
    /// `name`: safe display title when known.
    case unusable(keepsKey: Bool, ManagedModelFile?, name: String?)

    /// The subscription providers known to this version of FlowDown.
    public static let knownProviders: Set<String> = [
        "chatgpt",
        "anthropic",
        "github-copilot",
        "cursor",
        "devin",
        "kiro",
        "qoder",
        "workbuddy",
        "trae",
        "raccoon",
        "kimi-code",
        "xai",
        "google-ai-ultra",
        "zai",
        "openrouter",
        "opencode-go",
        "opencode",
        "fireworks-nexus",
    ]

    private static let extraCredentialCollapsedKeys: Set<String> = [
        "extagenthostid",
        "tokens",
        "headers",
        "accesstoken",
        "refreshtoken",
        "idtoken",
        "access",
        "refresh",
        "key",
    ]

    public static func isKnownProvider(_ provider: String) -> Bool {
        knownProviders.contains(provider)
    }

    /// Human-readable provider display name for filenames. Falls back to the raw provider string for unknown/future values.
    public static func providerDisplayName(for provider: String) -> String {
        switch provider {
        case "chatgpt": "ChatGPT"
        case "anthropic": "Claude"
        case "github-copilot": "GitHub Copilot"
        case "cursor": "Cursor"
        case "devin": "Devin"
        case "kiro": "Kiro"
        case "qoder": "Qoder"
        case "workbuddy": "WorkBuddy"
        case "trae": "Trae"
        case "raccoon": "Raccoon"
        case "kimi-code": "Kimi Code"
        case "xai": "xAI Grok"
        case "google-ai-ultra": "Google AI Ultra"
        case "zai": "Z.AI Coding Plan"
        case "openrouter": "OpenRouter"
        case "opencode-go": "OpenCode Go"
        case "opencode": "OpenCode Zen"
        case "fireworks-nexus": "Fireworks Nexus"
        default: provider.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    /// Human-readable title stem (without `.fdmm` extension): `<ProviderName> (<AccountDisplayName>)` when the account
    /// has a non-empty display name/email/label distinct from the provider name, or `<ProviderName>` otherwise.
    public static func displayTitle(for file: ManagedModelFile) -> String {
        let providerName = providerDisplayName(for: file.provider)
        let baseProvider = providerName.isEmpty ? file.objectId : providerName
        let accountName = file.account.email.trimmingCharacters(in: .whitespacesAndNewlines)
        if accountName.isEmpty || accountName.caseInsensitiveCompare(baseProvider) == .orderedSame {
            return baseProvider
        }
        return "\(baseProvider) (\(accountName))"
    }

    /// Case-insensitive detector for credential-like keys forbidden anywhere inside `.fdmm` property lists.
    public static func isCredentialKey(_ key: String) -> Bool {
        if CloudModelSecretSanitizer.isCredentialKey(key) { return true }
        let collapsed = key.lowercased().filter { $0.isLetter || $0.isNumber }
        return extraCredentialCollapsedKeys.contains(collapsed)
    }

    /// Recursively inspects a parsed property list object for any forbidden credential key at any depth.
    public static func hasCredentialKeys(inPlistObject object: Any) -> Bool {
        if let dict = object as? [String: Any] {
            for (key, value) in dict {
                if isCredentialKey(key) { return true }
                if hasCredentialKeys(inPlistObject: value) { return true }
            }
            return false
        }
        if let array = object as? [Any] {
            return array.contains { hasCredentialKeys(inPlistObject: $0) }
        }
        return false
    }

    /// Fail-closed check on raw `.fdmm` bytes. Returns `true` if the bytes are not a valid property list dictionary or
    /// contain any credential-like key at any depth.
    public static func hasCredentialKeys(in data: Data) -> Bool {
        guard !data.isEmpty,
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any]
        else { return true }
        return hasCredentialKeys(inPlistObject: plist)
    }

    /// Validates raw `.fdmm` bytes for reading, listing, and mirroring into `FilesCopy`.
    public init(data: Data) {
        guard !data.isEmpty,
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any]
        else {
            self = .unusable(keepsKey: false, nil, name: nil)
            return
        }
        let decoded = try? ManagedModelFile.decode(from: data)
        if Self.hasCredentialKeys(inPlistObject: plist) {
            let safeName = decoded.map(Self.displayTitle(for:))
            self = .unusable(keepsKey: true, decoded, name: safeName)
            return
        }
        guard let file = decoded,
              file.formatVersion >= 1,
              file.formatVersion <= ManagedModelFile.currentFormatVersion,
              SmallFileKind.isValidObjectId(file.objectId)
        else {
            self = .unusable(keepsKey: false, nil, name: nil)
            return
        }
        self = .usable(file, data: data)
    }

    /// Returns `data` only when it is a valid `.fdmm` with zero credential keys; nil otherwise.
    public static func withoutCredentials(_ data: Data) -> Data? {
        guard case let .usable(_, validData) = FilesManagedModelFile(data: data),
              !hasCredentialKeys(in: validData)
        else { return nil }
        return validData
    }

    /// Fail-closed validation for externally modified or imported `.fdmm` files from the Files app.
    /// Requires a valid property list, zero credential-like keys, valid `ManagedModelFile` decoding, valid `objectId`,
    /// `formatVersion` within supported bounds, and a known `provider`.
    public static func edited(_ data: Data) throws -> ManagedModelFile {
        guard !data.isEmpty,
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any]
        else {
            throw FilesChangeError.invalidDocument("the .fdmm file cannot be read")
        }
        if hasCredentialKeys(inPlistObject: plist) {
            throw FilesChangeError.plaintextSecrets
        }
        guard let file = try? ManagedModelFile.decode(from: data) else {
            throw FilesChangeError.invalidDocument("the .fdmm file cannot be read")
        }
        guard file.formatVersion >= 1, file.formatVersion <= ManagedModelFile.currentFormatVersion else {
            throw FilesChangeError.invalidDocument("unsupported .fdmm format version")
        }
        guard SmallFileKind.isValidObjectId(file.objectId) else {
            throw FilesChangeError.invalidDocument("the .fdmm objectId is invalid")
        }
        guard isKnownProvider(file.provider) else {
            throw FilesChangeError.invalidDocument("unknown subscription provider")
        }
        return file
    }

    /// Returns a copy of `file` with updated `objectId` (optional) and modification timestamp.
    public static func updating(_ file: ManagedModelFile, objectId: String? = nil, modifiedMs: Int64) -> ManagedModelFile {
        var copy = file
        if let objectId { copy.objectId = objectId }
        copy.modifiedMs = modifiedMs
        copy.modified = Date(timeIntervalSince1970: TimeInterval(modifiedMs) / 1000.0)
        return copy
    }
}
