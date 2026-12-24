import ChatClientKit
import ConfigurableKit
import Foundation
import Storage
import UIKit

/// `.code` runs code the model wrote inside the app; like `.privateData` and `.external`, it asks first under Require Confirmation.
enum ModelToolAccess: Sendable, Equatable { case general, privateData, external, code }
enum ModelToolGroup: Sendable, Equatable { case calendar, reminders }

struct ModelToolContext: @unchecked Sendable {
    let session: ConversationSession?
    let row: Message?
    /// Stores a file the tool wrote for the user in the conversation, and throws when it cannot, so that the tool can tell
    /// the model. The conversation names the file in the call's result. Nil when the tool runs outside a conversation.
    var storeFile: (@Sendable (ModelToolOutput.TextFile) async throws -> Void)?
    static let headless = ModelToolContext(session: nil, row: nil)
}

enum ModelToolError {
    static func failure(_ message: String) -> NSError { NSError(domain: String(localized: "Tool"), code: -1, userInfo: [NSLocalizedDescriptionKey: message]) }
    static func invalidArguments(_ message: String) -> NSError { NSError(domain: String(localized: "Tool"), code: 400, userInfo: [NSLocalizedDescriptionKey: message]) }
}

struct ModelToolDenial: Error {}

/// What a tool throws when it failed, or was stopped, after it had written files for the user (`ModelToolOutput.files`):
/// they stay in the conversation all the same, and `note` tells the model so.
struct ModelToolFilesKept: LocalizedError {
    let reason: Error
    let files: [ModelToolOutput.TextFile]
    let note: String
    var errorDescription: String? { "\(reason.localizedDescription)\n\n\(note)" }
}

struct ModelToolOutput: Sendable {
    struct Attachment: Sendable {
        let name: String
        let data: Data
        let mimeType: String?
    }
    struct TextFile: Sendable, Equatable {
        let name: String
        let text: String
    }
    var text: String
    var images: [Attachment] = []
    var audio: [Attachment] = []
    /// Text files written for the user: they show as cards below the answer, and the model never gets them back.
    var files: [TextFile] = []
    private static let textLimit = 64 * 1024

    var truncatedText: String {
        text.count > Self.textLimit
            ? "\(String(text.prefix(Self.textLimit)))...\n[truncated output due to length exceeding \(Self.textLimit) characters]"
            : text
    }

    var modelText: String {
        let truncated = truncatedText
        return truncated.nilIfEmpty == nil ? Self.emptyModelText : truncated
    }

    /// What the model receives for a call that returned nothing. Fixed English, like every other text only the model reads,
    /// so a later turn replays the same bytes whatever the app language.
    static let emptyModelText = "Tool executed successfully with no output"
}

enum ModelToolFieldUpdate<Value: Equatable>: Equatable {
    case unchanged, clear, set(Value)

    func apply(to target: inout Value?) {
        switch self {
        case .unchanged: break
        case .clear: target = nil
        case let .set(value): target = value
        }
    }

    func appendDescription(to lines: inout [String], cleared: () -> String, set: (Value) -> String) {
        switch self {
        case .unchanged: break
        case .clear: lines.append(cleared())
        case let .set(value): lines.append(set(value))
        }
    }
}

struct ModelToolParameter: Sendable {
    let name, type, description: String
    var enumValues: [String]? = nil
    var required = false

    static func str(_ name: String, _ description: String, required: Bool = false) -> Self { .init(name: name, type: "string", description: description, required: required) }
    static func bool(_ name: String, _ description: String) -> Self { .init(name: name, type: "boolean", description: description) }
    static func int(_ name: String, _ description: String) -> Self { .init(name: name, type: "integer", description: description) }
    static func choices(_ name: String, _ values: [String], _ description: String) -> Self { .init(name: name, type: "string", description: description, enumValues: values) }

    var schema: AnyCodingValue {
        var dict: [String: AnyCodingValue] = ["type": .string(type), "description": .string(description)]
        if let enumValues { dict["enum"] = .array(enumValues.map(AnyCodingValue.string)) }
        return .object(dict)
    }
}

