import Foundation

/// The rows today's conversation view reads (`Message` and `Attachment`), built in memory from a conversation file on the
/// 6.0 path, so that the view and its cells stay as they are (component C5 of the step 2 design). Nothing here touches
/// the database. It reads back what `LegacyConversationConverter` writes, so a converted conversation shows the rows the
/// database gives today (`ConversationSession.refreshContentsFromDatabase`):
/// - system: its text; a record with no text (the sections and tools of a request) makes no row;
/// - user: the text blocks without `fd.kind`; the attachment blocks (images, `fd.kind` audio and document) become its
///   attachments in block order; `fd.promptTimestamp`, `fd.attachmentHolder` and `fd.toolCallGroup` go back into the
///   metadata under today's keys;
/// - assistant: the thinking, and the text (the placeholder of `fd.placeholder`; `emptyMessage` for a reply with only
///   thinking, as opening a conversation shows it today). A reply with no text, thinking or placeholder (one that only
///   called tools, or a converted stand-in that holds the calls of rows without a reply) makes no row: the view shows
///   nothing for it today either. Its previous versions (`fd.versionOf`) go into `previous_versions`, newest first;
/// - toolResult: a toolHint row, or a webSearch row when `details.fd` holds a search, with the state and text of
///   `details.fd` and the request of the call it answers (the closest assistant before it holds the call); a toolHint
///   row keeps the text sent for it in `model_output` when it differs from the text shown;
/// - `flowdown.legacyStep`: the step's toolHint or webSearch row; `flowdown.hint`: a hint row.
/// Row ids are record ids. Attachment ids are the `fd.id` the blocks keep (today's attachment ids); the view shows only
/// attachments whose id is a UUID, as today.
public enum FDConvDisplayRows {
    public struct Rows {
        public var messages: [Message]
        public var attachments: [String: [Attachment]]

        public init(messages: [Message] = [], attachments: [String: [Attachment]] = [:]) {
            self.messages = messages
            self.attachments = attachments
        }
    }

    /// Today's metadata keys (`ConversationSession`'s, and the converter's `Key`).
    public enum Key {
        public static let promptTimestamp = "prompt_timestamp"
        public static let previousVersions = "previous_versions"
        /// On a version in `previous_versions`: `BranchSwitch.needsButton`. Only on the rows, never in the file.
        public static let holdsMessages = "holds_messages"
        public static let versionCreatedAt = "version_created_at"
        public static let modelId = "model_id"
        public static let toolRequest = "tool_request"
        public static let toolCallGroup = "tool_call_group"
        public static let toolCallIndex = "tool_call_index"
        public static let toolExtraFields = "tool_extra_fields"
        public static let modelOutput = "model_output"
        public static let placeholderDocument = "placeholder_document"
        public static let attachmentHolder = "attachment_holder"
        /// The provider's code of an error reply.
        public static let errorCode = "error_code"
    }

    /// The rows of the branch that ends at `leafId` (the active branch when nil).
    /// - Parameters:
    ///   - emptyMessage: the app's "Empty message." in the app language.
    ///   - compactionMessage: the app's "Context automatically compacted." in the app language.
    ///   - attachmentData: the package's bytes by `fd.file`.
    public static func rows(
        of tree: ConversationTree,
        conversationId: String,
        leafId: String? = nil,
        emptyMessage: String = "Empty message.",
        compactionMessage: String = "Context automatically compacted.",
        attachmentData: (String) -> Data?
    ) -> Rows {
        var rows = Rows()
        // The calls of the closest assistant shown so far, by id: (the block, its place among the calls, the group).
        var calls: [String: (block: PIToolCallContent, index: Int, group: String?)] = [:]
        for item in tree.displayItems(leafId: leafId) {
            let entry = item.entry
            let creation = date(of: entry)
            if let message = item.message {
                switch message {
                case let .system(system):
                    let text = texts(system.content.blocks)
                    guard !text.isEmpty else { continue }
                    let row = makeRow(id: entry.id, conversationId: conversationId, role: .system, creation: creation)
                    row.document = text
                    rows.messages.append(row)
                case let .user(user):
                    let row = makeRow(id: entry.id, conversationId: conversationId, role: .user, creation: creation)
                    row.document = user.content.blocks.compactMap { block -> String? in
                        guard case let .text(text) = block, text.fd?.kind == nil else { return nil }
                        return text.text
                    }.joined()
                    var metadata: [String: Any] = [:]
                    if let timestamp = user.fd?.promptTimestamp { metadata[Key.promptTimestamp] = timestamp }
                    if user.fd?.attachmentHolder == true {
                        metadata[Key.attachmentHolder] = true
                        if let group = user.fd?.toolCallGroup { metadata[Key.toolCallGroup] = group }
                    }
                    row.metadata = encode(metadata)
                    let attachments = self.attachments(of: user.content.blocks, rowId: entry.id, creation: creation, data: attachmentData)
                    if !attachments.isEmpty { rows.attachments[entry.id] = attachments }
                    rows.messages.append(row)
                case let .assistant(reply):
                    calls = [:]
                    var index = 0
                    for case let .toolCall(call) in reply.content {
                        calls[call.id] = (call, index, reply.fd?.toolCallGroup)
                        index += 1
                    }
                    guard let row = assistantRow(reply, entry: entry, tree: tree, conversationId: conversationId, emptyMessage: emptyMessage) else { continue }
                    let attachments = self.attachments(of: reply.content, rowId: entry.id, creation: creation, data: attachmentData)
                    if !attachments.isEmpty { rows.attachments[entry.id] = attachments }
                    rows.messages.append(row)
                case let .toolResult(result):
                    let row = toolRow(result, entry: entry, call: calls[result.toolCallId], conversationId: conversationId)
                    let attachments = self.attachments(of: result.content, rowId: entry.id, creation: creation, data: attachmentData)
                    if !attachments.isEmpty { rows.attachments[entry.id] = attachments }
                    rows.messages.append(row)
                default:
                    continue
                }
            } else if let step = item.legacyStep {
                rows.messages.append(legacyStepRow(step, entry: entry, conversationId: conversationId))
            } else if case let .custom(customType, data) = entry.body, customType == ConversationFileFormat.CustomType.hint {
                let row = makeRow(id: entry.id, conversationId: conversationId, role: hintRole(data), creation: creation)
                row.document = data?["text"]?.stringValue ?? ""
                rows.messages.append(row)
            } else if entry.decodedCompaction != nil {
                let row = makeRow(id: entry.id, conversationId: conversationId, role: .compaction, creation: creation)
                row.document = compactionMessage
                rows.messages.append(row)
            }
        }
        return rows
    }

