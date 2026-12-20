import Combine
import Foundation
import os
import Storage

/// Live Keychain credential status for a cloud model or MCP server (never cached as missing).
enum SmallFileSecretStatus: Equatable, Sendable {
    /// Credential is present in Keychain, or no secret is expected (keyless model/server or pre-6.0 DB overlay).
    case available
    /// Data-area file marks `hasSecret == true`, and live Keychain lookup returned nil.
    case missingOnDevice
    /// Local Keychain write failure was recorded in `Local/secret-failures.json`, and live Keychain lookup returned nil.
    case saveFailed
}

/// Error thrown when attempting to send a request using a cloud model whose expected API key is absent from Keychain.
enum CloudModelSecretError: Error, LocalizedError, Equatable {
    case missingSecret(String)

    var errorDescription: String? {
        switch self {
        case let .missingSecret(message): message
        }
    }
}

/// Policy controlling how saving a small file updates Keychain credentials and `hasSecret`.
enum SmallFileSecretSavePolicy: Equatable, Sendable {
    /// Update Keychain and `LocalSecretFailures` from the object's secret fields and recompute `hasSecret`.
    case updateFromModel
    /// Preserve existing Keychain entries and `LocalSecretFailures` untouched, retaining `hasSecret` in the file.
    case preserveExisting(hasSecret: Bool)
}

/// Thread-safe data-area overlay state for `ModelManager` (step 3, commit 5).
final class CloudModelDataAreaBox: @unchecked Sendable {
    private struct State {
        var areaRootPath: String?
        /// Whether at least one `SmallFileStore.loadAll` has been adopted for `areaRootPath`.
        var hasCompletedInitialLoad = false
        /// Filenames of `.fdmodel` files currently downloading from iCloud.
        var downloadingFiles: [String] = []
        /// Lowercased objectId -> stripped `.fdmodel` record. Never caches missing Keychain secrets.
        var files: [String: CloudModelFile] = [:]
        /// Lowercased objectIds present in `Deleted/*.fdmodel`.
        var remoteDeletedIds: Set<String> = []
        /// Lowercased objectIds deleted locally while disk delete is in flight.
        var localDeletedIds: Set<String> = []
        /// Corrupt `.fdmodel` filenames with no valid conflict version.
        var unreadableFiles: [String] = []
        /// Lowercased objectId -> monotonic generation while an optimistic local write is in flight.
        var pendingWriteGeneration: [String: Int] = [:]
        var nextWriteGeneration = 0
        var secretStore: SecretStore = .shared
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var secretStore: SecretStore {
        get { state.withLock { $0.secretStore } }
        set { state.withLock { $0.secretStore = newValue } }
    }

    var unreadableFiles: [String] {
        state.withLock { $0.unreadableFiles }
    }

    var hasCompletedInitialLoad: Bool {
        state.withLock { $0.hasCompletedInitialLoad }
    }

    var downloadingFiles: [String] {
        state.withLock { $0.downloadingFiles }
    }

    func reset() {
        state.withLock { s in
            s.areaRootPath = nil
            s.hasCompletedInitialLoad = false
            s.downloadingFiles = []
            s.files = [:]
            s.remoteDeletedIds = []
            s.localDeletedIds = []
            s.unreadableFiles = []
            s.pendingWriteGeneration = [:]
        }
    }

    func syncAreaIfNeeded(_ area: (any DataArea)?) {
        let targetPath = area?.rootURL.standardizedFileURL.path
        state.withLock { s in
            guard s.areaRootPath != targetPath else { return }
            s.areaRootPath = targetPath
            s.hasCompletedInitialLoad = false
            s.downloadingFiles = []
            s.files = [:]
            s.remoteDeletedIds = []
            s.localDeletedIds = []
            s.unreadableFiles = []
            s.pendingWriteGeneration = [:]
        }
    }