protocol ModelTool: AnyObject, Sendable {
    var definition: ChatRequestBody.Tool { get }
    var interfaceName: String { get }
    var interfaceIcon: String { get }
    var access: ModelToolAccess { get }
    var transcriptRole: Message.Role { get }
    var argumentOrder: [String] { get }
    func approvalSummary(for arguments: ModelToolArguments) async -> String?
    /// Code the approval card shows once the user taps View Details, in a monospaced font with invisible characters revealed.
    func approvalCode(for arguments: ModelToolArguments) -> String?
    func execute(_ arguments: ModelToolArguments, context: ModelToolContext) async throws -> ModelToolOutput
}

extension ModelTool {
    var functionName: String {
        switch definition { case let .function(name, _, _, _): name }
    }
    var access: ModelToolAccess { .general }
    var transcriptRole: Message.Role { .toolHint }
    var argumentOrder: [String] { [] }
    func approvalSummary(for _: ModelToolArguments) async -> String? { nil }
    func approvalCode(for _: ModelToolArguments) -> String? { nil }
}

protocol ConfigurableModelTool: ModelTool {
    static var controlObject: ConfigurableObject { get }
    /// Whether the tool is on before the user flips its toggle. A requirement so a tool that must stay off can say so even when its default cannot be read.
    static var isEnabledByDefault: Bool { get }
    var group: ModelToolGroup? { get }
    var isEnabled: Bool { get set }
    var toolName: String { get }
    var toolDescription: String { get }
    var parameters: [ModelToolParameter] { get }
}

extension ConfigurableModelTool {
    var group: ModelToolGroup? { nil }
    var interfaceName: String { String(localized: Self.controlObject.title) }
    var interfaceIcon: String { Self.controlObject.icon }
    var argumentOrder: [String] { parameters.map(\.name) }
    var definition: ChatRequestBody.Tool {
        .function(
            name: toolName, description: toolDescription,
            parameters: [
                "type": .string("object"),
                "properties": .object(Dictionary(uniqueKeysWithValues: parameters.map { ($0.name, $0.schema) })),
                "required": .array(parameters.filter(\.required).map { .string($0.name) }),
                "additionalProperties": .bool(false),
            ],
            strict: false,
        )
    }
    /// Until the user flips the toggle, the tool follows its toggle's default, the same value the Settings row shows.
    static var isEnabledByDefault: Bool { defaultEnabled(fallback: true) }
    /// The toggle's default, or `fallback` when it cannot be read as a Bool.
    static func defaultEnabled(fallback: Bool) -> Bool { controlObject.valueStorage.defaultValue.decodingValue(defaultValue: fallback) }
    var isEnabled: Bool {
        get { ConfigurableKit.value(forKey: Self.controlObject.key) ?? Self.isEnabledByDefault }
        set { ConfigurableKit.set(value: newValue, forKey: Self.controlObject.key) }
    }
    func createConfigurableObjectView() -> UIView { MainActor.assumeIsolated { Self.controlObject.createView() } }
    static func toggleObject(_ icon: String, _ title: String.LocalizationValue, _ explain: String.LocalizationValue, _ key: String, defaultValue: Bool = true) -> ConfigurableObject {
        .init(icon: icon, title: title, explain: explain, key: key, defaultValue: defaultValue, annotation: .toggle)
    }
}

protocol CalendarModelTool: ConfigurableModelTool {}
extension CalendarModelTool {
    var access: ModelToolAccess { .privateData }
    var group: ModelToolGroup? { .calendar }
}

protocol ReminderModelTool: ConfigurableModelTool {}
extension ReminderModelTool {
    var access: ModelToolAccess { .privateData }
    var group: ModelToolGroup? { .reminders }
}

enum AttachmentDataParser {
    static func decodeData(from dataString: String) -> Data? {
        if dataString.hasPrefix("data:") {
            if let range = dataString.range(of: ";base64,") { return Data(base64Encoded: String(dataString[range.upperBound...])) }
            guard let comma = dataString.firstIndex(of: ",") else { return nil }
            let payload = String(dataString[dataString.index(after: comma)...])
            return Data(base64Encoded: payload) ?? Data(payload.utf8)
        }
        return Data(base64Encoded: dataString, options: .ignoreUnknownCharacters) ?? Data(dataString.utf8)
    }
}
