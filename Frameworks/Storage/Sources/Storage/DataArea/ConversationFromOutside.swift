import Foundation

/// A conversation's file from outside, and which conversation here it goes into (`FilesConversationChange.importPackage`). It may
/// be someone else's copy of one that is here, which went on there.
///
/// One rule decides: it is merged when the conversation here then still shows every message it showed, with the same words and in
/// the same order, and also what is new in what the copy shows. Otherwise it becomes a conversation of its own, and the one here is not
/// touched. The same file, and a later one of the same person, goes on in that one.
struct ConversationFromOutside {
    /// As the file says it, under the ids it has there.
    let contents: ConversationFileContents
    private let ownId: String
    /// The conversation here it is to go into.
    private(set) var id: String
    /// That one was made from a copy: what the copy does not have in it is the person's own.
    private var isFromCopy = false
    /// The conversation with the id in the file is here, or may still come from iCloud, and stays as it is.
    private(set) var leavesOwn = false
    /// What was deleted in the conversations here it did not fit into. It is deleted in the new one too; the lines stay, as others
    /// hang below them.
    private var deleted: [String: ConversationLine] = [:]

    init(contents: ConversationFileContents, id: String) {
        self.contents = contents
        ownId = id
        self.id = id
    }

    private func entryId(_ original: String) -> String {
        id == ownId ? original : FilesConversationChange.entryId(original, in: id)
    }

    /// What it says as the conversation `id`. A line that is in `here` already is not deleted there after the fact.
    func contents(besides here: ConversationFileContents?) throws -> ConversationFileContents {
        var contents = contents
        if !deleted.isEmpty {
            let known = Set(here?.lines.compactMap(\.id) ?? [])
            let gone = deleted.filter { !known.contains(entryId($0.key)) }
            contents.lines = contents.lines.map { line in line.id.flatMap { gone[$0] } ?? line }
            // Earlier versions of what is deleted go too.
            contents = try ConversationMerge.merge(contents: [Self.withoutEdits(of: Set(gone.keys), contents)]).contents
        }
        return id == ownId ? contents : FilesConversationChange.rewriteConversationContents(contents, newConversationId: id)
    }

    /// An edit of a deleted message would bring words of it back. It stays, erased: other lines may hang below it.
    private static func withoutEdits(of deleted: Set<String>, _ contents: ConversationFileContents) -> ConversationFileContents {
        var contents = contents
        contents.lines = contents.lines.map { line in
            let isEdit = line.type == ConversationFileFormat.EntryType.contextEdit && line.json["targetId"]?.stringValue.map(deleted.contains) == true
            return isEdit ? ConversationErasure.erasedLine(line) : line
        }
        return contents
    }

    // MARK: Going On Elsewhere

    /// The conversation `id` was deleted: it comes back as a new one.
    mutating func comeBack(deletedAtMs: Int64) {
        id = FilesConversationChange.restoredConversationId(oldId: id, deletedAtMs: deletedAtMs)
    }

    /// `id` stays as it is, unless it `isDeleted`.
    mutating func goOn(in other: String, isDeleted: Bool = false) {
        if id == ownId, !isDeleted { leavesOwn = true }
        id = other
        isFromCopy = true
    }

    /// The id of the conversation of its own for a copy that did not fit into `id`, made from the first line that was new then. A
    /// later copy still has that line, but maybe others before it.
    private func otherId(from lineId: String) -> String {
        FilesConversationChange.deterministicUUID(seed: "copy:\(id):\(lineId.lowercased())")
    }

    /// The conversation that was made when an earlier copy, or this one, did not fit into `id`: one that is there, or else a deleted one.
    func knownOther(isThere: (String) -> Bool, isDeleted: (String) -> Bool) -> String? {
        var deleted: String?
        for line in contents.lines {
            guard let other = line.id.map(otherId(from:)) else { continue }
            if isThere(other) { return other }
            if deleted == nil, isDeleted(other) { deleted = other }
        }
        return deleted
    }

    // MARK: The Rule

    enum Step {
        /// This is what goes into the conversation here.
        case merge(ConversationFileContents)
        /// Nothing in it is new: the conversation here stays as it is.
        case nothingNew
        /// It goes on in another one, `id`.
        case goOn
    }

