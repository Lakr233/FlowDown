import Foundation

/// Carries out a request from Files on the archive, for everything but the delete of a conversation, which is FlowDown's
/// own (`ConversationManager`). Coordinated, on the item's queue, off the main thread. A request carried out twice changes
/// nothing the second time.
public enum FilesRequestArchive {
    public enum Outcome: Equatable, Sendable {
        /// The archive has it. `path`: where the item is, when that is not where Files put it (a restored conversation).
        case done(path: String?, conversationId: String?)
        /// The import became a conversation of its own at `path`, and the one Files shows at the request's path is not touched.
        case madeAnother(path: String, conversationId: String)
        /// The archive has something newer, or the item was deleted meanwhile: nothing changed, and nothing will.
        case superseded(String)
        /// Its item is not there and no marker says it was deleted. It may still come.
        case missing
        /// Its item, or a marker about it, has to be downloaded first.
        case waiting(URL)
    }

    /// `mayWrite` throws when the change may not be made any more. It is asked right before each write.
    public static func carryOut(
        _ request: FilesRequest, payload: URL, in area: any DataArea, secretStore: SecretStore, mayWrite: () throws -> Void = {},
    ) throws -> Outcome {
        if area.access.isReadOnly { throw DataAreaError.readOnly(path: area.rootURL.path, formatVersion: nil) }
        switch request.action {
        case .editConversation: return try edit(request, payload: payload, in: area, mayWrite)
        case .renameConversation: return try rename(request, in: area, mayWrite)
        case .importConversation: return try importConversation(request, payload: payload, in: area, mayWrite)
        case .writeConversationFile, .createConversationDirectory, .moveConversationFile, .deleteConversationFile:
            return try changeConversationFile(request, payload: payload, in: area, mayWrite)
        case .editModel, .renameModel, .importModel, .deleteModel:
            return try DataAreaQueue.smallFiles(.model).run("carry out a change from Files") {
                try changeModel(request, payload: payload, in: area, secretStore: secretStore, mayWrite)
            }
        case .editSubscriptionModel, .importSubscriptionModel, .deleteSubscriptionModel:
            return try DataAreaQueue.smallFiles(.managedModel).run("carry out a subscription model change from Files") {
                try changeSubscriptionModel(request, payload: payload, in: area, mayWrite)
            }
        case .deleteConversation: throw FilesChangeError.invalidDocument("a conversation is deleted by the app")
        }
    }

    /// Whether what the request itself says is wrong, so it can never be carried out whatever the archive holds. The
    /// extension checks before it writes one down.
    public static func isHopeless(_ request: FilesRequest, payload: URL) -> Bool {
        if request.action.isModel, SmallFileKind.model.parseFileName(request.path) == nil { return true }
        if request.action.isSubscriptionModel, SmallFileKind.managedModel.parseFileName(request.path) == nil { return true }
        do {
            switch request.action {
            case .renameConversation, .renameModel:
                return request.name == nil
            case .deleteConversation, .deleteModel, .deleteSubscriptionModel:
                return false
            case .editConversation, .importConversation:
                let isImport = request.action == .importConversation
                let (data, contents, _) = try isImport
                    ? FilesConversationChange.contents(ofConversationFromOutside: payload) : FilesConversationChange.contents(ofPackageFromOutside: payload)
                _ = try ConversationMerge.merge([data])
                guard isImport else { return false }
                _ = try FilesConversationChange.creationMs(ofConversationFromOutside: contents)
                return false
            case .editModel, .importModel:
                let data = try Data(contentsOf: payload)
                return CloudModelSecretSanitizer.hasPlaintextSecrets(in: data) || (try? FilesModelPayload(data: data)) == nil
            case .editSubscriptionModel, .importSubscriptionModel:
                let data = try Data(contentsOf: payload)
                return (try? FilesManagedModelFile.edited(data)) == nil
            case .writeConversationFile:
                guard let subpath = request.subpath,
                      ConversationPackage.normalizedConversationFileRelativePath(subpath) != nil
                else { return true }
                guard FileManager.default.fileExists(atPath: payload.path) else { return true }
                return try !isSafeFileOrTree(at: payload)
            case .createConversationDirectory, .deleteConversationFile:
                guard let subpath = request.subpath,
                      ConversationPackage.normalizedConversationFileRelativePath(subpath) != nil
                else { return true }
                return false
            case .moveConversationFile:
                guard let src = request.subpath.flatMap(ConversationPackage.normalizedConversationFileRelativePath),
                      let dst = request.destinationSubpath.flatMap(ConversationPackage.normalizedConversationFileRelativePath)
                else { return true }
                return dst.lowercased().hasPrefix(src.lowercased() + "/")
            }
        } catch {
            // One that cannot be read now may be readable later.
            return error is FilesChangeError || error is ConversationMerge.MergeError || (error as? CocoaError)?.code == .fileReadNoSuchFile
        }
    }

