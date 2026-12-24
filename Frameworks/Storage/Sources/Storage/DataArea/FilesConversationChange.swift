import CryptoKit
import Foundation

/// A change from Files cannot be made as it is.
public enum FilesChangeError: Error, Equatable, Sendable {
    case invalidDocument(String)
    /// The model file holds a key in plain text.
    case plaintextSecrets
    /// The model file here still holds a key that cannot be taken out, or is damaged and may hold one, and would lose it.
    case modelKeepsKey
    case modelDamaged
}

/// The changes to a conversation that Files can make. The extension makes them on local data and on the copy, the app on
/// the archive. Each works on the URL it gets, inside whatever coordination the caller holds, and changes nothing the
/// second time.
public enum FilesConversationChange {
    /// What a package from Files says. Throws when its lines are not whole.
    public static func contents(ofPackage package: URL) throws -> (data: Data, contents: ConversationFileContents, id: String) {
        let url = ConversationPackage.jsonlURL(package: package)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw FilesChangeError.invalidDocument("the .fdconv package has no conversation.jsonl")
        }
        let data = try Data(contentsOf: url)
        let contents = ConversationFileContents.parse(data)
        guard let id = contents.header?.id?.lowercased(), !id.isEmpty, contents.skippedLineNumbers.isEmpty else {
            throw FilesChangeError.invalidDocument("conversation.jsonl is damaged or has no header")
        }
        return (data, contents, id)
    }

    /// `contents(ofPackage:)` of a package from outside. A link in it would take in another file the app can read.
    static func contents(ofPackageFromOutside package: URL) throws -> (data: Data, contents: ConversationFileContents, id: String) {
        let manager = FileManager.default
        let paths = (manager.enumerator(atPath: package.path)?.compactMap { $0 as? String } ?? []).map { package.appendingPathComponent($0).path }
        for path in [package.path] + paths {
            let type = try manager.attributesOfItem(atPath: path)[.type] as? FileAttributeType
            guard type == .typeDirectory || type == .typeRegular else {
                throw FilesChangeError.invalidDocument("the .fdconv package holds something that is neither a file nor a folder")
            }
        }
        return try contents(ofPackage: package)
    }

    /// Merges an edited package into `package`: all records of both, and the attachments `package` does not have. One that
    /// the edited package lacks stays: it may only not have been downloaded when Files got its copy. `newId`: the id the
    /// conversation came back under (`importPackage`) after this was edited.
    @discardableResult
    public static func merge(_ edited: URL, as newId: String? = nil, into package: URL) throws -> ConversationMerge.Result {
        var (editedData, editedContents, editedId) = try contents(ofPackageFromOutside: edited)
        if let newId = newId?.lowercased(), newId != editedId {
            editedContents = rewriteConversationContents(editedContents, newConversationId: newId)
            (editedData, editedId) = (editedContents.serialized(), newId)
        }
        let manager = FileManager.default
        let url = ConversationPackage.jsonlURL(package: package)
        let current = manager.fileExists(atPath: url.path) ? try Data(contentsOf: url) : nil
        if let current, let id = ConversationFileContents.parse(current).header?.id?.lowercased(), id != editedId {
            throw ConversationMerge.MergeError.headerMismatch([id, editedId].sorted())
        }
        let files = [current, editedData].compactMap(\.self)
        let merged = try ConversationMerge.merge(files)

        let source = edited.appendingPathComponent(ConversationFileFormat.attachmentsDirectoryName, isDirectory: true)
        let target = package.appendingPathComponent(ConversationFileFormat.attachmentsDirectoryName, isDirectory: true)
        try manager.createDirectory(at: package, withIntermediateDirectories: true)
        let expired = AttachmentCleanup.expired(merging: files, in: package)
        let names = ((try? manager.contentsOfDirectory(atPath: source.path)) ?? []).filter { !$0.hasPrefix(".") && !expired.contains($0) }
        if !names.isEmpty { try manager.createDirectory(at: target, withIntermediateDirectories: true) }
        for name in names {
            let destination = target.appendingPathComponent(name, isDirectory: false)
            guard DataAreaItems.status(of: destination) == .missing else { continue }
            // Under a name that is not an item's until it is whole.
            let temporary = target.appendingPathComponent(".\(UUID().uuidString)", isDirectory: false)
            defer { try? manager.removeItem(at: temporary) }
            try manager.copyItem(at: source.appendingPathComponent(name, isDirectory: false), to: temporary)
            try manager.moveItem(at: temporary, to: destination)
        }
        if merged.data != current { try DataAreaFiles.replaceItem(at: url, with: merged.data) }
        return merged
    }

    public struct Rename: Sendable {
        public var conversationId: String
        public var creationMs: Int64?
        /// Nil when the record was there already, or a title set after `atMs` stays.
        public var title: String?
    }

    /// Appends the title `title`, set at `atMs`, to a conversation's file. As after a rename in FlowDown, no title is made
    /// for it by itself any more.
    public static func rename(_ url: URL, to title: String, atMs: Int64, entryId: String) throws -> Rename {
        let parsed = ConversationFileContents.parse(try Data(contentsOf: url))
        guard let id = parsed.header?.id?.lowercased(), !id.isEmpty else {
            throw FilesChangeError.invalidDocument("the conversation has no header")
        }
        var result = Rename(conversationId: id, creationMs: parsed.header?.timestampMilliseconds)
        guard !parsed.lines.contains(where: { $0.id == entryId }), !hasTitle(after: atMs, in: parsed) else { return result }
        // The time of the rename itself, so a title another device sets later wins however late this is written. Records
        // are ordered by time with parents first, which a child older than its parent does not disturb.
        let leaf = ConversationTree(contents: parsed).activeLeafId, timestamp = ConversationTimestamp.string(milliseconds: atMs)
        let keepId = deterministicUUID(seed: "files-rename-keep:\(entryId)")
        // First: the title's record says that all of it is done.
        if ConversationInfo(contents: parsed).autoRename != false, !parsed.lines.contains(where: { $0.id == keepId }),
           let body = ConversationInfo(autoRename: false).records(parentId: leaf).first?.body
        {
            try ConversationFileWriter.append(ConversationEntry(id: keepId, parentId: leaf, timestamp: timestamp, body: body), toFileAt: url)
        }
        try ConversationFileWriter.append(ConversationEntry(id: entryId, parentId: leaf, timestamp: timestamp, body: .sessionInfo(name: title)), toFileAt: url)
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        try handle.synchronize()
        result.title = title
        return result
    }

    /// The time of a change made at `nowMs` by someone looking at `contents`: later than all of it, also when another
    /// device's clock is ahead.
    public static func time(ofChangeTo contents: ConversationFileContents, nowMs: Int64) -> Int64 {
        let times = contents.lines.compactMap(\.timestampMilliseconds) + [contents.header?.timestampMilliseconds].compactMap(\.self)
        return max(nowMs, times.max().map { $0 + 1 } ?? nowMs)
    }

    private static func hasTitle(after ms: Int64, in contents: ConversationFileContents) -> Bool {
        contents.lines.contains {
            $0.type == ConversationFileFormat.EntryType.sessionInfo && !$0.isErased && $0.json["name"]?.stringValue != nil
                && ($0.timestampMilliseconds ?? .min) > ms
        }
    }

    public struct Import: Sendable {
        public var conversationId: String
        public var creationMs: Int64
        public var title: String?
        public var package: URL
    }

    public enum ImportStep: Sendable {
        case imported(Import)
        /// The deletion marker, or the conversation already here, has to be downloaded first.
        case notDownloaded(URL)
    }

    /// `importPackage` into a data area, behind everything the app writes to the conversation. `mayWrite` is asked before.
    public static func importPackage(_ source: URL, into area: any DataArea, nowMs: Int64, mayWrite: () throws -> Void = {}) throws -> ImportStep {
        let id = try contents(ofPackageFromOutside: source).id
        return try DataAreaQueue.conversation(id).run("import a conversation") {
            try importPackage(source, root: area.conversationsURL, nowMs: nowMs) { target, write in
                try DataAreaFiles.writing(target, options: .forMerging) {
                    try mayWrite()
                    try write($0)
                }
            }
        }
    }

    /// Imports a package into the conversations under `root`. A conversation deleted there comes back under a new id made
    /// from the old one and the time of its delete, the same on every device. One that is there takes what is new, and the
    /// files its messages still name. `coordinate` runs the writing with the target package.
    public static func importPackage(
        _ source: URL, root: URL, nowMs: Int64, coordinate: (URL, (URL) throws -> Void) throws -> Void,
    ) throws -> ImportStep {
        let (data, contents, _) = try contents(ofPackageFromOutside: source)
        guard let header = contents.headerValue(), ConversationDeletion.isValidMarkerConversationId(header.id) else {
            throw FilesChangeError.invalidDocument("the conversation has no valid header")
        }
        var id = header.id.lowercased()
        let creationMs = ConversationTimestamp.milliseconds(of: header.timestamp) ?? nowMs
        // The one that came back may have been deleted too.
        while let marker = ConversationDeletion.marker(at: ConversationDeletion.markerURL(root: root, conversationId: id)) {
            guard case let .deletedAt(deletedAtMs) = marker else { return .notDownloaded(ConversationDeletion.markerURL(root: root, conversationId: id)) }
            id = restoredConversationId(oldId: id, deletedAtMs: deletedAtMs)
        }
        let jsonl = id == header.id.lowercased() ? data : rewriteConversationContents(contents, newConversationId: id).serialized()
        let target: URL
        if let existing = DataAreaItems.withoutMaterializing({ FDConvStore.existingPackage(conversationId: id, root: root) }) {
            guard FDConvStore.packageStatus(of: existing) != .notDownloaded else { return .notDownloaded(existing) }
            target = existing
        } else {
            target = ConversationPackage.packageURL(root: root, conversationId: id, creationMilliseconds: creationMs)
        }
        let attachments = try ConversationPackage.read(package: source).attachments
        try coordinate(target) { package in
            let there = try? Data(contentsOf: ConversationPackage.jsonlURL(package: package))
            let unused = AttachmentCleanup.unused(attachments.keys, merging: [there, jsonl].compactMap(\.self))
            try ConversationPackage.write(jsonl: jsonl, attachments: attachments.filter { !unused.contains($0.key) }, to: package)
        }
        return .imported(Import(
            conversationId: id, creationMs: creationMs,
            title: ConversationInfo(contents: ConversationFileContents.parse(jsonl)).title, package: target,
        ))
    }

    /// `SHA256("restore:" + old id + ":" + deletion time)` as a UUID (Ato 6238).
    public static func restoredConversationId(oldId: String, deletedAtMs: Int64) -> String {
        deterministicUUID(seed: "restore:\(oldId.lowercased()):\(deletedAtMs)")
    }

    static func deterministicUUID(seed: String) -> String {
        var bytes = Array(SHA256.hash(data: Data(seed.utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        let uuid = UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15],
        ))
        return uuid.uuidString.lowercased()
    }

    static func rewriteConversationContents(
        _ contents: ConversationFileContents,
        newConversationId: String,
    ) -> ConversationFileContents {
        var newHeader: ConversationLine?
        if let oldHeader = contents.header, var fields = oldHeader.json.objectValue {
            fields["id"] = .string(newConversationId)
            newHeader = ConversationLine(json: .object(fields))
        }

        var idMap: [String: String] = [:]
        for line in contents.lines {
            guard let oldId = line.id else { continue }
            idMap[oldId] = deterministicUUID(seed: "restore-entry:\(newConversationId):\(oldId.lowercased())")
        }

        let rewrittenLines: [ConversationLine] = contents.lines.map { line in
            guard var fields = line.json.objectValue else { return line }
            if let oldId = fields["id"]?.stringValue, let mapped = idMap[oldId] {
                fields["id"] = .string(mapped)
            }
            if let oldParent = fields["parentId"]?.stringValue, let mapped = idMap[oldParent] {
                fields["parentId"] = .string(mapped)
            }
            if let oldTarget = fields["targetId"]?.stringValue, let mapped = idMap[oldTarget] {
                fields["targetId"] = .string(mapped)
            }
            if let oldFrom = fields["fromId"]?.stringValue, let mapped = idMap[oldFrom] {
                fields["fromId"] = .string(mapped)
            }
            if let oldKept = fields["firstKeptEntryId"]?.stringValue, let mapped = idMap[oldKept] {
                fields["firstKeptEntryId"] = .string(mapped)
            }
            if var fd = fields["fd"]?.objectValue,
               let oldErasedBy = fd["erasedBy"]?.stringValue,
               let mapped = idMap[oldErasedBy]
            {
                fd["erasedBy"] = .string(mapped)
                fields["fd"] = .object(fd)
            }
            if var message = fields["message"]?.objectValue,
               var mfd = message["fd"]?.objectValue,
               let oldVersionOf = mfd["versionOf"]?.stringValue,
               let mapped = idMap[oldVersionOf]
            {
                mfd["versionOf"] = .string(mapped)
                message["fd"] = .object(mfd)
                fields["message"] = .object(message)
            }
            return ConversationLine(json: .object(fields))
        }

        return ConversationFileContents(header: newHeader, lines: rewrittenLines)
    }
}