    /// `known`: `knownOther`.
    mutating func step(into here: ConversationFileContents, known: String?) throws -> Step {
        let hereIds = Set(here.lines.compactMap(\.id))
        let firstNew = contents.lines.lazy.compactMap(\.id).first { !hereIds.contains(entryId($0)) }
        if firstNew == nil || known == nil {
            // A merge compares the ids as they are written.
            let copy = try FilesConversationChange.withId(here.header?.id ?? id, contents(besides: here))
            let theirs = Self.withoutEdits(of: Set(here.lines.filter(\.isErased).compactMap(\.id)), withoutDescription(copy, of: here))
            if isFromCopy, Self.hasNothingOfItsOwn(here, besides: theirs) { return .merge(theirs) }
            let new = Self.withoutLosses(theirs, to: here)
            if try Self.showsBoth(here, theirs, merged: ConversationMerge.merge(contents: [here, new]).contents) { return .merge(new) }
        }
        guard let firstNew else { return .nothingNew }

        let mine = Dictionary(here.lines.compactMap { line in line.id.map { ($0, line) } }) { $1 }
        for line in contents.lines {
            guard let lineId = line.id, let mine = mine[entryId(lineId)] else { continue }
            deleted[lineId] = nil
            guard mine.isErasedDirectly, !line.isErased, var fields = mine.json.objectValue else { continue }
            fields["id"] = .string(lineId)
            fields["parentId"] = line.json["parentId"]
            deleted[lineId] = ConversationLine(json: .object(fields))
        }
        goOn(in: known ?? otherId(from: firstNew))
        return .goOn
    }

    /// `copy` without the new title, icon, favourite, auto-rename and model that `here` does not take from it. The person's own
    /// conversation takes only a title or an icon, and only when it has none. One made from a copy follows it, until the person chose
    /// something else here. One with the id of the file counts as the person's own: nothing in it says that it came from a file.
    private func withoutDescription(_ copy: ConversationFileContents, of here: ConversationFileContents) -> ConversationFileContents {
        typealias T = ConversationFileFormat.EntryType
        func isDescription(_ line: ConversationLine, _ type: String) -> Bool {
            line.type == type && (type == T.sessionInfo || line.json["customType"]?.stringValue == ConversationFileFormat.CustomType.meta)
        }
        let copyIds = Set(copy.lines.compactMap(\.id)), hereIds = Set(here.lines.compactMap(\.id))
        let isOwn = id == ownId, mine = ConversationInfo(contents: here)
        let types = [T.sessionInfo, T.custom].filter { type in
            if isOwn { return type != T.sessionInfo || mine.title != nil }
            return here.lines.contains { isDescription($0, type) && $0.id.map(copyIds.contains) == false }
        }
        /// The line with nothing but its icon.
        func icon(of line: ConversationLine) -> ConversationLine? {
            guard isOwn, mine.icon == nil, var fields = line.json.objectValue,
                  let data = fields["data"]?.objectValue?.filter({ [ConversationInfo.Key.icon, ConversationInfo.Key.iconEmoji].contains($0.key) }), !data.isEmpty
            else { return nil }
            fields["data"] = .object(data)
            return ConversationLine(json: .object(fields))
        }
        var parents: [String: ConversationJSON] = [:]
        var result = copy
        result.lines = copy.lines.compactMap { line in
            guard let id = line.id, !hereIds.contains(id), types.contains(where: { isDescription(line, $0) }) else { return line }
            if let icon = icon(of: line) { return icon }
            parents[id] = line.json["parentId"] ?? .null
            return nil
        }
        // What another app wrote may hang below them.
        result.lines = result.lines.map { line in
            guard var parent = line.parentId, parents[parent] != nil, var fields = line.json.objectValue else { return line }
            var seen: Set<String> = []
            while let next = parents[parent], seen.insert(parent).inserted {
                fields["parentId"] = next
                guard let id = next.stringValue else { break }
                parent = id
            }
            return ConversationLine(json: .object(fields))
        }
        return result
    }

    /// Whether every message and every edit in `here`, which was made from an earlier copy, is in this one too.
    private static func hasNothingOfItsOwn(_ here: ConversationFileContents, besides theirs: ConversationFileContents) -> Bool {
        typealias T = ConversationFileFormat.EntryType
        let ids = Set(theirs.lines.compactMap(\.id))
        return here.lines.allSatisfy { line in
            line.isErased || ![T.message, T.contextEdit].contains(line.type) || line.id.map(ids.contains) == true
        }
    }