    func adoptLoad(_ result: SmallFileLoadResult<CloudModelFile>, areaRootPath: String) {
        state.withLock { s in
            if s.areaRootPath != areaRootPath {
                s.areaRootPath = areaRootPath
                s.files = [:]
                s.remoteDeletedIds = []
                s.localDeletedIds = []
                s.pendingWriteGeneration = [:]
            }
            s.hasCompletedInitialLoad = true
            s.downloadingFiles = result.downloadingFiles
            s.remoteDeletedIds = result.deletedIds
            s.unreadableFiles = result.unreadableFiles
            // Clear local pending deletes once reflected on disk or removed.
            for id in Array(s.localDeletedIds) where result.deletedIds.contains(id) {
                s.localDeletedIds.remove(id)
            }
            var next: [String: CloudModelFile] = [:]
            for item in result.items {
                let key = item.objectId.lowercased()
                guard !s.remoteDeletedIds.contains(key), !s.localDeletedIds.contains(key) else { continue }
                if s.pendingWriteGeneration[key] != nil, let optimistic = s.files[key] {
                    next[key] = optimistic
                } else {
                    next[key] = item
                }
            }
            // Keep locally created/edited models whose background disk write has not been scanned yet.
            for (key, _) in s.pendingWriteGeneration where next[key] == nil && !s.remoteDeletedIds.contains(key) && !s.localDeletedIds.contains(key) {
                if let optimistic = s.files[key] { next[key] = optimistic }
            }
            s.files = next
        }
    }

    func shouldDeferDefaultModelReset(for id: String, areaRootPath: String?) -> Bool {
        let key = id.lowercased()
        return state.withLock { s in
            guard let areaRootPath, s.areaRootPath == areaRootPath else {
                return true
            }
            if !s.hasCompletedInitialLoad {
                return true
            }
            if !s.downloadingFiles.isEmpty {
                return !s.remoteDeletedIds.contains(key)
            }
            return false
        }
    }

    func snapshot(forAreaPath areaRootPath: String?) -> (files: [String: CloudModelFile], deletedIds: Set<String>) {
        state.withLock { s in
            if let areaRootPath, s.areaRootPath != areaRootPath {
                return ([:], [])
            }
            return (s.files, s.remoteDeletedIds.union(s.localDeletedIds))
        }
    }

    func file(for id: String, areaRootPath: String?) -> (file: CloudModelFile?, isDeleted: Bool) {
        let key = id.lowercased()
        return state.withLock { s in
            if let areaRootPath, s.areaRootPath != areaRootPath {
                return (nil, false)
            }
            if s.remoteDeletedIds.contains(key) || s.localDeletedIds.contains(key) {
                return (nil, true)
            }
            return (s.files[key], false)
        }
    }

    func recordOptimisticWrite(_ file: CloudModelFile, areaRootPath: String?) -> Int {
        let key = file.objectId.lowercased()
        return state.withLock { s in
            if let areaRootPath, s.areaRootPath != areaRootPath {
                s.areaRootPath = areaRootPath
                s.hasCompletedInitialLoad = false
                s.downloadingFiles = []
                s.files = [:]
                s.remoteDeletedIds = []
                s.localDeletedIds = []
                s.unreadableFiles = []
                s.pendingWriteGeneration = [:]
            }
            s.remoteDeletedIds.remove(key)
            s.localDeletedIds.remove(key)
            s.files[key] = file
            s.nextWriteGeneration += 1
            let token = s.nextWriteGeneration
            s.pendingWriteGeneration[key] = token
            return token
        }
    }

    func clearPendingWrite(id: String, generation: Int) {
        let key = id.lowercased()
        state.withLock { s in
            if s.pendingWriteGeneration[key] == generation {
                s.pendingWriteGeneration.removeValue(forKey: key)
            }
        }
    }

    func recordOptimisticDelete(id: String, areaRootPath: String?) {
        let key = id.lowercased()
        state.withLock { s in
            if let areaRootPath, s.areaRootPath != areaRootPath {
                s.areaRootPath = areaRootPath
                s.hasCompletedInitialLoad = false
                s.downloadingFiles = []
                s.files = [:]
                s.remoteDeletedIds = []
                s.localDeletedIds = []
                s.unreadableFiles = []
                s.pendingWriteGeneration = [:]
            }
            s.files.removeValue(forKey: key)
            s.pendingWriteGeneration.removeValue(forKey: key)
            s.localDeletedIds.insert(key)
        }
    }