    // MARK: Conversations

    public enum Place: Equatable, Sendable {
        case here(URL)
        case notDownloaded(URL)
        /// `deletedAt`: when, by its marker.
        case missing(deletedAt: Int64?)
    }

    /// The id of the request's conversation, when it is one: not the app's stand-in for one it has not downloaded yet.
    public static func conversationId(of request: FilesRequest) -> String? {
        request.conversationId.map { $0.lowercased() }.flatMap { ConversationDeletion.isValidMarkerConversationId($0) ? $0 : nil }
    }

    /// Where the request's conversation is now: at its path, or wherever its id is. A delete is for the file at its path only:
    /// another one with the conversation may be the one that is to stay. Throws when that cannot be told now.
    public static func place(of request: FilesRequest, in area: any DataArea) throws -> Place {
        try DataAreaItems.withoutMaterializing {
            let root = area.conversationsURL
            let id = conversationId(of: request)
            func place(_ package: URL) -> Place? {
                switch FDConvStore.packageStatus(of: package) {
                case .missing: return nil
                case .notDownloaded: return .notDownloaded(package)
                case .downloaded:
                    if DataAreaItems.status(of: ConversationPackage.jsonlURL(package: package)) == .notDownloaded { return .notDownloaded(package) }
                    if let id, let found = FDConvStore.conversationId(ofPackage: package), found != id { return nil }
                    return .here(package)
                }
            }
            if let place = place(root.appendingPathComponent(request.path, isDirectory: true)) { return place }
            guard let id, !request.isForOneFile else { return .missing(deletedAt: nil) }
            if request.action != .deleteConversation, let package = FDConvStore.existingPackage(conversationId: id, root: root), let place = place(package) { return place }
            let marker = ConversationDeletion.markerURL(root: root, conversationId: id)
            switch ConversationDeletion.readMarker(at: marker) {
            case let .deletedAt(ms): return .missing(deletedAt: ms)
            case .notDownloaded: return .notDownloaded(marker)
            case .none: return .missing(deletedAt: nil)
            // As deleted, it would end changes that are kept nowhere else.
            case .unreadable: throw CocoaError(.fileReadUnknown, userInfo: [NSFilePathErrorKey: marker.path])
            }
        }
    }

    private static func edit(_ request: FilesRequest, payload: URL, in area: any DataArea, _ mayWrite: () throws -> Void) throws -> Outcome {
        let (_, contents, editedId) = try FilesConversationChange.contents(ofPackage: payload)
        // Another one than in the edit after an import before it came back under a new id.
        let id = conversationId(of: request) ?? editedId
        return try DataAreaQueue.conversation(id).run("carry out an edit from Files") {
            var request = request
            request.conversationId = id
            let target: URL
            var isBack = false
            switch try place(of: request, in: area) {
            case let .notDownloaded(url): return .waiting(url)
            case let .here(package): target = package
            case let .missing(deletedAt):
                if let deletedAt {
                    // Deleted on another device. As for any device that had not seen the delete, newer records keep it.
                    guard ConversationDeletion.hasRecords(after: deletedAt, in: contents) else { return .superseded("the conversation was deleted") }
                    isBack = true
                }
                target = area.conversationsURL.appendingPathComponent(request.path, isDirectory: true)
            }
            try DataAreaFiles.writing(target, options: .forMerging) {
                try mayWrite()
                try FilesConversationChange.merge(payload, as: id, into: $0)
            }
            // After the conversation is there: a marker does not take one with newer records, and without it nothing would say
            // that the old one was deleted.
            if isBack { try DataAreaFiles.remove(ConversationDeletion.markerURL(root: area.conversationsURL, conversationId: id)) }
            return done(target, id: id, request, in: area)
        }
    }

