import Foundation

public struct LocalModel: Codable, Equatable, Hashable, Identifiable {
    public var id: String
    public var model_identifier: String
    public var downloaded: Date
    public var size: UInt64
    public var capabilities: Set<ModelCapabilities> = []
    public var context: ModelContextLength
    public var temperature_preference: ModelTemperaturePreference

    public init(
        id: String = UUID().uuidString,
        model_identifier: String,
        downloaded: Date,
        size: UInt64,
        capabilities: Set<ModelCapabilities>,
        context: ModelContextLength = .short_8k,
        temperature_preference: ModelTemperaturePreference = .inherit,
    ) {
        self.id = id
        self.model_identifier = model_identifier
        self.downloaded = downloaded
        self.size = size
        self.capabilities = capabilities
        self.context = context
        self.temperature_preference = temperature_preference
    }

    private enum CodingKeys: String, CodingKey {
        case id, model_identifier, downloaded, size, capabilities, context, temperature_preference
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeOrDefault(.id, default: UUID().uuidString)
        model_identifier = try c.decode(String.self, forKey: .model_identifier)
        downloaded = try c.decode(Date.self, forKey: .downloaded)
        size = try c.decode(UInt64.self, forKey: .size)
        capabilities = try c.decodeOrDefault(.capabilities, default: [])
        context = try c.decodeOrDefault(.context, default: .short_8k)
        temperature_preference = try c.decodeOrDefault(.temperature_preference, default: .inherit)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(model_identifier, forKey: .model_identifier)
        try c.encode(downloaded, forKey: .downloaded)
        try c.encode(size, forKey: .size)
        if !capabilities.isEmpty { try c.encode(capabilities, forKey: .capabilities) }
        try c.encode(context, forKey: .context)
        try c.encode(temperature_preference, forKey: .temperature_preference)
    }
}

/// A folder `<name>.fdlm` with `manifest` and `content` inside is one model, which Files and Finder show as one item.
public extension LocalModel {
    static let packageExtension = "fdlm"
    static let packageTypeIdentifier = "wiki.qaq.fdlm"

    static func isPackageName(_ name: String) -> Bool {
        (name as NSString).pathExtension.lowercased() == packageExtension
    }

    /// A link in a package from somewhere else could show files of this app as part of the model.
    static func hasSymbolicLinks(in folder: URL) -> Bool {
        func isLink(_ url: URL) -> Bool { (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink ?? true }
        guard !isLink(folder), let items = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isSymbolicLinkKey]) else { return true }
        for case let item as URL in items where isLink(item) { return true }
        return false
    }
}