    func clearOptimisticDelete(id: String) {
        let key = id.lowercased()
        state.withLock { s in
            _ = s.localDeletedIds.remove(key)
        }
    }

    func existingModifiedMs(for id: String) -> Int64? {
        let key = id.lowercased()
        return state.withLock { $0.files[key]?.effectiveModifiedMs }
    }
}

extension ModelManager {
    /// Active data area for cloud models when `KWWKPathSwitch` is on (nil when switch off or non-data-area test dir).
    var dataAreaForCloudModels: (any DataArea)? {
        guard ConversationSessionManager.usesConversationFile() else { return nil }
        if let active = SmallFilesCoordinator.shared.activeArea {
            return active
        }
        guard let root = FDConvSession.packageRootWithoutWaiting() else { return nil }
        return DataAreaRegistry.area(containing: root)
    }

    /// Whether cloud model CRUD routes through `Models/*.fdmodel` + iCloud Keychain instead of `sdb`.
    /// On 6.0, `.unavailable` or read-only `sdb` also routes here so mutations never fall back to writable `sdb` (Ato 5846 H1).
    var usesDataAreaForCloudModels: Bool {
        dataAreaForCloudModels != nil
            || (ConversationSessionManager.usesConversationFile()
                && (FDConvSession.rootState() == .opening
                    || FDConvSession.rootState() == .unavailable
                    || legacyDB.isReadOnly))
    }

    /// Keychain secrets store used by `ModelManager` (injectable for fake-Keychain testing).
    var secretStore: SecretStore {
        get { cloudDataArea.secretStore }
        set { cloudDataArea.secretStore = newValue }
    }

    /// Count of corrupt `.fdmodel` files with no valid conflict version (for Settings warning).
    var unreadableCloudModelCount: Int { cloudDataArea.unreadableFiles.count }

    /// Filenames of corrupt `.fdmodel` files with no valid conflict version.
    var unreadableCloudModelFiles: [String] { cloudDataArea.unreadableFiles }

    func resetDataAreaState() {
        cloudDataArea.reset()
        cloudModels.send(scanCloudModels())
        secretStateChangedPublisher.send(())
    }

    func adoptDataAreaLoad(_ result: SmallFileLoadResult<CloudModelFile>, for area: any DataArea) {
        cloudDataArea.adoptLoad(result, areaRootPath: area.rootURL.standardizedFileURL.path)
        cloudModels.send(scanCloudModels())
        secretStateChangedPublisher.send(())
    }

    /// Prevents cold-launch or in-flight iCloud `.fdmodel` downloads from clearing the user's 6.0 default model.
    func shouldDeferDefaultModelReset(for identifier: ModelIdentifier) -> Bool {
        guard usesDataAreaForCloudModels else { return false }
        let area = dataAreaForCloudModels
        cloudDataArea.syncAreaIfNeeded(area)
        return cloudDataArea.shouldDeferDefaultModelReset(
            for: identifier,
            areaRootPath: area?.rootURL.standardizedFileURL.path,
        )
    }

    /// Re-reads Keychain live on app foreground so newly synced secrets clear missing-key notices immediately.
    func refreshSecretsOnForeground() {
        guard usesDataAreaForCloudModels else { return }
        cloudModels.send(scanCloudModels())
        secretStateChangedPublisher.send(())
    }