    private static func rename(_ request: FilesRequest, in area: any DataArea, _ mayWrite: () throws -> Void) throws -> Outcome {
        guard let title = request.name else { throw FilesChangeError.invalidDocument("a rename without a name") }
        let package: URL
        switch try place(of: request, in: area) {
        case let .notDownloaded(url): return .waiting(url)
        case .missing(deletedAt: _?): return .superseded("the conversation was deleted")
        case .missing(deletedAt: nil): return .missing
        case let .here(url): package = url
        }
        guard let id = conversationId(of: request) ?? FDConvStore.conversationId(ofPackage: package) else {
            throw FilesChangeError.invalidDocument("the conversation has no header")
        }
        return try DataAreaQueue.conversation(id).run("carry out a rename from Files") {
            _ = try DataAreaFiles.writing(ConversationPackage.jsonlURL(package: package)) {
                try mayWrite()
                return try FilesConversationChange.rename($0, to: title, atMs: request.createdMs, entryId: request.entryId)
            }
            return done(package, id: id, request, in: area)
        }
    }

    private static func importConversation(
        _ request: FilesRequest, payload: URL, in area: any DataArea, _ mayWrite: () throws -> Void,
    ) throws -> Outcome {
        switch try FilesConversationChange.importPackage(payload, into: area, mayWrite: mayWrite) {
        case let .notDownloaded(url): return .waiting(url)
        case let .imported(imported):
            let outcome = done(imported.package, id: imported.conversationId, request, in: area)
            guard imported.leavesOwn, case let .done(path?, _) = outcome else { return outcome }
            return .madeAnother(path: path, conversationId: imported.conversationId)
        }
    }

    private static func done(_ package: URL, id: String, _ request: FilesRequest, in area: any DataArea) -> Outcome {
        let path = FDConvStore.relativePath(ofPackage: package, root: area.conversationsURL)
        return .done(path: path == request.path ? nil : path, conversationId: id)
    }

    // MARK: Conversation Files (`files/`)

    private static func isSafeFileOrTree(at url: URL) throws -> Bool {
        let manager = FileManager.default
        let rootType = try manager.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType
        guard rootType == .typeRegular || rootType == .typeDirectory else { return false }
        guard rootType == .typeDirectory else { return true }
        let subpaths = manager.enumerator(atPath: url.path)?.compactMap { $0 as? String } ?? []
        for sub in subpaths {
            let type = try manager.attributesOfItem(atPath: url.appendingPathComponent(sub).path)[.type] as? FileAttributeType
            guard type == .typeRegular || type == .typeDirectory else { return false }
        }
        return true
    }

    private enum AncestorValidation {
        case ok
        case waiting(URL)
        case conflict(String)
    }

    /// Walks `files/` and every ancestor directory component of `subpath` (excluding the leaf itself) so an evicted
    /// ancestor returns `.waiting` instead of silently looking `.missing`, and a regular file or symlink along the
    /// path returns `.conflict` instead of looping forever with `fileWriteFileExists`.
    private static func validateConversationFileAncestors(for subpath: String, in package: URL) -> AncestorValidation {
        let manager = FileManager.default
        let filesDir = ConversationPackage.filesURL(package: package)
        let components = subpath.split(separator: "/").map(String.init)
        var dirsToCheck: [URL] = [filesDir]
        var cursor = filesDir
        for part in components.dropLast() {
            cursor = cursor.appendingPathComponent(part, isDirectory: true)
            dirsToCheck.append(cursor)
        }
        return DataAreaItems.withoutMaterializing {
            for dir in dirsToCheck {
                if ConversationPackage.isSymbolicLink(dir) {
                    return .conflict("a symbolic link exists along the folder path")
                }
                switch DataAreaItems.status(of: dir) {
                case .notDownloaded:
                    return .waiting(dir)
                case .missing:
                    return .ok
                case .downloaded:
                    var isDir: ObjCBool = false
                    if manager.fileExists(atPath: dir.path, isDirectory: &isDir), !isDir.boolValue {
                        return .conflict("a file already exists along the folder path")
                    }
                }
            }
            return .ok
        }
    }

