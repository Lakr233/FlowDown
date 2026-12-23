import Foundation

/// Carries out a request from Files on the archive, for everything but the delete of a conversation, which is FlowDown's
/// own (`ConversationManager`). Coordinated, on the item's queue, off the main thread. A request carried out twice changes
/// nothing the second time.
public enum FilesRequestArchive {
    public enum Outcome: Equatable, Sendable {
        /// The archive has it. `path`: where the item is, when that is not where Files put it (a restored conversation).
        case done(path: String?, conversationId: String?)
        /// The archive has something newer, or the item was deleted meanwhile: nothing changed, and nothing will.
        case superseded(String)
        /// Its item, or a marker about it, has to be downloaded first.
        case waiting(URL)
    }

    public static func carryOut(_ request: FilesRequest, payload: URL, in area: any DataArea, secretStore: SecretStore) throws -> Outcome {
        if area.access.isReadOnly { throw DataAreaError.readOnly(path: area.rootURL.path, formatVersion: nil) }
        switch request.action {
        case .editConversation: return try edit(request, payload: payload, in: area)
        case .renameConversation: return try rename(request, in: area)
        case .importConversation: return try importConversation(request, payload: payload, in: area)
        case .editModel, .renameModel, .importModel, .deleteModel:
            return try DataAreaQueue.smallFiles(.model).run("carry out a change from Files") {
                try changeModel(request, payload: payload, in: area, secretStore: secretStore)
            }
        case .deleteConversation: throw FilesChangeError.invalidDocument("a conversation is deleted by the app")
        }
    }

    // MARK: Conversations

    public enum Place: Equatable, Sendable {
        case here(URL)
        case notDownloaded(URL)
        /// `deletedAt`: when, by its marker.
        case missing(deletedAt: Int64?)
    }

    /// Where the request's conversation is now: at its path, or wherever its id is.
    public static func place(of request: FilesRequest, in area: any DataArea) -> Place {
        DataAreaItems.withoutMaterializing {
            let root = area.conversationsURL
            let id = request.conversationId?.lowercased()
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
            guard let id else { return .missing(deletedAt: nil) }
            if let package = FDConvStore.existingPackage(conversationId: id, root: root), let place = place(package) { return place }
            guard ConversationDeletion.isValidMarkerConversationId(id) else { return .missing(deletedAt: nil) }
            let marker = ConversationDeletion.markerURL(root: root, conversationId: id)
            return switch ConversationDeletion.marker(at: marker) {
            case let .deletedAt(ms)?: .missing(deletedAt: ms)
            case .notDownloaded?: .notDownloaded(marker)
            case nil: .missing(deletedAt: nil)
            }
        }
    }

    private static func edit(_ request: FilesRequest, payload: URL, in area: any DataArea) throws -> Outcome {
        let (_, contents, id) = try FilesConversationChange.contents(ofPackage: payload)
        return try DataAreaQueue.conversation(id).run("carry out an edit from Files") {
            var request = request
            request.conversationId = id
            let target: URL
            switch place(of: request, in: area) {
            case let .notDownloaded(url): return .waiting(url)
            case let .here(package): target = package
            case let .missing(deletedAt):
                if let deletedAt {
                    // Deleted on another device. As for any device that had not seen the delete, newer records keep it.
                    guard ConversationDeletion.hasRecords(after: deletedAt, in: contents) else { return .superseded("the conversation was deleted") }
                    try DataAreaFiles.remove(ConversationDeletion.markerURL(root: area.conversationsURL, conversationId: id))
                }
                target = area.conversationsURL.appendingPathComponent(request.path, isDirectory: true)
            }
            try DataAreaFiles.writing(target, options: .forMerging) { try FilesConversationChange.merge(payload, into: $0) }
            return done(target, id: id, request, in: area)
        }
    }

    private static func rename(_ request: FilesRequest, in area: any DataArea) throws -> Outcome {
        guard let title = request.name else { throw FilesChangeError.invalidDocument("a rename without a name") }
        let package: URL
        switch place(of: request, in: area) {
        case let .notDownloaded(url): return .waiting(url)
        case .missing(deletedAt: _?): return .superseded("the conversation was deleted")
        case .missing(deletedAt: nil): throw CocoaError(.fileNoSuchFile)
        case let .here(url): package = url
        }
        guard let id = request.conversationId?.lowercased() ?? FDConvStore.conversationId(ofPackage: package) else {
            throw FilesChangeError.invalidDocument("the conversation has no header")
        }
        return try DataAreaQueue.conversation(id).run("carry out a rename from Files") {
            _ = try DataAreaFiles.writing(ConversationPackage.jsonlURL(package: package)) {
                try FilesConversationChange.rename($0, to: title, atMs: request.createdMs, entryId: request.entryId)
            }
            return done(package, id: id, request, in: area)
        }
    }

