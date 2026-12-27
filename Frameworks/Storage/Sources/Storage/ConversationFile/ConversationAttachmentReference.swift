import Darwin
import Foundation

/// A picture or file a message of a conversation holds, as its record names it.
public struct ConversationAttachmentReference: Equatable, Sendable {
    /// Its name in `attachments/`.
    public let file: String
    /// The name it has for the person. Nil when it never had one.
    public let name: String?
    public let isPicture: Bool
    public let bytes: Int64?
    /// When its message was made.
    public let timestampMs: Int64?
    /// Relative path in `files/` when the full original is stored in the conversation folder.
    public let conversationFile: String?

    public init(file: String, name: String? = nil, isPicture: Bool = false, bytes: Int64? = nil, timestampMs: Int64? = nil, conversationFile: String? = nil) {
        self.file = file
        self.name = name
        self.isPicture = isPicture
        self.bytes = bytes
        self.timestampMs = timestampMs
        self.conversationFile = conversationFile
    }

    /// The pictures and files of all messages in a conversation file, in the file's order, each once. Not those of a
    /// deleted message, nor what no message names: previews, the icon, a draft. Only the lines that can say something about
    /// it are parsed, one at a time: a long conversation is far larger than what is looked for here.
    public static func all(in jsonl: Data) -> [ConversationAttachmentReference] {
        var byRecord: [String: [ConversationAttachmentReference]] = [:]
        var order: [String] = []
        jsonl.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var start = 0
            while start < raw.count {
                let end = memchr(base + start, 0x0A, raw.count - start).map { base.distance(to: UnsafeRawPointer($0)) } ?? raw.count
                defer { start = end + 1 }
                let line = UnsafeRawBufferPointer(rebasing: raw[start ..< end])
                guard line.contains("\"file\"") || line.contains("\"erased\""),
                      let json = try? ConversationJSON.parse(Data(line)), let id = json["id"]?.stringValue
                else { continue }
                // A later line with the same id takes the place of the earlier one.
                if byRecord.updateValue(references(in: ConversationLine(raw: Data(), json: json)), forKey: id) == nil { order.append(id) }
            }
        }
        var known: Set<[String?]> = []
        return order.flatMap { byRecord[$0] ?? [] }.filter { known.insert([$0.file, $0.name, $0.conversationFile]).inserted }
    }

    private static func references(in line: ConversationLine) -> [ConversationAttachmentReference] {
        guard !line.isErased else { return [] }
        let blocks = (line.json["message"]?["content"] ?? line.json["content"])?.arrayValue ?? []
        return blocks.compactMap { block in
            // A conversation can come from anywhere: only a plain name stays inside `attachments/`.
            guard let fd = block["fd"], let file = fd["file"]?.stringValue, !file.isEmpty, !file.hasPrefix("."), !file.contains("/") else { return nil }
            return ConversationAttachmentReference(
                file: file, name: fd["name"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }, isPicture: block["type"]?.stringValue == "image",
                bytes: fd["bytes"]?.int64Value, timestampMs: line.timestampMilliseconds,
                conversationFile: fd["conversationFile"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 },
            )
        }
    }
}

private extension UnsafeRawBufferPointer {
    func contains(_ text: StaticString) -> Bool {
        baseAddress.map { memmem($0, count, text.utf8Start, text.utf8CodeUnitCount) != nil } ?? false
    }
}