    private static func isSameInode(_ lhs: URL, _ rhs: URL) -> Bool {
        var a = stat(), b = stat()
        guard lstat(lhs.path, &a) == 0, lstat(rhs.path, &b) == 0 else { return false }
        return a.st_dev == b.st_dev && a.st_ino == b.st_ino
    }

    /// Checks whether a same-parent case-only rename collides with an undownloaded target placeholder or a distinct
    /// file already occupying the target case (for example on case-sensitive iOS APFS).
    static func caseOnlySameParentConflict(
        srcURL: URL,
        dstURL: URL,
        dstStatus: DataAreaItemStatus,
    ) -> Outcome? {
        if dstStatus == .notDownloaded {
            return .waiting(dstURL)
        }
        if dstStatus == .downloaded, !isSameInode(srcURL, dstURL) {
            return .superseded("a file already exists at the move destination")
        }
        let dstPlaceholderName = DataAreaItems.placeholderName(for: dstURL.lastPathComponent)
        if let entries = try? FileManager.default.contentsOfDirectory(atPath: dstURL.deletingLastPathComponent().path),
           entries.contains(dstPlaceholderName)
        {
            return .waiting(dstURL)
        }
        return nil
    }

    private static func changeConversationFile(
        _ request: FilesRequest, payload: URL, in area: any DataArea, _ mayWrite: () throws -> Void,
    ) throws -> Outcome {
        guard let rawSubpath = request.subpath,
              let subpath = ConversationPackage.normalizedConversationFileRelativePath(rawSubpath)
        else {
            throw FilesChangeError.invalidDocument("invalid conversation file path")
        }
        let package: URL
        switch try place(of: request, in: area) {
        case let .notDownloaded(url): return .waiting(url)
        case .missing(deletedAt: _?): return .superseded("the conversation was deleted")
        case .missing(deletedAt: nil): return .missing
        case let .here(url): package = url
        }
        guard let id = conversationId(of: request) ?? FDConvStore.conversationId(ofPackage: package) else {
            throw FilesChangeError.invalidDocument("the conversation has no header")
        }
        return try DataAreaQueue.conversation(id).run("carry out a conversation file change from Files") {
            let result: Outcome = try DataAreaFiles.writing(package, options: .forMerging) { actual in
                try mayWrite()
                let manager = FileManager.default
                switch request.action {
                case .writeConversationFile:
                    guard let targetURL = ConversationPackage.conversationFileURL(package: actual, relativePath: subpath) else {
                        throw FilesChangeError.invalidDocument("invalid conversation file path")
                    }
                    guard manager.fileExists(atPath: payload.path), try isSafeFileOrTree(at: payload) else {
                        throw FilesChangeError.invalidDocument("conversation file payload is missing or invalid")
                    }
                    switch validateConversationFileAncestors(for: subpath, in: actual) {
                    case .ok: break
                    case let .waiting(url): return .waiting(url)
                    case let .conflict(reason): return .superseded(reason)
                    }
                    let targetStatus = DataAreaItems.withoutMaterializing { DataAreaItems.status(of: targetURL) }
                    if targetStatus == .notDownloaded {
                        return .waiting(targetURL)
                    }
                    var payloadIsDir: ObjCBool = false
                    guard manager.fileExists(atPath: payload.path, isDirectory: &payloadIsDir) else {
                        throw FilesChangeError.invalidDocument("conversation file payload is missing")
                    }
                    if targetStatus == .downloaded {
                        var targetIsDir: ObjCBool = false
                        if manager.fileExists(atPath: targetURL.path, isDirectory: &targetIsDir),
                           targetIsDir.boolValue != payloadIsDir.boolValue
                        {
                            return .superseded("a different item type already exists at the destination")
                        }
                    }
                    let parentDir = targetURL.deletingLastPathComponent()
                    try manager.createDirectory(at: parentDir, withIntermediateDirectories: true)
                    let stagingRoot = try manager.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: parentDir, create: true)
                    defer { try? manager.removeItem(at: stagingRoot) }
                    let staged = stagingRoot.appendingPathComponent(targetURL.lastPathComponent)
                    try ConversationPackage.copyTreeStreaming(from: payload, to: staged)
                    try FilesCopy.swap(staged, into: targetURL)
                    return done(actual, id: id, request, in: area)

                case .createConversationDirectory:
                    guard let targetURL = ConversationPackage.conversationFileURL(package: actual, relativePath: subpath) else {
                        throw FilesChangeError.invalidDocument("invalid conversation directory path")
                    }
                    switch validateConversationFileAncestors(for: subpath, in: actual) {
                    case .ok: break
                    case let .waiting(url): return .waiting(url)
                    case let .conflict(reason): return .superseded(reason)
                    }
                    let status = DataAreaItems.withoutMaterializing { DataAreaItems.status(of: targetURL) }
                    if status == .notDownloaded { return .waiting(targetURL) }
                    var isDir: ObjCBool = false
                    if status == .downloaded, manager.fileExists(atPath: targetURL.path, isDirectory: &isDir) {
                        if isDir.boolValue { return done(actual, id: id, request, in: area) }
                        return .superseded("a file already exists at the folder path")
                    }
                    try manager.createDirectory(at: targetURL, withIntermediateDirectories: true)
                    return done(actual, id: id, request, in: area)

                case .moveConversationFile:
                    guard let rawDest = request.destinationSubpath,
                          let destSubpath = ConversationPackage.normalizedConversationFileRelativePath(rawDest),
                          !destSubpath.lowercased().hasPrefix(subpath.lowercased() + "/"),
                          let srcURL = ConversationPackage.conversationFileURL(package: actual, relativePath: subpath),
                          let dstURL = ConversationPackage.conversationFileURL(package: actual, relativePath: destSubpath)
                    else {
                        throw FilesChangeError.invalidDocument("invalid conversation file move destination")
                    }
                    if destSubpath == subpath { return done(actual, id: id, request, in: area) }
                    switch validateConversationFileAncestors(for: subpath, in: actual) {
                    case .ok: break
                    case let .waiting(url): return .waiting(url)
                    case let .conflict(reason): return .superseded(reason)
                    }
                    switch validateConversationFileAncestors(for: destSubpath, in: actual) {
                    case .ok: break
                    case let .waiting(url): return .waiting(url)
                    case let .conflict(reason): return .superseded(reason)
                    }
                    let srcParentRel = (subpath as NSString).deletingLastPathComponent
                    let dstParentRel = (destSubpath as NSString).deletingLastPathComponent
                    let isCaseOnlySameParent = srcParentRel == dstParentRel
                        && srcURL.lastPathComponent.caseInsensitiveCompare(dstURL.lastPathComponent) == .orderedSame
                    let deterministicTemp = srcURL.deletingLastPathComponent()
                        .appendingPathComponent(".fd-rename-\(request.id)", isDirectory: false)
                    let srcStatus = DataAreaItems.withoutMaterializing { DataAreaItems.status(of: srcURL) }
                    let dstStatus = DataAreaItems.withoutMaterializing { DataAreaItems.status(of: dstURL) }
                    if isCaseOnlySameParent,
                       srcStatus == .missing,
                       dstStatus == .missing,
                       manager.fileExists(atPath: deterministicTemp.path)
                    {
                        // Crash recovery after step 1 of a same-parent case-only rename.
                        try manager.moveItem(at: deterministicTemp, to: dstURL)
                        return done(actual, id: id, request, in: area)
                    }
                    switch srcStatus {
                    case .notDownloaded:
                        return .waiting(srcURL)
                    case .missing:
                        if dstStatus != .missing { return done(actual, id: id, request, in: area) }
                        return .superseded("the file was already removed or moved")
                    case .downloaded:
                        break
                    }
                    if isCaseOnlySameParent {
                        if let conflict = caseOnlySameParentConflict(srcURL: srcURL, dstURL: dstURL, dstStatus: dstStatus) {
                            return conflict
                        }
                        if manager.fileExists(atPath: deterministicTemp.path) {
                            try manager.removeItem(at: deterministicTemp)
                        }
                        try manager.moveItem(at: srcURL, to: deterministicTemp)
                        do {
                            try manager.moveItem(at: deterministicTemp, to: dstURL)
                        } catch {
                            if manager.fileExists(atPath: deterministicTemp.path), !manager.fileExists(atPath: srcURL.path) {
                                try? manager.moveItem(at: deterministicTemp, to: srcURL)
                            }
                            throw error
                        }
                        return done(actual, id: id, request, in: area)
                    }
                    let dstParent = dstURL.deletingLastPathComponent()
                    let dstLeaf = dstURL.lastPathComponent
                    if manager.fileExists(atPath: dstParent.path) {
                        let siblings = DataAreaItems.withoutMaterializing { DataAreaItems.list(in: dstParent) }
                        if let clash = siblings.first(where: { $0.name.caseInsensitiveCompare(dstLeaf) == .orderedSame }) {
                            if isSameInode(srcURL, clash.url) {
                                return done(actual, id: id, request, in: area)
                            }
                            if clash.status == .notDownloaded { return .waiting(clash.url) }
                            return .superseded("a file already exists at the move destination")
                        }
                    }
                    try manager.createDirectory(at: dstParent, withIntermediateDirectories: true)
                    try manager.moveItem(at: srcURL, to: dstURL)
                    return done(actual, id: id, request, in: area)

                case .deleteConversationFile:
                    guard let targetURL = ConversationPackage.conversationFileURL(package: actual, relativePath: subpath) else {
                        throw FilesChangeError.invalidDocument("invalid conversation file delete path")
                    }
                    switch validateConversationFileAncestors(for: subpath, in: actual) {
                    case .ok: break
                    case let .waiting(url): return .waiting(url)
                    case .conflict: return done(actual, id: id, request, in: area)
                    }
                    let status = DataAreaItems.withoutMaterializing { DataAreaItems.status(of: targetURL) }
                    switch status {
                    case .missing:
                        break
                    case .downloaded:
                        try manager.removeItem(at: targetURL)
                    case .notDownloaded:
                        if manager.fileExists(atPath: targetURL.path) {
                            try manager.removeItem(at: targetURL)
                        } else {
                            let placeholder = FilesCopy.placeholderURL(for: targetURL)
                            if manager.fileExists(atPath: placeholder.path) {
                                try manager.removeItem(at: placeholder)
                            }
                        }
                    }
                    return done(actual, id: id, request, in: area)

                default:
                    throw FilesChangeError.invalidDocument("unexpected conversation file action")
                }
            }
            return result
        }
    }

    // MARK: Models

    private static func changeModel(
        _ request: FilesRequest, payload: URL, in area: any DataArea, secretStore: SecretStore, _ mayWrite: () throws -> Void,
    ) throws -> Outcome {
        guard let id = SmallFileKind.model.parseFileName(request.path) else { throw FilesChangeError.invalidDocument("not a model's file name") }
        let url = SmallFileKind.model.fileURL(in: area, id: id)
        let isDeleted = SmallFileStore.hasDeletionMarker(id: id, kind: .model, in: area)

        if request.action == .importModel, isDeleted {
            // A deleted model's file is removed for good, so this one gets an id of its own.
            let newId = request.entryId, newURL = SmallFileKind.model.fileURL(in: area, id: newId)
            if SmallFileStore.hasDeletionMarker(id: newId, kind: .model, in: area) { return .superseded("the model was deleted again") }
            if area.status(of: newURL) == .notDownloaded { return .waiting(newURL) }
            let path = SmallFileKind.model.fileName(for: newId)
            // Imported before, by an app that was stopped then. It may have been changed since.
            if let here = try existingModel(at: newURL), here.effectiveModifiedMs >= request.createdMs { return .done(path: path, conversationId: nil) }
            let model = try FilesModelPayload(data: Data(contentsOf: payload)).updating(objectId: newId, modifiedMs: request.createdMs)
            try mayWrite()
            try write(model, id: newId, in: area)
            return .done(path: path, conversationId: nil)
        }
        if request.action == .deleteModel {
            if !isDeleted {
                // It may have been changed since, on another device.
                switch area.status(of: url) {
                case .notDownloaded: return .waiting(url)
                // Without a marker nothing says it is deleted. It may still come, and it may have been changed since.
                case .missing: return .missing
                case .downloaded: break
                }
                do {
                    if let modified = try existingModel(at: url)?.effectiveModifiedMs, modified > request.createdMs {
                        return .superseded("the model was changed after it was deleted in Files")
                    }
                } catch FilesChangeError.modelDamaged {}
            }
            try mayWrite()
            try SmallFileStore.delete(id: id, kind: .model, in: area, secretStore: secretStore)
            return .done(path: nil, conversationId: nil)
        }
        if isDeleted { return .superseded("the model was deleted") }
        if area.status(of: url) == .notDownloaded { return .waiting(url) }

        let existing = try existingModel(at: url)
        if let existing {
            // Also when this very change is what is there. No time is later than the largest number there is: that change is made again.
            guard existing.effectiveModifiedMs < request.createdMs || request.createdMs == .max else { return .superseded("the model here is as new, or newer") }
            try mayWrite()
            try keepKey(of: existing, id: id, in: secretStore)
        } else if request.action == .renameModel {
            return .missing
        }
        try mayWrite()
        if request.action == .renameModel, let existing, let name = request.name {
            var model = existing
            if CloudModelSecretSanitizer.hasPlaintextSecrets(in: existing) {
                model = CloudModelSecretSanitizer.sanitize(existing, existingSecret: secretStore.readModelSecret(for: existing), isInAppEdit: false).file
            }
            try write(FilesModelPayload.plist(model).updating(name: name, modifiedMs: request.createdMs), id: id, in: area)
        } else {
            var model = try FilesModelPayload(data: Data(contentsOf: payload)).updating(objectId: id, modifiedMs: request.createdMs)
            if case var .plist(file) = model, existing?.hasSecret == true || secretStore.readModelSecret(for: id) != nil {
                // Files never sees a key, so its file cannot say there is none.
                file.hasSecret = true
                model = .plist(file)
            }
            try write(model, id: id, in: area)
        }
        if let existing { secretStore.goOnWithOwnModelSecret(from: existing, to: request.createdMs) }
        return .done(path: nil, conversationId: nil)
    }

    private static func existingModel(at url: URL) throws -> CloudModelFile? {
        guard let data = try DataAreaFiles.readIfPresent(url) else { return nil }
        guard let model = (try? FilesModelPayload(data: data))?.decodedFile else { throw FilesChangeError.modelDamaged }
        return model
    }

    /// Puts a key the file still holds into the Keychain, and binds a key that is bound to no server yet to the ones in the
    /// file as it is now. A change of the endpoint or the model list in Files is then noticed, and the person is asked before the key goes there.
    private static func keepKey(of model: CloudModelFile, id: String, in secretStore: SecretStore) throws {
        let stored = secretStore.readModelSecret(for: model)
        let hasKey = CloudModelSecretSanitizer.hasPlaintextSecrets(in: model)
        guard hasKey || (stored != nil && (stored?.boundEndpointOrigin == nil || stored?.boundModelListOrigin == nil)) else { return }
        let sanitized = CloudModelSecretSanitizer.sanitize(model, existingSecret: stored, isInAppEdit: false)
        if hasKey, sanitized.hasUnsanitizableContent || CloudModelSecretSanitizer.hasPlaintextSecrets(in: sanitized.file) {
            throw FilesChangeError.modelKeepsKey
        }
        if sanitized.secretChanged { try secretStore.writeModelSecret(sanitized.secret, for: id) }
    }

    private static func write(_ model: FilesModelPayload, id: String, in area: any DataArea) throws {
        let data = try model.encoded()
        guard !CloudModelSecretSanitizer.hasPlaintextSecrets(in: data) else { throw FilesChangeError.plaintextSecrets }
        if case let .plist(file) = model {
            try SmallFileStore.save(file, in: area)
        } else {
            try DataAreaFiles.writeSmallFile(data, to: SmallFileKind.model.fileURL(in: area, id: id))
        }
    }

    // MARK: Subscription Models

    private static func changeSubscriptionModel(
        _ request: FilesRequest, payload: URL, in area: any DataArea, _ mayWrite: () throws -> Void,
    ) throws -> Outcome {
        guard let id = SmallFileKind.managedModel.parseFileName(request.path) else {
            throw FilesChangeError.invalidDocument("not a subscription model's file name")
        }
        let url = SmallFileKind.managedModel.fileURL(in: area, id: id)
        let isDeleted = SmallFileStore.hasDeletionMarker(id: id, kind: .managedModel, in: area)

        if request.action == .importSubscriptionModel, isDeleted {
            let newId = request.entryId
            let newURL = SmallFileKind.managedModel.fileURL(in: area, id: newId)
            if SmallFileStore.hasDeletionMarker(id: newId, kind: .managedModel, in: area) {
                return .superseded("the subscription model was deleted again")
            }
            if area.status(of: newURL) == .notDownloaded { return .waiting(newURL) }
            let path = SmallFileKind.managedModel.fileName(for: newId)
            if let here = try existingSubscriptionModel(at: newURL) {
                guard FilesManagedModelFile.isKnownProvider(here.provider) else {
                    throw FilesChangeError.invalidDocument("unknown subscription provider")
                }
                if here.effectiveModifiedMs >= request.createdMs {
                    return .done(path: path, conversationId: nil)
                }
            }
            let edited = try FilesManagedModelFile.edited(Data(contentsOf: payload))
            let updated = FilesManagedModelFile.updating(edited, objectId: newId, modifiedMs: request.createdMs)
            try mayWrite()
            try writeSubscriptionModel(updated, in: area)
            return .done(path: path, conversationId: nil)
        }
        if request.action == .deleteSubscriptionModel {
            if !isDeleted {
                switch area.status(of: url) {
                case .notDownloaded: return .waiting(url)
                case .missing: return .missing
                case .downloaded: break
                }
                do {
                    if let modified = try existingSubscriptionModel(at: url)?.effectiveModifiedMs, modified > request.createdMs {
                        return .superseded("the subscription model was changed after it was deleted in Files")
                    }
                } catch FilesChangeError.modelDamaged {}
            }
            try mayWrite()
            try SmallFileStore.delete(id: id, kind: .managedModel, in: area)
            return .done(path: nil, conversationId: nil)
        }
        if isDeleted { return .superseded("the subscription model was deleted") }
        if area.status(of: url) == .notDownloaded { return .waiting(url) }

        if let existing = try existingSubscriptionModel(at: url) {
            guard FilesManagedModelFile.isKnownProvider(existing.provider) else {
                throw FilesChangeError.invalidDocument("unknown subscription provider")
            }
            guard existing.effectiveModifiedMs < request.createdMs || request.createdMs == .max else {
                return .superseded("the subscription model here is as new, or newer")
            }
        }
        let edited = try FilesManagedModelFile.edited(Data(contentsOf: payload))
        let updated = FilesManagedModelFile.updating(edited, objectId: id, modifiedMs: request.createdMs)
        try mayWrite()
        try writeSubscriptionModel(updated, in: area)
        return .done(path: nil, conversationId: nil)
    }

    private static func existingSubscriptionModel(at url: URL) throws -> ManagedModelFile? {
        guard let data = try DataAreaFiles.readIfPresent(url) else { return nil }
        guard let file = try? ManagedModelFile.decode(from: data) else { throw FilesChangeError.modelDamaged }
        return file
    }

    private static func writeSubscriptionModel(_ file: ManagedModelFile, in area: any DataArea) throws {
        let data = try file.encode()
        guard !FilesManagedModelFile.hasCredentialKeys(in: data) else { throw FilesChangeError.plaintextSecrets }
        try SmallFileStore.save(file, in: area)
    }
}
