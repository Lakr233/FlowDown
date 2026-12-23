import Foundation

/// The records of a conversation that are shown but not in its file, as their write failed, in their order. Every later
/// write of records puts these into the file first (`write(to:)`), so none gets there before the record it hangs under.
///
/// The reply draft stays while there are any: it may be all the disk has of a reply. The last finished reply among them is
/// kept in it (`keepReply`), for the next open to write (`FDConvStore.recoverReplyDraft`). There is one draft file per
/// conversation, so a reply still being received, or stopped, does not replace a finished one there. What the model says
/// as it calls a tool is no finished reply: the answer comes after it.
///
/// Changed on the conversation's queue only, read on any thread.
final class UnwrittenRecords: @unchecked Sendable {
    private let lock = NSLock()
    private let conversationId: String
    private let draftURL: URL
    private var pending: [ConversationLine] = []
    private var lastError: Error?
    private var toldOfError = false
    /// The draft on disk: its reply, and the interrupted record it stands in for, or the one before that.
    private var draftReply: String?
    private var draftInterrupted: String?
    private var draftPreviousInterrupted: String?
    /// The reply of `pending` the draft on disk holds.
    private var keptReply: String?
    /// The draft was to be removed while records were missing in the file.
    private var owesDraftRemoval = false

    init(conversationId: String, draftURL: URL) {
        self.conversationId = conversationId
        self.draftURL = draftURL
    }

    var lines: [ConversationLine] { lock.withLock { pending } }
    var isEmpty: Bool { lock.withLock { pending.isEmpty } }

    /// Why something the person would miss (a message, a tool's result, an edit) is not in the file; nil when nothing is.
    var error: Error? { lock.withLock { errorToTell } }

    private var errorToTell: Error? {
        pending.contains { line in
            guard !line.isErased, let entry = try? line.entry() else { return false }
            return switch entry.body {
            case .message(.system): false
            case .message, .contextEdit: true
            default: false
            }
        } ? lastError : nil
    }

    /// Whether `error` came or went since this was asked last.
    func takeErrorChange() -> Bool {
        lock.withLock {
            let hasError = errorToTell != nil
            defer { toldOfError = hasError }
            return hasError != toldOfError
        }
    }

    // MARK: Records

    func add(_ lines: some Sequence<ConversationLine>, error: Error) {
        lock.withLock {
            pending += lines
            if !pending.isEmpty { lastError = error }
        }
    }

    /// Puts them at the end of the jsonl; stops at the first the file refuses, those before it are done.
    func write(to jsonl: URL, filePresenter: (any NSFilePresenter)?) throws {
        while let line = lock.withLock({ pending.first }) {
            try DataAreaFiles.append(line, to: jsonl, filePresenter: filePresenter)
            lock.withLock { _ = pending.removeFirst() }
        }
        guard lock.withLock({ owesDraftRemoval }) else { return }
        try? removeDraft()
    }

    /// Erases records that are nowhere but here. They stay, empty, as an erased record does in the file: others may hang
    /// under them. False, changing nothing, when one of `ids` is not here. With `keepingDraft`, what replaces them is
    /// written next, and the draft stays until it is.
    func erase(_ ids: Set<String>, rev: Int64, dropToolCalls: Set<String>, keepingDraft: Bool) -> Bool {
        let erased: Bool = lock.withLock {
            guard ids.isSubset(of: pending.compactMap(\.id)) else { return false }
            pending = pending.map { line in
                guard let id = line.id, ids.contains(id) else { return line }
                return ConversationErasure.erasedLine(line, rev: rev, keepToolCalls: !dropToolCalls.contains(id))
            }
            return true
        }
        guard erased, !keepingDraft, lock.withLock({ draftReply.map(ids.contains) ?? false }) else { return erased }
        try? removeDraft()
        keepReply()
        return true
    }

    /// The closest record at or above `id` that is in the file.
    func parentInFile(_ id: String?) -> String? {
        lock.withLock {
            var current = id
            while let id = current, let line = pending.first(where: { $0.id == id }) { current = line.parentId }
            return current
        }
    }

    // MARK: The Reply Draft