    /// The role of the row `rows(of:)` builds for `item`, nil when it builds none: the same rules, with no row built (no
    /// `Message`, metadata or versions). `FDConvStore.supplementRows(before:)` walks these (review of commit 19, Low 2).
    static func rowRole(of item: ConversationTree.DisplayItem) -> Message.Role? {
        if let message = item.message {
            switch message {
            case let .system(system): return texts(system.content.blocks).isEmpty ? nil : .system
            case .user: return .user
            case let .assistant(reply): return makesRow(reply) ? .assistant : nil
            case let .toolResult(result): return webSearch(of: result) == nil ? .toolHint : .webSearch
            default: return nil
            }
        }
        if let step = item.legacyStep { return legacyStepRole(step) }
        if case let .custom(customType, data) = item.entry.body, customType == ConversationFileFormat.CustomType.hint {
            return hintRole(data)
        }
        if item.entry.decodedCompaction != nil { return .compaction }
        return nil
    }

    /// Whether `blocks` carry any attachment block (image, audio, or document).
    public static func hasAttachments(_ blocks: [PIContentBlock]) -> Bool {
        blocks.contains { block in
            switch block {
            case let .image(image):
                image.fd != nil || !image.data.isEmpty
            case let .text(text):
                text.fd?.kind == "audio" || text.fd?.kind == "document"
            default:
                false
            }
        }
    }

    static func attachmentCount(_ blocks: [PIContentBlock]) -> Int {
        blocks.count { block in
            switch block {
            case let .image(image):
                image.fd != nil || !image.data.isEmpty
            case let .text(text):
                text.fd?.kind == "audio" || text.fd?.kind == "document"
            default:
                false
            }
        }
    }

    /// A reply makes a row when it has text, thinking, attachments, or a placeholder; one that only called tools makes none.
    static func makesRow(_ reply: PIAssistantMessage) -> Bool {
        !texts(reply.content).isEmpty || !thinkingText(reply.content).isEmpty || hasAttachments(reply.content) || reply.fd?.placeholder != nil
    }

    /// The search a tool's result shows (`details.fd.webSearch`): its row is a webSearch row, not a toolHint one.
    static func webSearch(of result: PIToolResultMessage) -> Message.WebSearchStatus? {
        result.details?["fd"]?["webSearch"].flatMap(LegacyConversationConverter.webSearchStatus)
    }

    /// A legacy step's row: webSearch for a search, toolHint otherwise.
    static func legacyStepRole(_ step: ConversationJSON) -> Message.Role {
        step["kind"]?.stringValue == "webSearch" ? .webSearch : .toolHint
    }

    /// A hint's row: a converted attachment's hint (`legacyAttachment`) is a userAttachmentHint row, any other a hint row.
    static func hintRole(_ data: ConversationJSON?) -> Message.Role {
        data?["kind"]?.stringValue == "legacyAttachment" ? .userAttachmentHint : .hint
    }