    /// Live Keychain status check for `identifier`. NEVER caches a missing secret.
    func cloudModelSecretStatus(for identifier: CloudModelIdentifier) -> SmallFileSecretStatus {
        guard usesDataAreaForCloudModels else { return .available }
        let area = dataAreaForCloudModels
        cloudDataArea.syncAreaIfNeeded(area)
        let lookup = cloudDataArea.file(for: identifier, areaRootPath: area?.rootURL.standardizedFileURL.path)
        guard !lookup.isDeleted, let file = lookup.file else {
            return .available
        }

        if let secret = secretStore.readModelSecret(for: file.objectId), !secret.isEmpty {
            if let area {
                let failureFile = LocalSecretFailures.fileURL(for: area)
                if LocalSecretFailures.hasFailure(kind: .model, id: file.objectId, in: failureFile) {
                    DataAreaQueue.smallFiles(.model).enqueue {
                        try? LocalSecretFailures.clearFailure(kind: .model, id: file.objectId, in: failureFile)
                    }
                }
            }
            return .available
        }

        if let area, LocalSecretFailures.hasFailure(kind: .model, id: file.objectId, in: LocalSecretFailures.fileURL(for: area)) {
            return .saveFailed
        }
        if file.hasSecret == true {
            return .missingOnDevice
        }
        return .available
    }

    func isMissingSecret(forCloudModel identifier: CloudModelIdentifier) -> Bool {
        cloudModelSecretStatus(for: identifier) != .available
    }

    /// Plain localized status shown when a model's expected API key is missing on this device (nil when available or keyless).
    func missingSecretMessage(forCloudModel identifier: CloudModelIdentifier) -> String? {
        switch cloudModelSecretStatus(for: identifier) {
        case .available:
            nil
        case .missingOnDevice:
            String(localized: "API key is not on this device yet.")
        case .saveFailed:
            String(localized: "Please re-enter the API key.")
        }
    }

    /// Live Keychain guard invoked immediately before sending any request for `identifier`.
    /// Refuses sending with empty credentials when a secret is expected and live Keychain returns nil.
    func ensureCloudModelSecretAvailable(for identifier: ModelIdentifier) throws {
        if let message = missingSecretMessage(forCloudModel: identifier) {
            throw CloudModelSecretError.missingSecret(message)
        }
    }

    /// Hydrates a cloud model with live Keychain credentials when backed by a data-area `.fdmodel`.
    func hydratedCloudModel(_ model: CloudModel) -> CloudModel {
        guard usesDataAreaForCloudModels else { return model }
        return cloudModel(identifier: model.id) ?? model
    }

    /// Encodes a cloud model for explicit user export (`.fdmodel` XML plist), hydrating `token` and `headers` live
    /// from Keychain so exported files preserve user credentials.
    func exportCloudModelData(identifier: CloudModelIdentifier) throws -> Data {
        guard let model = cloudModel(identifier: identifier) else {
            throw NSError.localized(String(localized: "Model not found."), domain: "ModelExport")
        }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .xml
        return try encoder.encode(model)
    }

    // MARK: Data-Area CRUD (Zero Writes To `sdb`)

    func scanCloudModelsInDataArea() -> [CloudModel] {
        let area = dataAreaForCloudModels
        cloudDataArea.syncAreaIfNeeded(area)
        let snapshot = cloudDataArea.snapshot(forAreaPath: area?.rootURL.standardizedFileURL.path)
        let store = secretStore

        var mergedByLowerId: [String: CloudModel] = [:]
        // Pre-6.0 DB overlay (retired once Phase 1 small-file migration completes for `area`; Ato 5817 item 2).
        if DataAreaMigrationCoordinator.shared.shouldOverlayLegacySmallFiles(for: area) {
            for row in legacyDB.cloudModelList() {
                let key = row.objectId.lowercased()
                guard !key.isEmpty, !snapshot.deletedIds.contains(key) else { continue }
                mergedByLowerId[key] = row
            }
        }
        // Data-area `.fdmodel` files override DB rows by objectId and hydrate live from Keychain.
        for (key, file) in snapshot.files where !snapshot.deletedIds.contains(key) {
            let liveSecret = store.readModelSecret(for: file.objectId)
            mergedByLowerId[key] = file.makeCloudModel(secret: liveSecret)
        }
        return mergedByLowerId.values.sorted {
            if $0.model_identifier != $1.model_identifier { return $0.model_identifier < $1.model_identifier }
            return $0.objectId < $1.objectId
        }
    }

