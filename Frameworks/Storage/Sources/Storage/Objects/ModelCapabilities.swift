import Foundation
import WCDBSwift

public enum ModelCapabilities: String, Codable, CaseIterable, Equatable, Sendable, ColumnCodable {
    case visual, auditory, tool, developerRole
    /// Thinking models whose prior reasoning must be sent back as `reasoning_content`.
    case preservedThinking
}

public enum ModelContextLength: Int, Codable, CaseIterable, Equatable, Sendable, ColumnCodable {
    case short_4k = 4000
    case short_8k = 8000
    case medium_16k = 16000
    case medium_32k = 32000
    case medium_64k = 64000
    case long_100k = 100_000
    case long_200k = 200_000
    case huge_1m = 1_000_000
    case infinity = 2_147_483_647

    public init?(with value: WCDBSwift.Value) { self.init(rawValue: value.intValue) }
    public func archivedValue() -> WCDBSwift.Value { .init(rawValue) }
    public static var columnType: ColumnType { .integer64 }
}

public enum ModelTemperaturePreference: String, CaseIterable, Equatable, Codable, Sendable, ColumnCodable {
    case inherit
    case custom

    public init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? ""
        self = Self(rawValue: raw) ?? .inherit
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public init?(with value: WCDBSwift.Value) {
        self = Self(rawValue: value.stringValue) ?? .inherit
    }
}