    /// An empty row in memory, never saved: the id, role and creation time given, its status ids fixed by its id so that
    /// building the same rows again gives equal rows.
    public static func makeRow(id: String, conversationId: String, role: Message.Role, creation: Date) -> Message {
        let row = Message(deviceId: Storage.deviceId)
        row.objectId = id
        row.conversationId = conversationId
        row.role = role
        row.creation = creation
        row.modified = creation
        row.toolStatus.id = stableUUID(id)
        row.webSearchStatus.id = stableUUID(id)
        return row
    }

    /// A copy of `row` with every stored field, that nothing changes once it is made. The message list builds its rows
    /// off the main thread; the 6.0 path hands it copies, so the rows it changes on the main thread (a reply streaming,
    /// its thinking time, a tool's status) are never read while they change.
    public static func snapshot(of row: Message) -> Message {
        let copy = Message(deviceId: row.deviceId)
        copy.objectId = row.objectId
        copy.conversationId = row.conversationId
        copy.creation = row.creation
        copy.role = row.role
        copy.thinkingDuration = row.thinkingDuration
        copy.reasoningContent = row.reasoningContent
        copy.isThinkingFold = row.isThinkingFold
        copy.document = row.document
        copy.webSearchStatus = row.webSearchStatus
        copy.toolStatus = row.toolStatus
        copy.removed = row.removed
        copy.modified = row.modified
        copy.metadata = row.metadata
        return copy
    }

    /// `snapshot` still shows `row` as it is now (every stored field the same), so it can be handed out again.
    public static func isSnapshot(_ snapshot: Message, of row: Message) -> Bool {
        snapshot == row && snapshot.toolStatus == row.toolStatus && snapshot.metadata == row.metadata
    }

    /// An attachment row in memory, never saved.
    public static func makeAttachment(
        id: String, messageId: String, type: String, name: String, previewImageData: Data, imageRepresentation: Data,
        representedDocument: String, storageSuffix: String, creation: Date,
        conversationFile: String? = nil, isTruncated: Bool = false, totalLines: Int? = nil,
        totalCharacters: Int? = nil, originalByteCount: Int64? = nil
    ) -> Attachment {
        let attachment = Attachment(deviceId: Storage.deviceId)
        attachment.objectId = id
        attachment.messageId = messageId
        attachment.type = type
        attachment.name = name
        attachment.previewImageData = previewImageData
        attachment.imageRepresentation = imageRepresentation
        attachment.representedDocument = representedDocument
        attachment.storageSuffix = storageSuffix
        attachment.creation = creation
        attachment.modified = creation
        attachment.conversationFile = conversationFile
        attachment.isTruncated = isTruncated
        attachment.totalLines = totalLines
        attachment.totalCharacters = totalCharacters
        attachment.originalByteCount = originalByteCount
        return attachment
    }

    // MARK: Rows

    static func assistantRow(_ reply: PIAssistantMessage, entry: ConversationEntry, tree: ConversationTree, conversationId: String, emptyMessage: String) -> Message? {
        guard makesRow(reply) else { return nil }
        let thinking = thinkingText(reply.content)
        let text = texts(reply.content)
        let hasFiles = hasAttachments(reply.content)
        let placeholder = reply.fd?.placeholder
        let row = makeRow(id: entry.id, conversationId: conversationId, role: .assistant, creation: date(of: entry))
        if let placeholder {
            row.document = placeholder
        } else if !thinking.isEmpty, text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !hasFiles {
            row.document = emptyMessage
        } else {
            row.document = text
        }
        row.reasoningContent = thinking
        row.thinkingDuration = Double(reply.fd?.thinkingMs ?? 0) / 1000
        row.isThinkingFold = reply.fd?.thinkingFolded ?? false
        var metadata: [String: Any] = [:]
        if let modelId = reply.fd?.modelId { metadata[Key.modelId] = modelId }
        if let group = reply.fd?.toolCallGroup { metadata[Key.toolCallGroup] = group }
        if let placeholder { metadata[Key.placeholderDocument] = placeholder }
        if reply.stopReason == "error", let code = reply.rawStopReason { metadata[Key.errorCode] = code }
        if let entryMs = ConversationTimestamp.milliseconds(of: entry.timestamp), reply.timestamp != entryMs {
            metadata[Key.versionCreatedAt] = Double(reply.timestamp)
        }
        let versions: [[String: Any]] = tree.versions(of: entry.id).reversed().compactMap { version in
            guard case let .message(.assistant(message)) = version.body else { return nil }
            var item: [String: Any] = [
                "id": version.id,
                "document": texts(message.content),
                "reasoningContent": thinkingText(message.content),
                "thinkingDuration": Double(message.fd?.thinkingMs ?? 0) / 1000,
                "createdAt": Double(message.timestamp),
            ]
            let imageCount = attachmentCount(message.content)
            if imageCount > 0 { item["imageCount"] = imageCount }
            return item
        }
        if !versions.isEmpty { metadata[Key.previousVersions] = versions }
        row.metadata = encode(metadata)
        return row
    }

