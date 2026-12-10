import Foundation
import MarkdownParser
import WCDBSwift

// Removed Message/Attachment tombstones stay for 30 days for iCloud sync; empty their payloads early
// while preserving identity, dates, and `removed` without touching `modified` or `UploadQueue`.

extension Message.WebSearchStatus {
    /// Deterministic sorted-key JSON bytes so already-emptied rows are skipped on subsequent runs.
    static let removedColumnValue: Data = {
        var status = Message.WebSearchStatus()
        status.id = Storage.removedContentIdentifier
        return Storage.removedColumnValue(of: status)
    }()
}

extension Message.ToolStatus {
    static let removedColumnValue: Data = {
        var status = Message.ToolStatus()
        status.id = Storage.removedContentIdentifier
        return Storage.removedColumnValue(of: status)
    }()
}

extension Storage {
    static let removedContentIdentifier = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
    static let removedDocumentNodesColumnValue = Data("[]".utf8)

    static func removedColumnValue(of value: some Encodable) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        do { return try encoder.encode(value) }
        catch { fatalError("unable to encode the empty value of a removed row: \(error)") }
    }

    @discardableResult
    func clearRemovedContent(modifiedAfter: Date, handle: Handle) throws -> (messages: Int, attachments: Int) {
        let m = Message.Properties.self
        try handle.update(
            table: Message.tableName,
            on: [m.document, m.documentNodes, m.reasoningContent, m.webSearchStatus, m.toolStatus, m.metadata],
            with: [
                "", Storage.removedDocumentNodesColumnValue, "",
                Message.WebSearchStatus.removedColumnValue, Message.ToolStatus.removedColumnValue, nil,
            ],
            where: m.modified > modifiedAfter && m.removed == true
                && (m.document != "" || m.reasoningContent != "" || m.metadata.isNotNull()
                    // Compare BLOB lengths because literal bindings compare as text in SQLite.
                    || m.documentNodes.length() != Storage.removedDocumentNodesColumnValue.count
                    || m.webSearchStatus.length() != Message.WebSearchStatus.removedColumnValue.count
                    || m.toolStatus.length() != Message.ToolStatus.removedColumnValue.count),
        )
        let messages = handle.changes

        let a = Attachment.Properties.self
        try handle.update(
            table: Attachment.tableName,
            on: [a.data, a.previewImageData, a.imageRepresentation, a.representedDocument],
            with: [Data(), Data(), Data(), ""],
            where: a.modified > modifiedAfter && a.removed == true
                && (a.data.length() > 0 || a.previewImageData.length() > 0
                    || a.imageRepresentation.length() > 0 || a.representedDocument != ""),
        )
        return (messages, handle.changes)
    }
}