    /// Keeps the last finished reply here in the draft, or the last stopped one when none finished, or else the last step
    /// that calls a tool, under the closest record that is in the file. An error is no reply. The draft there stays when it
    /// holds that reply already (written as the app went to the background, still being received), unless `always`, when it
    /// is of the answer being received after a tool step, and when this one cannot be written.
    func keepReply(always: Bool = false) {
        let (lines, kept, drafted, interrupted, previousInterrupted, isReceiving) = lock.withLock {
            (pending, keptReply, draftReply, draftInterrupted, draftPreviousInterrupted, draftReply != nil && keptReply == nil && !owesDraftRemoval)
        }
        let replies = lines.reversed().compactMap { line -> (entry: ConversationEntry, reply: PIAssistantMessage)? in
            guard !line.isErased, let entry = try? line.entry(), case let .message(.assistant(reply)) = entry.body,
                  reply.stopReason != "error", FDConvStore.hasReceived(reply)
            else { return nil }
            return (entry, reply)
        }
        let answers = replies.filter { !Self.isToolStep($0.reply) }
        guard let (entry, reply) = answers.first(where: { $0.reply.stopReason != FDConvStore.interruptedStopReason }) ?? answers.first ?? replies.first,
              entry.id != kept, always || entry.id != interrupted
        else { return }
        // The draft of this same reply names its half that is in the file.
        let isDrafted = entry.id == drafted
        guard isDrafted || !isReceiving || !Self.isToolStep(reply) else { return }
        let draft = FDConvStore.ReplyDraft(
            parentId: parentInFile(entry.parentId), id: entry.id, interruptedId: isDrafted ? interrupted : nil,
            previousInterruptedId: isDrafted ? previousInterrupted : nil, reply: reply, launchId: FDConvStore.orphanedLaunchId,
        )
        do {
            try write(draft)
            lock.withLock { keptReply = entry.id }
            Logger.database.infoFile("[KWWK] kept reply \(entry.id) of conversation \(conversationId) on this device, it is not in its file")
        } catch {
            Logger.database.errorFile("[KWWK] cannot keep reply \(entry.id) of conversation \(conversationId), which is not in its file: \(error)")
        }
    }

    /// A reply that calls tools: the answer comes after it. Its stop reason does not say so for every server, some end it
    /// with "stop".
    private static func isToolStep(_ reply: PIAssistantMessage) -> Bool {
        reply.content.contains { if case .toolCall = $0 { true } else { false } }
    }

    /// Writes the draft of a reply being received, unless the draft there holds one that is nowhere else, whole or, when that
    /// could not be written, as last kept while it was received. A tool step gives way to the answer after it.
    func writeDraft(_ draft: FDConvStore.ReplyDraft) throws {
        let isTaken = lock.withLock {
            draftReply.map { drafted in
                pending.contains { line in
                    guard line.id == drafted, !line.isErased, case let .message(.assistant(reply))? = try? line.entry().body else { return false }
                    return !Self.isToolStep(reply)
                }
            } ?? false
        }
        guard !isTaken else { return }
        var draft = draft
        draft.parentId = parentInFile(draft.parentId)
        try write(draft)
        lock.withLock { keptReply = nil }
    }

    /// Removes the draft, once nothing is missing in the file.
    func removeDraftWhenWritten() throws {
        let waits: Bool = lock.withLock {
            owesDraftRemoval = !pending.isEmpty
            return owesDraftRemoval
        }
        if !waits { try removeDraft() }
    }

    private func write(_ draft: FDConvStore.ReplyDraft) throws {
        try FileManager.default.createDirectory(at: draftURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try LocalStateFiles.encoded(draft).write(to: draftURL, options: .atomic)
        lock.withLock {
            draftReply = draft.id
            draftInterrupted = draft.interruptedId
            draftPreviousInterrupted = draft.previousInterruptedId
            owesDraftRemoval = false
        }
    }

    private func removeDraft() throws {
        lock.withLock {
            (draftReply, draftInterrupted, draftPreviousInterrupted, keptReply) = (nil, nil, nil, nil)
            owesDraftRemoval = false
        }
        guard FileManager.default.fileExists(atPath: draftURL.path) else { return }
        try FileManager.default.removeItem(at: draftURL)
    }
}