    static func toolRow(_ result: PIToolResultMessage, entry: ConversationEntry, call: (block: PIToolCallContent, index: Int, group: String?)?, conversationId: String) -> Message {
        let details = result.details?["fd"]
        let output = texts(result.content)
        let search = webSearch(of: result)
        let row = makeRow(id: entry.id, conversationId: conversationId, role: search == nil ? .toolHint : .webSearch, creation: date(of: entry))
        var status = Message.ToolStatus(
            name: result.toolName,
            state: details?["state"]?.int64Value.map { Int($0) } ?? (result.isError ? 2 : 1),
            message: details?["displayText"]?.stringValue ?? output
        )
        status.id = row.toolStatus.id
        row.toolStatus = status
        if let search { row.webSearchStatus = search }
        var metadata: [String: Any] = [:]
        if let call {
            let args = call.block.fd?.argumentsText ?? call.block.arguments.canonicalString()
            metadata[Key.toolRequest] = ["id": call.block.id, "name": call.block.name, "args": args]
            if let group = call.group {
                metadata[Key.toolCallGroup] = group
                metadata[Key.toolCallIndex] = call.index
            }
            if let fields = call.block.fd?.extraFields, let value = foundationValue(fields) { metadata[Key.toolExtraFields] = value }
        }
        // A web search's sent text is rebuilt from its status: today's webSearch rows keep no `model_output`.
        if search == nil, output != status.message { metadata[Key.modelOutput] = output }
        row.metadata = encode(metadata)
        return row
    }

    static func legacyStepRow(_ step: ConversationJSON, entry: ConversationEntry, conversationId: String) -> Message {
        let row = makeRow(id: entry.id, conversationId: conversationId, role: legacyStepRole(step), creation: date(of: entry))
        var status = Message.ToolStatus(
            name: step["toolName"]?.stringValue ?? "",
            state: step["state"]?.int64Value.map { Int($0) } ?? 0,
            message: step["displayText"]?.stringValue ?? ""
        )
        status.id = step["toolStatusId"]?.stringValue.flatMap(UUID.init(uuidString:)) ?? row.toolStatus.id
        row.toolStatus = status
        if let search = step["webSearch"].flatMap(LegacyConversationConverter.webSearchStatus) { row.webSearchStatus = search }
        var metadata: [String: Any] = [:]
        if let output = step["modelOutput"]?.stringValue { metadata[Key.modelOutput] = output }
        if let group = step["toolCallGroup"]?.stringValue { metadata[Key.toolCallGroup] = group }
        row.metadata = encode(metadata)
        return row
    }

    /// The attachment blocks of a record (user, assistant, or toolResult), in block order.
    static func attachments(of blocks: [PIContentBlock], rowId: String, creation: Date, data: (String) -> Data?) -> [Attachment] {
        blocks.enumerated().compactMap { position, block -> Attachment? in
            let type: String
            let fd: BlockFD
            switch block {
            case let .image(image):
                if let blockFD = image.fd {
                    type = "image"
                    fd = blockFD
                } else if let inline = Data(base64Encoded: image.data, options: .ignoreUnknownCharacters), !inline.isEmpty {
                    return makeAttachment(
                        id: stableUUID("\(rowId).\(position)").uuidString, messageId: rowId, type: "image", name: "",
                        previewImageData: inline, imageRepresentation: inline, representedDocument: "", storageSuffix: "", creation: creation
                    )
                } else {
                    return nil
                }
            case let .text(text) where text.fd?.kind == "audio" || text.fd?.kind == "document":
                guard let blockFD = text.fd else { return nil }
                type = blockFD.kind == "audio" ? "audio" : "text"
                fd = blockFD
            default:
                return nil
            }
            let file = fd.file.flatMap(data) ?? Data()
            return makeAttachment(
                id: fd.id ?? "\(rowId).\(position)", messageId: rowId, type: type, name: fd.name ?? "",
                previewImageData: fd.preview.flatMap(data) ?? Data(),
                imageRepresentation: type == "text" ? Data() : file,
                representedDocument: type == "text" ? String(decoding: file, as: UTF8.self) : (fd.description ?? ""),
                storageSuffix: fd.storageSuffix ?? "", creation: creation,
                conversationFile: fd.conversationFile.flatMap { $0.isEmpty ? nil : $0 },
                isTruncated: fd.truncated ?? false,
                totalLines: fd.totalLines,
                totalCharacters: fd.totalCharacters,
                originalByteCount: fd.bytes
            )
        }
    }

    // MARK: Branch Switcher