    func cloudModelInDataArea(identifier: CloudModelIdentifier) -> CloudModel? {
        let area = dataAreaForCloudModels
        cloudDataArea.syncAreaIfNeeded(area)
        let lookup = cloudDataArea.file(for: identifier, areaRootPath: area?.rootURL.standardizedFileURL.path)
        guard !lookup.isDeleted else { return nil }
        if let file = lookup.file {
            let liveSecret = secretStore.readModelSecret(for: file.objectId)
            if let liveSecret, !liveSecret.isEmpty, let area {
                let failureFile = LocalSecretFailures.fileURL(for: area)
                if LocalSecretFailures.hasFailure(kind: .model, id: file.objectId, in: failureFile) {
                    DataAreaQueue.smallFiles(.model).enqueue {
                        try? LocalSecretFailures.clearFailure(kind: .model, id: file.objectId, in: failureFile)
                    }
                }
            }
            return file.makeCloudModel(secret: liveSecret)
        }
        guard DataAreaMigrationCoordinator.shared.shouldOverlayLegacySmallFiles(for: area) else { return nil }
        return legacyDB.cloudModel(with: identifier)
    }

    func saveCloudModelInDataArea(
        _ model: CloudModel,
        secretPolicy: SmallFileSecretSavePolicy = .updateFromModel,
    ) {
        model.repairEmptyObjectIdIfNeeded()
        let area = dataAreaForCloudModels
        guard area?.access.isReadOnly != true else { return }
        if area == nil, FDConvSession.rootState() != .opening {
            Logger.model.errorFile("[SmallFiles] refusing cloud model write for \(model.objectId): data area is unavailable")
            return
        }
        cloudDataArea.syncAreaIfNeeded(area)

        let now = dateProvider()
        let nowMs = ConversationTimestamp.milliseconds(of: now)
        let previousMs = cloudDataArea.existingModifiedMs(for: model.objectId)
        let modifiedMs = previousMs.map { max($0 + 1, nowMs) } ?? nowMs
        model.markModified(now)
        model.update(\.removed, to: false)

        let expectsSecret: Bool
        let secretPayload: ModelSecret?
        let shouldUpdateKeychain: Bool
        switch secretPolicy {
        case .updateFromModel:
            expectsSecret = CloudModel.expectsSecret(token: model.token, headers: model.headers)
            secretPayload = (model.token.isEmpty && model.headers.isEmpty)
                ? nil
                : ModelSecret(token: model.token, headers: model.headers)
            shouldUpdateKeychain = true
        case let .preserveExisting(preservedHasSecret):
            expectsSecret = preservedHasSecret
            secretPayload = nil
            shouldUpdateKeychain = false
        }

        let store = secretStore
        // When the data area is already resolved (and confirmed writable above), persist Keychain synchronously so
        // immediate reads see the updated credentials; while still `.opening`, wait until targetArea is verified writable.
        if shouldUpdateKeychain, let area {
            var keychainWriteFailed = false
            do {
                try store.writeModelSecret(secretPayload, for: model.objectId)
            } catch {
                keychainWriteFailed = expectsSecret
                Logger.model.errorFile("[SmallFiles] failed to write Keychain secret for model \(model.objectId): \(error)")
            }

            let failureFile = LocalSecretFailures.fileURL(for: area)
            if keychainWriteFailed {
                try? LocalSecretFailures.recordFailure(kind: .model, id: model.objectId, in: failureFile, now: now)
            } else {
                try? LocalSecretFailures.clearFailure(kind: .model, id: model.objectId, in: failureFile)
            }
        }

        let file = CloudModelFile(cloudModel: model, modifiedMs: modifiedMs, hasSecret: expectsSecret, stripSecrets: true)
        let writeGen = cloudDataArea.recordOptimisticWrite(file, areaRootPath: area?.rootURL.standardizedFileURL.path)
        cloudModels.send(scanCloudModels())
        secretStateChangedPublisher.send(())

        let capturedArea = area
        let modelId = file.objectId
        let box = cloudDataArea
        final class WeakModelManager: @unchecked Sendable {
            weak var value: ModelManager?
            init(_ value: ModelManager) { self.value = value }
        }
        let weakManager = WeakModelManager(self)
        DataAreaQueue.smallFiles(.model).enqueue {
            defer { box.clearPendingWrite(id: modelId, generation: writeGen) }
            let targetArea: (any DataArea)? = capturedArea ?? (try? FDConvSession.packageRoot()).flatMap {
                DataAreaRegistry.area(containing: $0)
            }
            guard let targetArea, DataAreaRegistry.area(containing: targetArea.rootURL) === targetArea else {
                box.clearPendingWrite(id: modelId, generation: writeGen)
                DispatchQueue.main.async {
                    guard let manager = weakManager.value else { return }
                    manager.cloudModels.send(manager.scanCloudModels())
                    manager.secretStateChangedPublisher.send(())
                }
                return
            }
            if targetArea.access.isReadOnly {
                Logger.model.errorFile("[SmallFiles] refusing save of \(modelId).fdmodel into read-only data area")
                box.clearPendingWrite(id: modelId, generation: writeGen)
                let refreshed = SmallFileStore.loadAll(CloudModelFile.self, in: targetArea)
                DispatchQueue.main.async {
                    weakManager.value?.adoptDataAreaLoad(refreshed, for: targetArea)
                }
                return
            }
            if capturedArea == nil, shouldUpdateKeychain {
                var keychainWriteFailed = false
                do {
                    try store.writeModelSecret(secretPayload, for: modelId)
                } catch {
                    keychainWriteFailed = expectsSecret
                    Logger.model.errorFile("[SmallFiles] failed to write Keychain secret for model \(modelId): \(error)")
                }
                let failureFile = LocalSecretFailures.fileURL(for: targetArea)
                if keychainWriteFailed {
                    try? LocalSecretFailures.recordFailure(kind: .model, id: modelId, in: failureFile, now: now)
                } else {
                    try? LocalSecretFailures.clearFailure(kind: .model, id: modelId, in: failureFile)
                }
            }
            do {
                try SmallFileStore.save(file, in: targetArea)
                if capturedArea == nil, shouldUpdateKeychain {
                    DispatchQueue.main.async {
                        guard let manager = weakManager.value else { return }
                        manager.cloudModels.send(manager.scanCloudModels())
                        manager.secretStateChangedPublisher.send(())
                    }
                }
            } catch {
                Logger.model.errorFile("[SmallFiles] cannot save \(modelId).fdmodel: \(error)")
                box.clearPendingWrite(id: modelId, generation: writeGen)
                let refreshed = SmallFileStore.loadAll(CloudModelFile.self, in: targetArea)
                DispatchQueue.main.async {
                    weakManager.value?.adoptDataAreaLoad(refreshed, for: targetArea)
                }
            }
        }
    }