    private struct Shown {
        let id: String
        /// What the message says, without its calls: a call shows once its result is there.
        let content: ConversationJSON
        let isStopped: Bool
        /// The edit it has these words from.
        let editId: String?

        private var text: String {
            content.arrayValue?.compactMap { $0["text"]?.stringValue ?? $0["thinking"]?.stringValue }.joined() ?? content.stringValue ?? ""
        }

        /// A stopped reply may go on.
        func says(_ earlier: Shown) -> Bool {
            id == earlier.id && (content == earlier.content || earlier.isStopped && text.hasPrefix(earlier.text))
        }
    }

    private static func shown(_ contents: ConversationFileContents) -> [Shown] {
        let tree = ConversationTree(contents: contents)
        let path = tree.path(to: tree.activeLeafId), edits = ConversationTree.latestEdits(path)
        return tree.shownEntries(on: path).compactMap { entry, message in
            guard let message else { return nil }
            let content = message["content"] ?? .null
            return Shown(
                id: entry.id, content: content.arrayValue.map { .array($0.filter { $0["type"]?.stringValue != "toolCall" }) } ?? content,
                isStopped: message["stopReason"]?.stringValue == FDConvStore.interruptedStopReason, editId: edits[entry.id]?.id,
            )
        }
    }

    /// Whether `merged` shows what `here` shows, and every message and every edit `theirs` shows that `here` does not have.
    private static func showsBoth(_ here: ConversationFileContents, _ theirs: ConversationFileContents, merged: ConversationFileContents) -> Bool {
        let after = shown(merged)
        var rest = after[...]
        for message in shown(here) {
            guard let place = rest.firstIndex(where: { $0.id == message.id }), rest[place].says(message) else { return false }
            rest = rest[(place + 1)...]
        }
        let known = Set(here.lines.compactMap(\.id)), deleted = Set(here.lines.filter(\.isErased).compactMap(\.id))
        let contents = Dictionary(after.map { ($0.id, $0.content) }) { $1 }
        return shown(theirs).allSatisfy { message in
            let isNew = !known.contains(message.id) || message.editId.map(known.contains) == false
            return !isNew || deleted.contains(message.id) || contents[message.id] == message.content
        }
    }

    /// `contents` without what would take something away from `here`. Between two devices a delete always wins, and the newer of
    /// two lines does, but a file from outside may be someone else's: what a line says here, it goes on saying. Only a stopped
    /// reply gets its rest, when no call it made is missing there.
    private static func withoutLosses(_ contents: ConversationFileContents, to here: ConversationFileContents) -> ConversationFileContents {
        let kept = Dictionary(here.lines.filter { !$0.isErased }.compactMap { line in line.id.map { ($0, line) } }) { $1 }
        func calls(_ message: ConversationJSON?) -> Set<String> {
            Set((message?["content"]?.arrayValue ?? []).filter { $0["type"]?.stringValue == "toolCall" }.compactMap { $0["id"]?.stringValue })
        }
        /// Without its place, which the other device may know better (`fd.pts`).
        func said(_ line: ConversationLine) -> [String: ConversationJSON]? {
            line.json.objectValue?.filter { $0.key != "parentId" && $0.key != "fd" }
        }
        var contents = contents
        contents.lines = contents.lines.compactMap { line in
            if let mine = line.id.flatMap({ kept[$0] }) {
                guard !line.isErased else { return nil }
                let isStopped = mine.json["message"]?["stopReason"]?.stringValue == FDConvStore.interruptedStopReason
                return said(line) == said(mine) || isStopped && calls(line.json["message"]).isSuperset(of: calls(mine.json["message"])) ? line : nil
            }
            // An edit that hides a message, or takes a call out of it. It stays, erased: other lines may hang below it.
            guard line.type == ConversationFileFormat.EntryType.contextEdit, let edited = line.json["targetId"]?.stringValue.flatMap({ kept[$0] }),
                  line.json["replacement"]?.objectValue == nil || !calls(line.json["replacement"]).isSuperset(of: calls(edited.json["message"]))
            else { return line }
            return ConversationErasure.erasedLine(line)
        }
        return contents
    }
}