    /// The branch switcher on the rows of the branch that ends at `leafId` (the active branch when nil), as today's
    /// "previous versions" button shows it: for every entry of the branch where the conversation forks
    /// (`ConversationTree.branchPoints`, and the roots when there are two or more), the reply row it goes on and the other
    /// branches there, newest first. The row is the last reply the branch shows for the turn that starts below the fork
    /// (up to the next message the user wrote; a branch that starts with the user's message is that message's turn), as
    /// today's versions go on the last reply of the turn. Each other branch is a version in `previous_versions`' shape:
    /// `id` is the leaf to select to open it, the rest is the reply it shows for the same turn (or, with none, the message
    /// its turn starts with), so a branch made by retrying or by writing a message again reads as today's version.
    ///
    /// Where only replies are at a fork, that is all: a turn with no reply row left has no switcher, and a branch with
    /// nothing to show for the turn is no version. Where a message of the user is on one of the branches (they wrote on two
    /// devices, one of them offline), each can be opened from the others: see `versionsRow` and `firstShown`.
    public static func branchVersions(of tree: ConversationTree, leafId: String? = nil, emptyMessage: String = "Empty message.") -> [String: [[String: Any]]] {
        var result: [String: [[String: Any]]] = [:]
        for fork in branchSwitches(of: tree, leafId: leafId, emptyMessage: emptyMessage) {
            result[fork.rowId, default: []] += fork.versions.map { version in
                var item: [String: Any] = ["id": version.leafId, "reasoningContent": "", "thinkingDuration": 0.0]
                switch version.shows {
                case let .reply(reply):
                    item["document"] = reply.row.document
                    item["reasoningContent"] = reply.row.reasoningContent
                    item["thinkingDuration"] = reply.row.thinkingDuration
                    item["createdAt"] = Double(reply.timestamp)
                    let imageCount = attachmentCount(reply.message.content)
                    if imageCount > 0 { item["imageCount"] = imageCount }
                case let .message(_, user):
                    item["document"] = texts(user.content.blocks)
                    item["createdAt"] = Double(user.timestamp)
                case let .note(entry, text):
                    item["document"] = text
                    item["createdAt"] = Double(ConversationTimestamp.milliseconds(of: entry.timestamp) ?? 0)
                }
                if fork.needsButton { item[Key.holdsMessages] = true }
                return item
            }
        }
        return result
    }

    /// Attachments for every previous version of `messageId` (keyed by version id — branch leaf id from
    /// `branchVersions`, or migrated `fd.versionOf` entry id): the images of its reply (the files of the message where
    /// that stands for it), then the files the model wrote for the user in its turn, which the chat shows below the reply.
    /// A file's `messageId` is the tool result that holds it.
    public static func versionAttachments(
        of tree: ConversationTree,
        forMessage messageId: String,
        leafId: String? = nil,
        emptyMessage: String = "Empty message.",
        attachmentData: (String) -> Data?
    ) -> [String: [Attachment]] {
        var result: [String: [Attachment]] = [:]
        for version in tree.versions(of: messageId) {
            guard case let .message(.assistant(message)) = version.body else { continue }
            let list = attachments(of: message.content, rowId: version.id, creation: date(of: version), data: attachmentData)
            if !list.isEmpty { result[version.id] = list }
        }
        for fork in branchSwitches(of: tree, leafId: leafId, emptyMessage: emptyMessage) where fork.rowId == messageId {
            for version in fork.versions {
                let shown: ConversationEntry
                var list: [Attachment] = []
                switch version.shows {
                case let .reply(reply):
                    shown = reply.entry
                    list = attachments(of: reply.message.content, rowId: shown.id, creation: date(of: shown), data: attachmentData)
                case let .message(entry, user):
                    shown = entry
                    list = attachments(of: user.content.blocks, rowId: shown.id, creation: date(of: shown), data: attachmentData)
                case let .note(entry, _):
                    shown = entry
                }
                for entry in turn(of: shown.id, on: tree.path(to: version.leafId)) where ConversationTree.isInContext(entry) {
                    guard case let .message(.toolResult(result)) = entry.body, holdsWrittenFile(result) else { continue }
                    list += attachments(of: result.content, rowId: entry.id, creation: date(of: entry), data: attachmentData)
                }
                if !list.isEmpty { result[version.leafId] = list }
            }
        }
        return result
    }

    typealias ReplyRow = (entry: ConversationEntry, message: PIAssistantMessage, row: Message, timestamp: Int64)

    /// A fork of the shown branch: the row its button goes with, and the other branches there, newest first.
    struct BranchSwitch {
        struct Version {
            enum Shows {
                case reply(ReplyRow)
                case message(ConversationEntry, PIUserMessage)
                /// Neither: a hint, or steps with no words.
                case note(ConversationEntry, String)
            }

            /// The leaf to select to open the branch.
            let leafId: String
            let shows: Shows
        }

        let rowId: String
        let versions: [Version]
        /// One of the branches here, the shown one included, has a message of the user (not only replies made by Retry), and
        /// the row is no answer, which has the button anyway: the list shows it where the turn ends.
        let needsButton: Bool
    }

