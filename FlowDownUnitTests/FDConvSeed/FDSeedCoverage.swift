import Foundation

/// What one exported conversation holds, read back from the database file: row counts and the shapes it covers.
struct FDSeedConversationReport {
    let id: String
    let title: String
    let removed: Bool
    let isFavorite: Bool
    let shouldAutoRename: Bool
    let iconBytes: Int
    let modelId: String
    var messageCounts: [String: [String: Int]] = [:]
    var attachmentCounts: [String: [String: Int]] = [:]
    var coverage: Set<String> = []
    var firstCreation: Double = 0
    var lastCreation: Double = 0

    var json: [String: Any] {
        [
            "id": id, "title": title, "removed": removed, "is_favorite": isFavorite, "should_auto_rename": shouldAutoRename,
            "icon_bytes": iconBytes, "model_id": modelId,
            "counts": ["messages": messageCounts, "attachments": attachmentCounts],
            "coverage": coverage.sorted(),
            "first_message_at": FDSeedCoverage.iso(firstCreation), "last_message_at": FDSeedCoverage.iso(lastCreation),
        ]
    }
}

/// Reads an exported database and names what each conversation covers. Every item comes from the rows themselves,
/// so the manifest describes the file and not what the suite meant to write.
enum FDSeedCoverage {
    /// Shapes the seed database has to contain somewhere; the suite fails when one is missing.
    static let required: [String] = [
        "role:system", "role:user", "role:assistant", "role:hint", "role:toolHint", "role:webSearch", "role:userAttachmentHint",
        "holder:tool-attachments", "holder:generated-image",
        "reply:reasoning-and-text", "conv:multi-turn", "reply:100kb", "thinking:duration",
        "text:cjk", "text:emoji", "text:rtl", "text:code-fence", "text:unclosed-fence", "text:table",
        "reply:thinking-only", "reply:no-response", "reply:tiny",
        "tool:parallel-3", "meta:tool_call_group", "meta:tool_call_index", "meta:model_output", "meta:tool_extra_fields",
        "meta:placeholder_document", "tool:succeeded", "tool:execution-failed", "tool:denied", "tool:unknown", "tool:cancelled",
        "hint:tool-round-limit", "error:current", "hint:cancelled",
        "meta:previous_versions", "meta:version_created_at", "versions:previous>=3",
        "edit:in-place", "edit:redo", "delete:single", "delete:with-following",
        "attach:image-jpeg", "attach:image-png-alpha", "attach:image-downscaled", "attach:audio",
        "attach:text-file", "attach:pdf-text", "attach:web-text", "attach:pasted-text", "attach:tool-image", "attach:generated-image",
        "vision:on", "vision:off", "audio:on", "audio:off", "hint:visual-unsupported",
        "hint:context-trimmed", "hint:cache-reset", "meta:prompt_timestamp", "meta:model_id", "meta:tool_request", "meta:attachment_holder",
        "conv:template", "conv:compressed", "conv:welcome-guide", "conv:duplicated", "conv:favorite", "conv:auto-renamed", "conv:shortcut",
        "legacy:websearch-tool", "legacy:websearch-preaction", "legacy:websearch-failed", "legacy:toolhint-request-only",
        "legacy:holder-no-group", "error:legacy",
        "removed:message", "removed:message-cleared", "removed:message-kept",
        "removed:attachment", "removed:attachment-cleared", "removed:attachment-kept", "removed:conversation",
        "thinking:fractional",
    ]

    struct Context {
        /// Exact hint texts as this build localizes them, mapped to coverage items.
        var hintItems: [String: String]
        /// Localized forms of the fixed English strings the pipeline writes, keyed by their English text.
        var localized: [String: String]
        /// Capabilities of each model a conversation names in `modelId`.
        var capabilities: [String: Set<String>]
        /// Conversation icons the app draws for one kind of conversation, such as the Shortcuts quick reply icon.
        var iconItems: [Data: String] = [:]