    private static func importConversation(_ request: FilesRequest, payload: URL, in area: any DataArea) throws -> Outcome {
        let id = try FilesConversationChange.contents(ofPackage: payload).id
        return try DataAreaQueue.conversation(id).run("carry out an import from Files") {
            let step = try FilesConversationChange.importPackage(payload, root: area.conversationsURL, nowMs: request.createdMs) { target, write in
                try DataAreaFiles.writing(target, options: .forMerging, write)
            }
            switch step {
            case let .notDownloaded(url): return .waiting(url)
            case let .imported(imported): return done(imported.package, id: imported.conversationId, request, in: area)
            }
        }
    }

    private static func done(_ package: URL, id: String, _ request: FilesRequest, in area: any DataArea) -> Outcome {
        let path = FDConvStore.relativePath(ofPackage: package, root: area.conversationsURL)
        return .done(path: path == request.path ? nil : path, conversationId: id)
    }

    // MARK: Models

    private static func changeModel(_ request: FilesRequest, payload: URL, in area: any DataArea, secretStore: SecretStore) throws -> Outcome {
        guard let id = SmallFileKind.model.parseFileName(request.path) else { throw FilesChangeError.invalidDocument("not a model's file name") }
        let url = SmallFileKind.model.fileURL(in: area, id: id)
        let isDeleted = SmallFileStore.hasDeletionMarker(id: id, kind: .model, in: area)

        if request.action == .importModel, isDeleted {
            // A deleted model's file is removed for good, so this one gets an id of its own.
            let newId = request.entryId
            let model = try FilesModelPayload(data: Data(contentsOf: payload)).updating(objectId: newId, modifiedMs: request.createdMs)
            try write(model, id: newId, in: area)
            return .done(path: SmallFileKind.model.fileName(for: newId), conversationId: nil)
        }
        if request.action == .deleteModel {
            // Its modified time cannot be read before it is downloaded, and the marker decides anyway.
            if !isDeleted, area.status(of: url) == .downloaded, let modified = try? existingModel(at: url)?.effectiveModifiedMs, modified > request.createdMs {
                return .superseded("the model was changed after it was deleted in Files")
            }
            try SmallFileStore.delete(id: id, kind: .model, in: area, secretStore: secretStore)
            return .done(path: nil, conversationId: nil)
        }
        if isDeleted { return .superseded("the model was deleted") }
        if area.status(of: url) == .notDownloaded { return .waiting(url) }

        let existing = try existingModel(at: url)
        if let existing {
            // Also when this very change is what is there.
            guard existing.effectiveModifiedMs < request.createdMs else { return .superseded("the model here is as new, or newer") }
            try keepKey(of: existing, id: id, in: secretStore)
        } else if request.action == .renameModel {
            throw CocoaError(.fileNoSuchFile)
        }
        if request.action == .renameModel, let existing, let name = request.name {
            var model = existing
            if CloudModelSecretSanitizer.hasPlaintextSecrets(in: existing) {
                model = CloudModelSecretSanitizer.sanitize(existing, existingSecret: secretStore.readModelSecret(for: id), isInAppEdit: false).file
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
        return .done(path: nil, conversationId: nil)
    }

    private static func existingModel(at url: URL) throws -> CloudModelFile? {
        guard let data = try DataAreaFiles.readIfPresent(url) else { return nil }
        guard let model = (try? FilesModelPayload(data: data))?.decodedFile else { throw FilesChangeError.modelDamaged }
        return model
    }

    /// Puts a key the file still holds into the Keychain, and binds a key that is bound to no server yet to the one in the
    /// file as it is now. A change of the server in Files is then noticed, and the person is asked before the key goes there.
    private static func keepKey(of model: CloudModelFile, id: String, in secretStore: SecretStore) throws {
        let stored = secretStore.readModelSecret(for: id)
        let hasKey = CloudModelSecretSanitizer.hasPlaintextSecrets(in: model)
        guard hasKey || (stored != nil && stored?.boundEndpointOrigin == nil) else { return }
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
}