    static func branchSwitches(of tree: ConversationTree, leafId: String?, emptyMessage: String) -> [BranchSwitch] {
        let path = tree.path(to: leafId ?? tree.activeLeafId)
        var forks: [(start: Int, branches: [ConversationTree.Branch])] = []
        let roots = tree.rootBranches()
        if roots.count >= 2, !path.isEmpty { forks.append((0, roots)) }
        for (index, entry) in path.enumerated().dropLast() {
            let branches = tree.branches(at: entry.id)
            if branches.count >= 2 { forks.append((index + 1, branches)) }
        }
        guard !forks.isEmpty else { return [] }
        var result: [BranchSwitch] = []
        let aboveMessages = entriesAboveMessages(in: tree)
        lazy var rows = shownRows(on: path, tree: tree)
        // The latest context edits of a branch are worked out once per branch, not once per entry asked about: a long
        // conversation with many forks would otherwise walk its whole path for every entry of every turn.
        let pathEdits = ConversationTree.latestEdits(path)
        // A branch's path is the active path up to its fork, then its own entries: only those are walked (from its
        // leaf up to the fork), and the edits of the shared part are carried along the forks in order.
        var sharedEdits: [String: ConversationEntry] = [:]
        var sharedEnd = 0
        for fork in forks {
            sharedEdits.merge(ConversationTree.latestEdits(Array(path[sharedEnd ..< fork.start]))) { $1 }
            sharedEnd = fork.start
            let child = path[fork.start].id
            guard fork.branches.contains(where: { $0.entryId == child }) else { continue }
            let holdsMessages = fork.branches.contains { aboveMessages.contains($0.entryId) }
            let target = turnReply(path[fork.start...], tree: tree, edits: pathEdits, emptyMessage: emptyMessage)
            guard let rowId = target?.row.objectId ?? (holdsMessages ? versionsRow(from: fork.start, rows: rows) : nil) else { continue }
            var opened: Set<String> = []
            func version(from entryId: String, to leafId: String) -> BranchSwitch.Version? {
                guard opened.insert(leafId).inserted, let segment = tree.segment(from: entryId, to: leafId) else { return nil }
                let edits = sharedEdits.merging(ConversationTree.latestEdits(segment)) { $1 }
                var shows: BranchSwitch.Version.Shows?
                // The branch's message: the user's message its turn starts with (edits carried to the branch and a system
                // record can come before it). A branch whose turn starts otherwise (a reply deleted, a hint) has none: a
                // message after that is the next turn's (review of commit 11, L-a).
                if let user = turnMessage(segment[...], tree: tree, edits: edits) {
                    shows = turnReply(segment[...], tree: tree, edits: edits, emptyMessage: emptyMessage, answersOnly: true).map { .reply($0) }
                        ?? .message(user.entry, user.message)
                } else {
                    shows = turnReply(segment[...], tree: tree, edits: edits, emptyMessage: emptyMessage).map { .reply($0) }
                }
                if shows == nil, holdsMessages { shows = firstShown(segment[...], tree: tree, edits: edits, emptyMessage: emptyMessage) }
                // A deleted message or reply can leave steps that make no row: nothing to go to.
                if case .note = shows, !shownRows(on: tree.path(to: leafId), tree: tree).contains(where: { $0.index >= fork.start }) { shows = nil }
                if let shows { return .init(leafId: leafId, shows: shows) }
                // It opens where nothing is shown (a version was opened there last, and its reply is deleted): the newest
                // branch beside that, with a message of the user, stands for it.
                for (entry, next) in zip(segment, segment.dropFirst()).reversed() {
                    for beside in tree.branches(at: entry.id).reversed() where beside.entryId != next.id && aboveMessages.contains(beside.entryId) {
                        if let version = version(from: entryId, to: beside.leafId) { return version }
                    }
                }
                return nil
            }
            let versions = fork.branches.filter { $0.entryId != child }.reversed().compactMap { version(from: $0.entryId, to: $0.leafId) }
            guard !versions.isEmpty else { continue }
            result.append(.init(rowId: rowId, versions: versions, needsButton: holdsMessages && target.map { isAnswer($0.message) } != true))
        }
        return result
    }

    /// The entries that are a message of the user, not deleted, or have one below them.
    static func entriesAboveMessages(in tree: ConversationTree) -> Set<String> {
        var result: Set<String> = []
        for entry in tree.entries where !entry.isErased && isUserMessage(entry) {
            var current: ConversationEntry? = entry
            while let node = current, result.insert(node.id).inserted { current = node.parentId.flatMap { tree.entry(id: $0) } }
        }
        return result
    }

    /// A row the list shows, by its record's place on the branch.
    typealias ShownRow = (index: Int, id: String, startsTurn: Bool, isReply: Bool)

