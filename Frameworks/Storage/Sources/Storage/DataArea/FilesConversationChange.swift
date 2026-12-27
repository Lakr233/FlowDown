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
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder), !isFolder.boolValue else {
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

    /// `contents(ofPackageFromOutside:)` of one to take in. The folder Files shows of a conversation is not one: its pictures and
    /// files have other names there, and would be left out without a word.
    public static func contents(ofConversationFromOutside package: URL) throws -> (data: Data, contents: ConversationFileContents, id: String) {
        let found = try contents(ofPackageFromOutside: package)
        let manager = FileManager.default
        let names = try manager.contentsOfDirectory(atPath: package.path)
        let allowed = [
            ConversationFileFormat.jsonlFileName,
            ConversationFileFormat.attachmentsDirectoryName,
            ConversationFileFormat.filesDirectoryName,
        ]
        // Reject any unexpected top-level file/folder beside `conversation.jsonl` (such as a copied-out `<title>` folder
        // from the Files app), even if the user also created a folder named `attachments` or `files` inside it.
        if names.contains(where: { !allowed.contains($0) && !$0.hasPrefix(".") && !$0.contains(".corrupt-") }) {
            throw FilesChangeError.invalidDocument("the folder of a conversation, not its .fdconv")
        }
        for folderName in [ConversationFileFormat.attachmentsDirectoryName, ConversationFileFormat.filesDirectoryName]
            where names.contains(folderName)
        {
            var isDir: ObjCBool = false
            let url = package.appendingPathComponent(folderName)
            guard manager.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
                throw FilesChangeError.invalidDocument("the folder of a conversation, not its .fdconv")
            }
        }
        if names.contains(ConversationFileFormat.attachmentsDirectoryName) {
            let attDir = package.appendingPathComponent(ConversationFileFormat.attachmentsDirectoryName, isDirectory: true)
            let referenced = Set(ConversationAttachmentReference.all(in: found.data).map(\.file))
            let attEntries = (try? manager.contentsOfDirectory(atPath: attDir.path)) ?? []
            let hasPackageExtension = package.pathExtension.lowercased() == ConversationFileFormat.packageExtension
            for entry in attEntries where !entry.hasPrefix(".") {
                var isDir: ObjCBool = false
                let entryURL = attDir.appendingPathComponent(entry)
                if manager.fileExists(atPath: entryURL.path, isDirectory: &isDir), isDir.boolValue {
                    throw FilesChangeError.invalidDocument("the folder of a conversation, not its .fdconv")
                }
                if !hasPackageExtension, !referenced.contains(entry), !AttachmentCleanup.isContentName(entry) {
                    throw FilesChangeError.invalidDocument("the folder of a conversation, not its .fdconv")
                }
            }
        }
        return found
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

        try manager.createDirectory(at: package, withIntermediateDirectories: true)
        let expired = AttachmentCleanup.expired(merging: files, in: package)
        try addAttachments(attachmentNames(in: edited).filter { !expired.contains($0) }, of: edited, to: package)
        try ConversationPackage.mergeFiles(from: edited, into: package, preserveConflicts: true, skipUndownloaded: false, validatePaths: true)
        if merged.data != current { try DataAreaFiles.replaceItem(at: url, with: merged.data) }
        return merged
    }

    private static func attachmentNames(in package: URL) -> [String] {
        let folder = package.appendingPathComponent(ConversationFileFormat.attachmentsDirectoryName, isDirectory: true)
        return ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { !$0.hasPrefix(".") }
    }

    /// Copies those of `names` that `package` does not have, one at a time: they can be many, and large.
    private static func addAttachments(_ names: [String], of source: URL, to package: URL, where isGood: (URL) throws -> Bool = { _ in true }) throws {
        let manager = FileManager.default
        for name in names {
            let destination = ConversationPackage.attachmentURL(package: package, fileName: name)
            let file = ConversationPackage.attachmentURL(package: source, fileName: name)
            guard DataAreaItems.status(of: destination) == .missing, try isGood(file) else { continue }
            let folder = destination.deletingLastPathComponent()
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            // Under a name that is not an item's until it is whole.
            let temporary = folder.appendingPathComponent(".\(UUID().uuidString)", isDirectory: false)
            defer { try? manager.removeItem(at: temporary) }
            try manager.copyItem(at: file, to: temporary)
            try manager.moveItem(at: temporary, to: destination)
        }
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

    /// What the extension has to know of a conversation to change it. All of a very large one does not fit into the memory it has.
    public struct Outline: Sendable {
        public private(set) var header: ConversationLine?
        /// The latest time in it.
        public private(set) var latestMs: Int64?

        /// Every line is looked at: the latest one is not always the last.
        public init(ofFileAt url: URL) throws {
            var outline = (header: ConversationLine?.none, latestMs: Int64?.none)
            try ConversationFileContents.readParts(ofFileAt: url) { part in
                outline.header = outline.header ?? part.header
                let times = part.lines.compactMap(\.timestampMilliseconds) + [part.header?.timestampMilliseconds, outline.latestMs].compactMap(\.self)
                outline.latestMs = times.max()
            }
            (header, latestMs) = outline
        }
    }

    /// The time of a change made at `nowMs` by someone looking at `outline`: later than all of it, also when another
    /// device's clock is ahead.
    public static func time(ofChangeTo outline: Outline, nowMs: Int64) -> Int64 {
        max(nowMs, outline.latestMs.map(ConversationTimestamp.after) ?? nowMs)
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
        /// It is another conversation than the one with the id in the file, which was not deleted and stays as it is.
        public var leavesOwn: Bool
    }

    public enum ImportStep: Sendable {
        case imported(Import)
        /// The deletion marker, or the conversation already here, has to be downloaded first.
        case notDownloaded(URL)
    }

    /// When a conversation from outside was made. Throws when it cannot become one here: its id names its package and its
    /// marker, and one without a time is listed as damaged, on every device.
    public static func creationMs(ofConversationFromOutside contents: ConversationFileContents) throws -> Int64 {
        guard let header = contents.headerValue(), UUID(uuidString: header.id) != nil, let ms = ConversationTimestamp.milliseconds(of: header.timestamp) else {
            throw FilesChangeError.invalidDocument("the conversation has no valid id or time")
        }
        return ms
    }

    /// `importPackage` into a data area, behind everything the app writes to the conversation. `mayWrite` is asked before.
    public static func importPackage(_ source: URL, into area: any DataArea, mayWrite: () throws -> Void = {}) throws -> ImportStep {
        try importPackage(source, root: area.conversationsURL, isQueued: true) { target, write in
            try DataAreaFiles.writing(target, options: .forMerging) {
                try mayWrite()
                try write($0)
            }
        }
    }

    /// Imports a package into the conversations under `root`. A conversation deleted there comes back under a new id made
    /// from the old one and the time of its delete, the same on every device, also while "Erase All Data" is still to remove
    /// it. One that is there loses nothing, and takes what is new and the files its messages still name, unless the file went on
    /// differently: then that is a conversation of its own (`ConversationFromOutside`). A file whose content is not what its name says
    /// is left out: it would take the place of the right one. `coordinate` runs the writing with the target package. `isQueued`:
    /// on the queues of the conversations.
    public static func importPackage(
        _ source: URL, root: URL, isQueued: Bool = false, coordinate: (URL, (URL) throws -> Void) throws -> Void,
    ) throws -> ImportStep {
        let (data, contents, ownId) = try contents(ofConversationFromOutside: source)
        let creationMs = try creationMs(ofConversationFromOutside: contents)
        var copy = ConversationFromOutside(contents: contents, id: ownId)
        let packages = FDConvStore.PackageListing(root: root)
        func next() throws -> ImportStep? {
            try importStep(&copy, data: data, creationMs: creationMs, of: source, root: root, packages, coordinate)
        }
        while true {
            // The queue of the conversation it is to go into now.
            let queue = DataAreaQueue.conversation(copy.id)
            if let step = try isQueued ? queue.run("import a conversation", next) : next() { return step }
        }
    }

    /// Nil when it goes on in another conversation, which `copy` then names.
    private static func importStep(
        _ copy: inout ConversationFromOutside, data: Data, creationMs: Int64, of source: URL, root: URL, _ packages: FDConvStore.PackageListing,
        _ coordinate: (URL, (URL) throws -> Void) throws -> Void,
    ) throws -> ImportStep? {
        let id = copy.id
        let beingErased = ConversationsBeingErased.deletionTimes(root: root)
        let markers = Set(DataAreaItems.list(in: ConversationDeletion.markersFolder(root: root)).map { $0.name.lowercased() })
        // Before the coordinated write: it looks into other packages.
        let known = DataAreaItems.withoutMaterializing {
            copy.knownOther(isThere: { packages.package(of: $0) != nil }, isDeleted: { markers.contains($0) || beingErased[$0] != nil })
        }

        let markerURL = ConversationDeletion.markerURL(root: root, conversationId: id)
        let marker = ConversationDeletion.marker(at: markerURL)
        // One being erased goes any moment, with what would be merged into it.
        if marker != nil || beingErased[id] != nil {
            if let known {
                copy.goOn(in: known, isDeleted: true)
            } else if case .notDownloaded = marker {
                return .notDownloaded(markerURL)
            } else if case let .deletedAt(deletedAtMs) = marker {
                copy.comeBack(deletedAtMs: deletedAtMs)
            } else if let erasedAt = beingErased[id] {
                copy.comeBack(deletedAtMs: erasedAt)
            }
            return nil
        }

        let target: URL
        if let existing = DataAreaItems.withoutMaterializing({ packages.package(of: id) }) {
            guard FDConvStore.packageStatus(of: existing) != .notDownloaded else { return .notDownloaded(existing) }
            target = existing
        } else if let known {
            // It may only not have come from iCloud yet, and written under its id the copy would hide what it shows.
            copy.goOn(in: known)
            return nil
        } else {
            target = ConversationPackage.packageURL(root: root, conversationId: id, creationMilliseconds: creationMs)
        }
        var made = FDConvStore.MadeFolders(root: root), isWritten = false, goesOn = false, title: String?
        defer { if !isWritten { made.removeParents() } }
        try coordinate(target) { package in
            let there = try? Data(contentsOf: ConversationPackage.jsonlURL(package: package))
            let here = there.map(ConversationFileContents.parse)
            let hereId = here?.header?.id
            let jsonl: Data
            if let here, hereId == nil || hereId?.lowercased() == id {
                switch try copy.step(into: here, known: known) {
                case .goOn:
                    goesOn = true
                    return
                case .nothingNew:
                    title = ConversationInfo(contents: here).title
                    try ConversationPackage.mergeFiles(from: source, into: package, preserveConflicts: true, skipUndownloaded: false, validatePaths: true)
                    isWritten = true
                    return
                case let .merge(new):
                    title = ConversationInfo(lines: here.lines + new.lines).title
                    jsonl = new.serialized()
                }
            } else {
                let new = try copy.contents(besides: nil)
                title = ConversationInfo(contents: new).title
                jsonl = copy.contents.header?.id == id ? data : withId(id, new).serialized()
            }
            let names = attachmentNames(in: source)
            let unused = AttachmentCleanup.unused(names, merging: [there, jsonl].compactMap(\.self))
            made.making(package)
            // Half of a new one would show as an empty conversation.
            defer { if !isWritten { made.packages.forEach { try? FileManager.default.removeItem(at: $0) } } }
            try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
            try addAttachments(names.filter { !unused.contains($0) }, of: source, to: package) { file in
                let name = file.lastPathComponent
                // A folder is no attachment, whatever its name is. Reading it would fail each time.
                let isFile = try FileManager.default.attributesOfItem(atPath: file.path)[.type] as? FileAttributeType == .typeRegular
                let isGood = try isFile && (!AttachmentCleanup.isContentName(name)
                    || ConversationAttachmentFile.sha256Hex(fileAt: file) == name.prefix(64).lowercased())
                if !isGood { Logger.database.errorFile("[KWWK] an attachment of the opened conversation \(id) is not what its name says, left out") }
                return isGood
            }
            try ConversationPackage.mergeFiles(from: source, into: package, preserveConflicts: true, skipUndownloaded: false, validatePaths: true)
            try ConversationPackage.write(jsonl: jsonl, attachments: [:], to: package)
            isWritten = true
        }
        return goesOn ? nil : .imported(Import(conversationId: id, creationMs: creationMs, title: title, package: target, leavesOwn: copy.leavesOwn))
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

    /// The id an entry has in a conversation that got a new id.
    static func entryId(_ oldId: String, in conversationId: String) -> String {
        deterministicUUID(seed: "restore-entry:\(conversationId):\(oldId.lowercased())")
    }

    static func rewriteConversationContents(
        _ contents: ConversationFileContents,
        newConversationId: String,
    ) -> ConversationFileContents {
        var idMap: [String: String] = [:]
        for line in contents.lines {
            guard let oldId = line.id else { continue }
            idMap[oldId] = entryId(oldId, in: newConversationId)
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

        return withId(newConversationId, ConversationFileContents(header: contents.header, lines: rewrittenLines))
    }

    static func withId(_ id: String, _ contents: ConversationFileContents) -> ConversationFileContents {
        var contents = contents
        if var fields = contents.header?.json.objectValue, contents.header?.id != id {
            fields["id"] = .string(id)
            contents.header = ConversationLine(json: .object(fields))
        }
        return contents
    }
}