        func text(_ key: String) -> String { localized[key] ?? key }
    }

    static let zeroUUID = "00000000-0000-0000-0000-000000000000"

    static func iso(_ seconds: Double) -> String {
        guard seconds > 0 else { return "" }
        return ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: seconds))
    }

    static func analyze(_ db: FDSQLite, conversationIDs: [String], context: Context) throws -> [FDSeedConversationReport] {
        try conversationIDs.compactMap { try analyzeConversation($0, db: db, context: context) }
    }

    private static func analyzeConversation(_ id: String, db: FDSQLite, context: Context) throws -> FDSeedConversationReport? {
        guard let conv = try db.query("SELECT title, removed, isFavorite, shouldAutoRename, icon, modelId FROM Conversation WHERE objectId = ?", [id]).first else { return nil }
        let icon = conv[4].data
        var report = FDSeedConversationReport(
            id: id, title: conv[0].string, removed: conv[1].int != 0, isFavorite: conv[2].int != 0,
            shouldAutoRename: conv[3].int != 0, iconBytes: icon.count, modelId: conv[5].string,
        )
        let rows = try db.query(
            "SELECT objectId, role, document, reasoningContent, thinkingDuration, metadata, toolStatus, webSearchStatus, removed, creation FROM Message WHERE conversationId = ? ORDER BY creation, rowid",
            [id],
        )
        var items: Set<String> = []
        if report.isFavorite { items.insert("conv:favorite") }
        if report.removed { items.insert("removed:conversation") }
        if report.iconBytes > 0 { items.insert("conv:icon") }
        if let item = context.iconItems[icon] { items.insert(item) }
        if report.title.hasSuffix(" Copy") { items.insert("conv:duplicated") }
        if !report.shouldAutoRename, report.iconBytes > 0, report.title.contains("renamed") { items.insert("conv:auto-renamed") }

        var groups: [String: Int] = [:]
        var userTurns = 0
        var removedFlags: [(removed: Bool, role: String)] = []
        var hasImageOnUserTurn = false
        var hasAudioOnUserTurn = false
        var userMessageIDs: Set<String> = []
        report.firstCreation = rows.first?[9].double ?? 0
        report.lastCreation = rows.last?[9].double ?? 0

        for row in rows {
            let role = row[1].string
            let document = row[2].string
            let reasoning = row[3].string
            let thinking = row[4].double
            let metadata = (try? JSONSerialization.jsonObject(with: row[5].data, options: [.fragmentsAllowed])) as? [String: Any] ?? [:]
            let tool = (try? JSONSerialization.jsonObject(with: row[6].data)) as? [String: Any] ?? [:]
            let search = (try? JSONSerialization.jsonObject(with: row[7].data)) as? [String: Any] ?? [:]
            let removed = row[8].int != 0
            removedFlags.append((removed, role))
            let bucket = removed ? "removed" : "active"
            report.messageCounts[role, default: [:]][bucket, default: 0] += 1

            if removed {
                items.insert("removed:message")
                let cleared = document.isEmpty && reasoning.isEmpty && row[5].isNull && (tool["id"] as? String) == zeroUUID
                items.insert(cleared ? "removed:message-cleared" : "removed:message-kept")
                continue
            }
            items.insert("role:\(role)")
            for key in metadata.keys { items.insert("meta:\(key)") }
            items.formUnion(textItems(document))
            if thinking > 0 { items.insert("thinking:duration") }
            if thinking != thinking.rounded() { items.insert("thinking:fractional") }
            if document.contains("(edited in place)") { items.insert("edit:in-place") }

            switch role {
            case "assistant":
                let trimmed = document.trimmingCharacters(in: .whitespacesAndNewlines)
                let isError = trimmed.hasPrefix("```error\n") || trimmed.hasPrefix("```\n")
                if trimmed.hasPrefix("```error\n") { items.insert("error:current") }
                if trimmed.hasPrefix("```\n"), !trimmed.dropFirst(4).contains("```") { items.insert("error:legacy") }
                if !reasoning.isEmpty, !trimmed.isEmpty, !isError, metadata["placeholder_document"] == nil, trimmed != thinkingOnlyText { items.insert("reply:reasoning-and-text") }
                if trimmed == thinkingOnlyText { items.insert("reply:thinking-only") }
                if trimmed.hasSuffix("No response from model.") { items.insert("reply:no-response") }
                if !trimmed.isEmpty, trimmed.count <= 2, !isError { items.insert("reply:tiny") }
                if document.utf8.count >= 100 * 1024 { items.insert("reply:100kb") }
                if document.contains("Welcome to FlowDown") { items.insert("conv:welcome-guide") }
                if let versions = metadata["previous_versions"] as? [Any], versions.count >= 3 { items.insert("versions:previous>=3") }
                if let encoded = metadata["previous_versions"] as? String,
                   let versions = try? JSONSerialization.jsonObject(with: Data(encoded.utf8)) as? [Any], versions.count >= 3
                { items.insert("versions:previous>=3") }
            case "user":
                let holder = metadata["attachment_holder"] as? Bool ?? false
                let group = metadata["tool_call_group"] as? String
                if holder {
                    if group != nil { items.insert("holder:tool-attachments") }
                    if document == context.text("Received an image") { items.insert("holder:generated-image") }
                    if group == nil, document != context.text("Received an image") { items.insert("legacy:holder-no-group") }
                } else if document.hasPrefix("Collected ") {
                    items.insert("legacy:holder-no-flag")
                } else {
                    userTurns += 1
                    userMessageIDs.insert(row[0].string)
                    if document.contains("(redo)") { items.insert("edit:redo") }
                }
            case "hint":
                if let item = context.hintItems[document] { items.insert(item) }
                if document.hasPrefix("Inference cache reset") { items.insert("hint:cache-reset") }
                if document.hasPrefix("Stopped after"), document.contains("rounds of tool calls") { items.insert("hint:tool-round-limit") }
            case "toolHint":
                let state = tool["state"] as? Int ?? -1
                let message = tool["message"] as? String ?? ""
                let output = metadata["model_output"] as? String ?? ""
                if state == 1 { items.insert("tool:succeeded") }
                if state == 2 { items.insert("tool:failed") }
                if message == context.text("Tool call denied.") { items.insert("tool:denied") }
                if message == context.text("Cancelled by user.") { items.insert("tool:cancelled") }
                if output.hasPrefix("No tool named") { items.insert("tool:unknown") }
                if output.hasPrefix("Tool execution failed") { items.insert("tool:execution-failed") }
                if let group = metadata["tool_call_group"] as? String { groups[group, default: 0] += 1 }
                if metadata["tool_request"] != nil, metadata["tool_call_group"] == nil, metadata["model_output"] == nil { items.insert("legacy:toolhint-request-only") }
                if metadata["tool_request"] == nil { items.insert("legacy:toolhint-status-only") }
            case "webSearch":
                items.insert(metadata["tool_request"] == nil ? "legacy:websearch-preaction" : "legacy:websearch-tool")
                if (search["proccessProgress"] as? Double ?? 0) < 0 { items.insert("legacy:websearch-failed") }
            case "userAttachmentHint":
                items.insert("legacy:user-attachment-hint")
            default:
                break
            }
        }
        if userTurns >= 3 { items.insert("conv:multi-turn") }
        if groups.values.contains(where: { $0 >= 2 }) { items.insert("tool:parallel") }
        if groups.values.contains(where: { $0 >= 3 }) { items.insert("tool:parallel-3") }
        for index in removedFlags.indices where removedFlags[index].removed && !report.removed {
            let before = index > 0 ? removedFlags[index - 1].removed : false
            let after = index + 1 < removedFlags.count ? removedFlags[index + 1].removed : false
            if !before, !after, index > 0, index + 1 < removedFlags.count { items.insert("delete:single") }
            if !before, after, removedFlags[index].role == "user" { items.insert("delete:with-following") }
        }

        let attachments = try db.query(
            "SELECT a.messageId, a.type, a.name, a.imageRepresentation, a.previewImageData, a.representedDocument, a.removed, a.data FROM Attachment a JOIN Message m ON a.messageId = m.objectId WHERE m.conversationId = ? ORDER BY a.creation",
            [id],
        )
        for row in attachments {
            let type = row[1].string
            let name = row[2].string
            let image = row[3].data
            let removed = row[6].int != 0
            report.attachmentCounts[type, default: [:]][removed ? "removed" : "active", default: 0] += 1
            if removed {
                items.insert("removed:attachment")
                let cleared = image.isEmpty && row[4].data.isEmpty && row[5].string.isEmpty && row[7].data.isEmpty
                items.insert(cleared ? "removed:attachment-cleared" : "removed:attachment-kept")
                continue
            }
            let onUserTurn = userMessageIDs.contains(row[0].string)
            switch type {
            case "image":
                if FDSeedMedia.isJPEG(image) { items.insert("attach:image-jpeg") }
                if FDSeedMedia.isPNGWithAlpha(image) { items.insert("attach:image-png-alpha") }
                // Pictures over 2048 pixels are stored scaled to exactly 2048 on the long side.
                if let size = FDSeedMedia.pixelSize(of: image), max(size.width, size.height) == 2048 { items.insert("attach:image-downscaled") }
                if name == context.text("Tool Provided Image") { items.insert("attach:tool-image") }
                if name.hasPrefix(context.text("Generated Image")) { items.insert("attach:generated-image") }
                if onUserTurn { hasImageOnUserTurn = true }
            case "audio":
                items.insert("attach:audio")
                if onUserTurn { hasAudioOnUserTurn = true }
            case "text":
                if name.lowercased().hasSuffix(".pdf") { items.insert("attach:pdf-text") }
                else if name.hasPrefix(context.text("Pasteboard") + "-") { items.insert("attach:pasted-text") }
                else if name.lowercased().hasSuffix(".txt") { items.insert("attach:text-file") }
                else { items.insert("attach:web-text") }
            default:
                break
            }
        }
        let capabilities = context.capabilities[report.modelId] ?? []
        if hasImageOnUserTurn { items.insert(capabilities.contains("visual") ? "vision:on" : "vision:off") }
        if hasAudioOnUserTurn { items.insert(capabilities.contains("auditory") ? "audio:on" : "audio:off") }
        report.coverage = items
        return report
    }

    static let thinkingOnlyText = "Thinking finished without output any content."

    static func textItems(_ text: String) -> Set<String> {
        var items: Set<String> = []
        var emoji = false
        var cjk = false
        var rtl = false
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x4E00 ... 0x9FFF, 0x3400 ... 0x4DBF, 0x3040 ... 0x30FF: cjk = true
            case 0x0590 ... 0x05FF, 0x0600 ... 0x06FF: rtl = true
            default: break
            }
            if scalar.properties.isEmojiPresentation || (scalar.properties.isEmoji && scalar.value > 0x238C) { emoji = true }
        }
        if cjk { items.insert("text:cjk") }
        if emoji { items.insert("text:emoji") }
        if rtl { items.insert("text:rtl") }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let isError = trimmed.hasPrefix("```error\n") || trimmed.hasPrefix("```\n")
        let fences = text.components(separatedBy: "```").count - 1
        if !isError, fences >= 2 { items.insert("text:code-fence") }
        if !isError, fences % 2 == 1 { items.insert("text:unclosed-fence") }
        if text.contains("|---") || text.contains("| --- |") || text.contains("|:---") { items.insert("text:table") }
        return items
    }
}