    static func shownRows(on path: [ConversationEntry], tree: ConversationTree) -> [ShownRow] {
        let places = Dictionary(path.enumerated().map { ($1.id, $0) }) { first, _ in first }
        return tree.displayItems(leafId: path.last?.id).compactMap { item in
            guard let index = places[item.entry.id], let role = rowRole(of: item), role != .system else { return nil }
            return (index, item.entry.id, isUserMessage(item.entry), role == .assistant)
        }
    }

    /// The row the button goes with when the turn below a fork shows no reply (it was not answered, stopped before the
    /// first word, ended after its tools, or its reply was deleted). It is taken from the first turn that shows something
    /// below the fork (the last one above it when nothing does): its last reply, else the message it starts with.
    /// - Parameter start: where the shown branch goes on below the fork.
    static func versionsRow(from start: Int, rows: [ShownRow]) -> String? {
        guard let place = rows.firstIndex(where: { $0.index >= start }) ?? rows.indices.last else { return nil }
        let first = rows[...place].lastIndex(where: \.startsTurn) ?? rows.startIndex
        let end = rows[place...].dropFirst().firstIndex(where: \.startsTurn) ?? rows.endIndex
        return (rows[first ..< end].last(where: \.isReply) ?? rows[first]).id
    }

    /// What stands for a branch that shows nothing for the turn below its fork (the reply it starts with was deleted, or it
    /// was stopped before the first word): the first answer it shows, or the user's message when that has none; else what
    /// is left there. Nil when it shows nothing of its own (only a select): there is nothing to go to.
    static func firstShown(_ entries: ArraySlice<ConversationEntry>, tree: ConversationTree, edits: [String: ConversationEntry], emptyMessage: String) -> BranchSwitch.Version.Shows? {
        var rest: BranchSwitch.Version.Shows?
        for (index, entry) in zip(entries.indices, entries) where ConversationTree.isInContext(entry) && beginsTurn(entry) {
            let turn = entries[index...]
            if let reply = turnReply(turn, tree: tree, edits: edits, emptyMessage: emptyMessage, answersOnly: true) { return .reply(reply) }
            if let user = turnMessage(turn, tree: tree, edits: edits) { return .message(user.entry, user.message) }
            if rest == nil { rest = turnReply(turn, tree: tree, edits: edits, emptyMessage: emptyMessage).map { .reply($0) } }
            if rest == nil {
                var text = emptyMessage
                if case let .custom(ConversationFileFormat.CustomType.hint, data) = entry.body { text = data?["text"]?.stringValue ?? text }
                rest = .note(entry, text)
            }
        }
        return rest
    }

    /// The last reply row `entries` (a branch from a fork down) show for the turn below the fork: up to the next message
    /// the user wrote, the first message of the branch left out of that when it is the user's message itself. Records
    /// that are not a message of the user or a reply (edits carried to the branch, a system record) do not start the turn
    /// (review item 2 of commit 7: a branch made after a content edit starts with the edit). The turn starts at the first
    /// record that `beginsTurn` (a reply deleted, or a hint, too), and a message of the user after it, deleted or not, is
    /// the next turn (review of commit 11, L-a: a retry stopped, a message sent and answered below its stop hint, then the
    /// stopped reply deleted; the walk went past the deleted reply and the message, and the first turn's switcher went on
    /// the next turn's reply). Nil when the turn has no reply row left.
    /// - Parameters:
    ///   - edits: the latest context edits of the branch (`ConversationTree.latestEdits` of its path).
    ///   - answersOnly: leaves out the replies that say nothing (`isAnswer`).
    static func turnReply(_ entries: ArraySlice<ConversationEntry>, tree: ConversationTree, edits: [String: ConversationEntry], emptyMessage: String, answersOnly: Bool = false) -> ReplyRow? {
        var found: ReplyRow?
        var started = false
        for entry in entries {
            guard ConversationTree.isInContext(entry), let shown = tree.shownMessage(of: entry.id, edits: edits) else {
                if started, isUserMessage(entry) { return found }
                if beginsTurn(entry) { started = true }
                continue
            }
            switch shown["role"]?.stringValue {
            case "user":
                let holder = shown["fd"]?["attachmentHolder"] == .bool(true)
                if started, !holder { return found }
                started = true
            case "assistant":
                started = true
                guard let reply = try? ConversationJSONCoding.decode(PIAssistantMessage.self, from: shown), !answersOnly || isAnswer(reply),
                      let row = assistantRow(reply, entry: entry, tree: tree, conversationId: "", emptyMessage: emptyMessage)
                else { continue }
                found = (entry, reply, row, reply.timestamp)
            default:
                if beginsTurn(entry) { started = true }
            }
        }
        return found
    }