    func editCloudModelInDataArea(
        identifier: CloudModelIdentifier,
        updatesSecrets: Bool = false,
        block: @escaping (inout CloudModel) -> Void,
    ) {
        let area = dataAreaForCloudModels
        guard area?.access.isReadOnly != true else { return }
        if area == nil, FDConvSession.rootState() != .opening {
            Logger.model.errorFile("[SmallFiles] refusing cloud model edit for \(identifier): data area is unavailable")
            return
        }
        cloudDataArea.syncAreaIfNeeded(area)
        let lookup = cloudDataArea.file(for: identifier, areaRootPath: area?.rootURL.standardizedFileURL.path)
        guard !lookup.isDeleted else { return }

        let existing: CloudModel
        let liveSecret: ModelSecret?
        if let file = lookup.file {
            liveSecret = secretStore.readModelSecret(for: file.objectId)
            if let liveSecret, !liveSecret.isEmpty, let area {
                let failureFile = LocalSecretFailures.fileURL(for: area)
                if LocalSecretFailures.hasFailure(kind: .model, id: file.objectId, in: failureFile) {
                    DataAreaQueue.smallFiles(.model).enqueue {
                        try? LocalSecretFailures.clearFailure(kind: .model, id: file.objectId, in: failureFile)
                    }
                }
            }
            existing = file.makeCloudModel(secret: liveSecret)
        } else {
            guard DataAreaMigrationCoordinator.shared.shouldOverlayLegacySmallFiles(for: area),
                  let row = legacyDB.cloudModel(with: identifier)
            else { return }
            liveSecret = nil
            existing = row
        }

        var editable = existing.clone()
        block(&editable)

        let sameObjectId = editable.objectId.lowercased() == existing.objectId.lowercased()
        let secretFieldsChanged = editable.token != existing.token || editable.headers != existing.headers
        let secretPolicy: SmallFileSecretSavePolicy
        if sameObjectId, !updatesSecrets, !secretFieldsChanged, let existingFile = lookup.file {
            let hasLocalFailure: Bool = if let area {
                LocalSecretFailures.hasFailure(kind: .model, id: existing.objectId, in: LocalSecretFailures.fileURL(for: area))
            } else {
                false
            }
            let liveKeychainMissing = liveSecret == nil || liveSecret?.isEmpty == true
            if liveKeychainMissing {
                secretPolicy = .preserveExisting(hasSecret: existingFile.hasSecret == true || hasLocalFailure)
            } else {
                secretPolicy = .preserveExisting(hasSecret: CloudModel.expectsSecret(token: editable.token, headers: editable.headers))
            }
        } else {
            secretPolicy = .updateFromModel
        }

        saveCloudModelInDataArea(editable, secretPolicy: secretPolicy)
    }