    /// The message of the user a branch from a fork down starts its turn with (`turnReply`'s turn): the first record that
    /// `beginsTurn`, when it is a message of the user it shows. Nil when the turn starts otherwise (a reply, deleted or
    /// not, or a hint): a message after that is the next turn's.
    static func turnMessage(_ entries: ArraySlice<ConversationEntry>, tree: ConversationTree, edits: [String: ConversationEntry]) -> (entry: ConversationEntry, message: PIUserMessage)? {
        guard let first = entries.first(where: beginsTurn), ConversationTree.isInContext(first),
              let shown = tree.shownMessage(of: first.id, edits: edits), shown["role"]?.stringValue == "user"
        else { return nil }
        return (try? ConversationJSONCoding.decode(PIUserMessage.self, from: shown)).map { (first, $0) }
    }

    /// Whether a reply says something: text or files, not only thinking, and not the text of an error.
    static func isAnswer(_ reply: PIAssistantMessage) -> Bool {
        guard !hasAttachments(reply.content) else { return true }
        let text = texts(reply.content)
        return LegacyConversationConverter.nilIfEmpty(text) != nil && reply.fd?.placeholder == nil && LegacyConversationConverter.errorDescription(in: text) == nil
    }

    /// Whether a record starts the turn below a fork when it is the first of its branch to: a message of the user, a reply
    /// or a tool's result (erased ones too: a reply deleted was the turn's), a hint, or a legacy step. Edits carried to
    /// the branch, selects, system records and side entries do not.
    static func beginsTurn(_ entry: ConversationEntry) -> Bool {
        switch entry.body {
        case let .message(message):
            switch message {
            case .user, .assistant, .toolResult: return true
            case let .unknown(raw): return ["user", "assistant", "toolResult"].contains(raw["role"]?.stringValue ?? "")
            default: return false
            }
        case let .custom(customType, _):
            return customType == ConversationFileFormat.CustomType.hint || customType == ConversationFileFormat.CustomType.legacyStep
        default:
            return false
        }
    }

    /// A message of the user (a holder of a tool's files left out), erased ones too.
    static func isUserMessage(_ entry: ConversationEntry) -> Bool {
        switch entry.body {
        case let .message(.user(user)): user.fd?.attachmentHolder != true
        case let .message(.unknown(raw)): raw["role"]?.stringValue == "user"
        default: false
        }
    }

    /// The records of the turn `entryId` is in: on `path`, from the message of the user above it (or that message itself)
    /// up to the next one.
    static func turn(of entryId: String, on path: [ConversationEntry]) -> ArraySlice<ConversationEntry> {
        guard let index = path.firstIndex(where: { $0.id == entryId }) else { return [] }
        let start = path[...index].lastIndex(where: isUserMessage) ?? path.startIndex
        return path[start ..< (path[index...].dropFirst().firstIndex(where: isUserMessage) ?? path.endIndex)]
    }

    /// Whether a tool's result holds a file the model wrote for the user.
    static func holdsWrittenFile(_ result: PIToolResultMessage) -> Bool {
        result.content.contains { if case let .text(text) = $0 { text.fd?.kind == "document" } else { false } }
    }

    // MARK: Helpers

    static func date(of entry: ConversationEntry) -> Date {
        let ms = ConversationTimestamp.milliseconds(of: entry.timestamp) ?? 0
        return Date(timeIntervalSince1970: Double(ms) / 1000)
    }

    /// The text blocks joined, attachment and context blocks (`fd.kind`) left out.
    static func texts(_ blocks: [PIContentBlock]) -> String {
        blocks.compactMap { block -> String? in
            guard case let .text(text) = block, text.fd?.kind == nil else { return nil }
            return text.text
        }.joined()
    }

    static func thinkingText(_ blocks: [PIContentBlock]) -> String {
        blocks.compactMap { block -> String? in
            guard case let .thinking(thinking) = block else { return nil }
            return thinking.thinking
        }.joined()
    }

    static func encode(_ metadata: [String: Any]) -> Data? {
        guard !metadata.isEmpty else { return nil }
        return try? JSONSerialization.data(withJSONObject: metadata, options: [.sortedKeys, .fragmentsAllowed])
    }

    static func foundationValue(_ json: ConversationJSON) -> Any? {
        try? JSONSerialization.jsonObject(with: json.canonicalData(), options: [.fragmentsAllowed])
    }

    /// The id itself when it is a UUID, otherwise a UUID made from its hash.
    static func stableUUID(_ id: String) -> UUID {
        if let uuid = UUID(uuidString: id) { return uuid }
        let hex = Array(ConversationAttachmentFile.sha256Hex(Data(id.utf8)).prefix(32))
        let text = [0 ..< 8, 8 ..< 12, 12 ..< 16, 16 ..< 20, 20 ..< 32].map { String(hex[$0]) }.joined(separator: "-")
        return UUID(uuidString: text) ?? UUID()
    }
}