    func removeCloudModelInDataArea(identifier: CloudModelIdentifier) {
        let area = dataAreaForCloudModels
        guard area?.access.isReadOnly != true else { return }
        if area == nil, FDConvSession.rootState() != .opening {
            Logger.model.errorFile("[SmallFiles] refusing cloud model delete for \(identifier): data area is unavailable")
            return
        }
        cloudDataArea.syncAreaIfNeeded(area)
        cloudDataArea.recordOptimisticDelete(id: identifier, areaRootPath: area?.rootURL.standardizedFileURL.path)
        cloudModels.send(scanCloudModels())
        secretStateChangedPublisher.send(())

        let capturedArea = area
        let store = secretStore
        let box = cloudDataArea
        final class WeakModelManager: @unchecked Sendable {
            weak var value: ModelManager?
            init(_ value: ModelManager) { self.value = value }
        }
        let weakManager = WeakModelManager(self)
        DataAreaQueue.smallFiles(.model).enqueue {
            let targetArea: (any DataArea)? = capturedArea ?? (try? FDConvSession.packageRoot()).flatMap {
                DataAreaRegistry.area(containing: $0)
            }
            guard let targetArea, DataAreaRegistry.area(containing: targetArea.rootURL) === targetArea else {
                box.clearOptimisticDelete(id: identifier)
                DispatchQueue.main.async {
                    guard let manager = weakManager.value else { return }
                    manager.cloudModels.send(manager.scanCloudModels())
                    manager.secretStateChangedPublisher.send(())
                }
                return
            }
            if targetArea.access.isReadOnly {
                Logger.model.errorFile("[SmallFiles] refusing delete of \(identifier).fdmodel in read-only data area")
                box.clearOptimisticDelete(id: identifier)
                let refreshed = SmallFileStore.loadAll(CloudModelFile.self, in: targetArea)
                DispatchQueue.main.async {
                    weakManager.value?.adoptDataAreaLoad(refreshed, for: targetArea)
                }
                return
            }
            do {
                try SmallFileStore.delete(id: identifier, kind: .model, in: targetArea, secretStore: store)
            } catch {
                Logger.model.errorFile("[SmallFiles] cannot delete \(identifier).fdmodel: \(error)")
                box.clearOptimisticDelete(id: identifier)
                let refreshed = SmallFileStore.loadAll(CloudModelFile.self, in: targetArea)
                DispatchQueue.main.async {
                    weakManager.value?.adoptDataAreaLoad(refreshed, for: targetArea)
                }
            }
        }
    }

    /// Awaits all pending off-main `.fdmodel` writes/deletes (for tests).
    func waitForPendingCloudModelWrites() async {
        _ = try? await DataAreaQueue.smallFiles(.model).perform {}
    }
}
