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

/// Describes an external edit that moved a cloud model's endpoint, or its model list, away from its Keychain-bound origin.
struct CloudModelOriginMismatch: Equatable, Sendable {
    let modelId: String
    let address: CloudModelSecretSanitizer.OriginMismatch.Address
    let expectedOrigin: String
    let actualOrigin: String?
}

/// Error thrown when attempting to send a request using a cloud model whose expected API key is absent from Keychain
/// or whose endpoint origin was modified outside FlowDown without user confirmation.
enum CloudModelSecretError: Error, LocalizedError, Equatable {
    case missingSecret(String)
    case endpointOriginChanged(expectedOrigin: String, actualOrigin: String?, message: String)

    var errorDescription: String? {
        switch self {
        case let .missingSecret(message): message
        case let .endpointOriginChanged(_, _, message): message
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
        /// Lowercased objectIds whose loaded `.fdmodel` endpoint origin differed from the Keychain-bound origin.
        var endpointOriginMismatchIds: Set<String> = []
        var secretStore: SecretStore = .shared
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let syncLog = SmallFileSyncLog()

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

    var trackedEndpointOriginMismatchIds: Set<String> {
        state.withLock { $0.endpointOriginMismatchIds }
    }

    func setEndpointOriginMismatchIds(_ ids: Set<String>) {
        state.withLock { $0.endpointOriginMismatchIds = ids }
    }

    func updateEndpointOriginMismatch(id: String, isMismatched: Bool) {
        let key = id.lowercased()
        state.withLock { s in
            if isMismatched {
                s.endpointOriginMismatchIds.insert(key)
            } else {
                s.endpointOriginMismatchIds.remove(key)
            }
        }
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
            s.endpointOriginMismatchIds = []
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
            s.endpointOriginMismatchIds = []
        }
    }

    /// Whether adopting `result` would change nothing.
    func holds(_ result: SmallFileLoadResult<CloudModelFile>, areaRootPath: String) -> Bool {
        let files = Dictionary(
            result.items.filter { !result.deletedIds.contains($0.objectId.lowercased()) }.map { ($0.objectId.lowercased(), $0) },
            uniquingKeysWith: { $1 },
        )
        return state.withLock { s in
            guard s.areaRootPath == areaRootPath, s.hasCompletedInitialLoad, s.pendingWriteGeneration.isEmpty, s.localDeletedIds.isEmpty else { return false }
            return s.files == files && s.remoteDeletedIds == result.deletedIds && s.unreadableFiles == result.unreadableFiles
                && s.downloadingFiles == result.downloadingFiles
        }
    }

    func adoptLoad(_ result: SmallFileLoadResult<CloudModelFile>, areaRootPath: String) {
        syncLog.note(result, areaRootPath: areaRootPath)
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
            // Only a deletion marker says it is gone: files can be away for a while (sync off, another account).
            guard let areaRootPath, s.areaRootPath == areaRootPath else {
                return true
            }
            return !s.remoteDeletedIds.contains(key)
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

    /// For a write that is done. A load that read the files before it may still be on its way to the main thread, and would
    /// take the item away again: the write counts as pending until that one is adopted.
    func clearPendingWriteAfterEarlierLoads(id: String, generation: Int) {
        DispatchQueue.main.async { self.clearPendingWrite(id: id, generation: generation) }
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
    /// Active data area for cloud models.
    var dataAreaForCloudModels: (any DataArea)? {
        if let active = SmallFilesCoordinator.shared.activeArea {
            return active
        }
        guard let root = FDConvSession.packageRootWithoutWaiting() else { return nil }
        return DataAreaRegistry.area(containing: root)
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
        let store = secretStore
        let isReadOnly = area.access.isReadOnly
        let failureFile = LocalSecretFailures.fileURL(for: area)
        let areaPath = area.rootURL.standardizedFileURL.path
        let now = dateProvider()

        var adoptedItems: [CloudModelFile] = []
        adoptedItems.reserveCapacity(result.items.count)
        var rewriteFiles: [CloudModelFile] = []
        var mismatchIds: Set<String> = []

        for item in result.items {
            let key = item.objectId.lowercased()
            guard !result.deletedIds.contains(key) else { continue }

            let existingSecret = store.readModelSecret(for: item)
            let sanitized = CloudModelSecretSanitizer.sanitize(item, existingSecret: existingSecret, isInAppEdit: false)

            if CloudModelSecretSanitizer.hasPlaintextSecrets(in: item) {
                if isReadOnly || sanitized.hasUnsanitizableContent || !sanitized.didExtractSecrets {
                    // Read-only area or unsanitizable content: keep intact in memory and on disk.
                    // Because `hasPlaintextSecrets` stays true, File Provider never hands out its key.
                    if sanitized.endpointOriginChanged { mismatchIds.insert(key) }
                    adoptedItems.append(item)
                    continue
                }

                // Write extracted secrets to Keychain FIRST; rewrite `.fdmodel` clean ONLY after Keychain succeeds.
                do {
                    try store.writeModelSecret(sanitized.secret, for: item.objectId)
                    try? LocalSecretFailures.clearFailure(kind: .model, id: item.objectId, in: failureFile)
                    if sanitized.endpointOriginChanged { mismatchIds.insert(key) }
                    adoptedItems.append(sanitized.file)
                    rewriteFiles.append(sanitized.file)
                } catch {
                    try? LocalSecretFailures.recordFailure(kind: .model, id: item.objectId, in: failureFile, now: now)
                    Logger.model.errorFile("[SmallFiles] Keychain write failed while sanitizing loaded model \(item.objectId); keeping file intact: \(error.logCode)")
                    if sanitized.endpointOriginChanged { mismatchIds.insert(key) }
                    adoptedItems.append(item)
                }
            } else {
                // Clean on disk: on first load of a legacy Keychain entry without a bound origin, trust once and bind.
                if !isReadOnly,
                   let existingSecret,
                   existingSecret.boundEndpointOrigin == nil || existingSecret.boundModelListOrigin == nil,
                   sanitized.secretChanged,
                   let boundSecret = sanitized.secret,
                   boundSecret.boundEndpointOrigin != nil
                {
                    try? store.writeModelSecret(boundSecret, for: item.objectId)
                }
                let restored = CloudModelSecretSanitizer.restore(
                    file: item,
                    secret: sanitized.secret ?? existingSecret,
                    allowUnboundOrigin: false,
                )
                if restored.originMismatch {
                    mismatchIds.insert(key)
                }
                adoptedItems.append(item)
            }
        }

        var adoptedResult = result
        adoptedResult.items = adoptedItems
        cloudDataArea.adoptLoad(adoptedResult, areaRootPath: areaPath)
        cloudDataArea.setEndpointOriginMismatchIds(mismatchIds)

        // Rewrite sanitized `.fdmodel` files cleanly off-main so coordinated I/O never touches the main thread.
        if !rewriteFiles.isEmpty, !isReadOnly {
            let box = cloudDataArea
            for cleanFile in rewriteFiles {
                let gen = box.recordOptimisticWrite(cleanFile, areaRootPath: areaPath)
                let modelId = cleanFile.objectId
                DataAreaQueue.smallFiles(.model).enqueue {
                    defer { box.clearPendingWriteAfterEarlierLoads(id: modelId, generation: gen) }
                    guard DataAreaRegistry.area(containing: area.rootURL) === area, !area.access.isReadOnly else {
                        return
                    }
                    do {
                        try SmallFileStore.save(cleanFile, in: area)
                    } catch {
                        Logger.model.errorFile("[SmallFiles] cannot rewrite sanitized \(modelId).fdmodel: \(error.logCode)")
                    }
                }
            }
        }

        cloudModels.send(scanCloudModels())
        secretStateChangedPublisher.send(())
        LaunchLoadCoordinator.shared.finish(.models)
    }

    /// Keeps the user's default model until its deletion marker was seen.
    func shouldDeferDefaultModelReset(for identifier: ModelIdentifier) -> Bool {
        if SubscriptionModels.isSubscriptionModel(identifier) { return waitsForSubscriptionModel(identifier) }
        let area = dataAreaForCloudModels
        cloudDataArea.syncAreaIfNeeded(area)
        return cloudDataArea.shouldDeferDefaultModelReset(
            for: identifier,
            areaRootPath: area?.rootURL.standardizedFileURL.path,
        )
    }

    /// Whether the models published are what `result` and the Keychain say now: each key is read once, off the main thread.
    func shows(_ result: SmallFileLoadResult<CloudModelFile>, for area: any DataArea) -> Bool {
        guard cloudDataArea.holds(result, areaRootPath: area.rootURL.standardizedFileURL.path) else { return false }
        let store = secretStore
        let shown = Dictionary(cloudModels.value.map { ($0.objectId.lowercased(), $0) }, uniquingKeysWith: { $1 })
        return result.items.allSatisfy { item in
            let key = item.objectId.lowercased()
            guard !result.deletedIds.contains(key) else { return true }
            guard !CloudModelSecretSanitizer.hasPlaintextSecrets(in: item), let model = shown[key] else { return false }
            return CloudModelSecretSanitizer.restore(file: item, secret: store.readModelSecret(for: item), allowUnboundOrigin: false).model == model
        }
    }

    /// Re-reads Keychain live on app foreground so newly synced secrets clear missing-key notices immediately.
    func refreshSecretsOnForeground() {
        cloudModels.send(scanCloudModels())
        secretStateChangedPublisher.send(())
    }

    /// Live Keychain status check for `identifier`. NEVER caches a missing secret.
    func cloudModelSecretStatus(for identifier: CloudModelIdentifier) -> SmallFileSecretStatus {
        if SubscriptionModels.isSubscriptionModel(identifier) { return subscriptionProblem(forModel: identifier) == nil ? .available : .missingOnDevice }
        let area = dataAreaForCloudModels
        cloudDataArea.syncAreaIfNeeded(area)
        let lookup = cloudDataArea.file(for: identifier, areaRootPath: area?.rootURL.standardizedFileURL.path)
        guard !lookup.isDeleted, let file = lookup.file else {
            return .available
        }

        let secret = secretStore.readModelSecret(for: file)
        let isIncomplete = CloudModelSecretSanitizer.lacksSecret(for: file, in: secret)
        if let secret, !secret.isEmpty, secret.waitsForKey != true || secret.expectsSecret, !isIncomplete {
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
        if file.hasSecret == true || isIncomplete {
            return .missingOnDevice
        }
        return .available
    }

    static func originMismatchMessage(for address: CloudModelSecretSanitizer.OriginMismatch.Address) -> String {
        switch address {
        case .endpoint:
            String(localized: "Model endpoint changed outside FlowDown. Confirm the new endpoint before sending your authorization token.")
        case .modelList:
            String(localized: "Model list address changed outside FlowDown. Confirm the new address before sending your authorization token.")
        }
    }

    /// Live set of lowercased cloud model IDs whose `.fdmodel` endpoint origin differs from their Keychain-bound origin.
    var endpointOriginMismatchModelIds: Set<String> {
        let area = dataAreaForCloudModels
        cloudDataArea.syncAreaIfNeeded(area)
        let snapshot = cloudDataArea.snapshot(forAreaPath: area?.rootURL.standardizedFileURL.path)
        let store = secretStore
        var mismatched: Set<String> = []
        for (key, file) in snapshot.files where !snapshot.deletedIds.contains(key) {
            let liveSecret = store.readModelSecret(for: file)
            let restored = CloudModelSecretSanitizer.restore(file: file, secret: liveSecret, allowUnboundOrigin: false)
            if restored.originMismatch {
                mismatched.insert(key)
            }
        }
        cloudDataArea.setEndpointOriginMismatchIds(mismatched)
        return mismatched
    }

    /// Live endpoint-origin mismatch details for `identifier`, or `nil` when bound origin matches or no secret is bound.
    func endpointOriginMismatch(for identifier: CloudModelIdentifier) -> CloudModelOriginMismatch? {
        let area = dataAreaForCloudModels
        cloudDataArea.syncAreaIfNeeded(area)
        let lookup = cloudDataArea.file(for: identifier, areaRootPath: area?.rootURL.standardizedFileURL.path)
        guard !lookup.isDeleted, let file = lookup.file else { return nil }
        let liveSecret = secretStore.readModelSecret(for: file)
        let mismatch = CloudModelSecretSanitizer.originMismatch(of: file, secret: liveSecret)
        cloudDataArea.updateEndpointOriginMismatch(id: file.objectId, isMismatched: mismatch != nil)
        return mismatch.map {
            CloudModelOriginMismatch(modelId: file.objectId, address: $0.address, expectedOrigin: $0.expectedOrigin, actualOrigin: $0.actualOrigin)
        }
    }

    func hasEndpointOriginMismatch(forCloudModel identifier: CloudModelIdentifier) -> Bool {
        endpointOriginMismatch(for: identifier) != nil
    }

    /// Confirms the address of `mismatch`, which the person was shown, and re-binds the model's Keychain secret to it.
    /// Does nothing when the file changed again meanwhile: that address was not shown.
    func confirmEndpointOriginChange(_ mismatch: CloudModelOriginMismatch, for identifier: CloudModelIdentifier) throws {
        guard endpointOriginMismatch(for: identifier) == mismatch else { return }
        let area = dataAreaForCloudModels
        cloudDataArea.syncAreaIfNeeded(area)
        let lookup = cloudDataArea.file(for: identifier, areaRootPath: area?.rootURL.standardizedFileURL.path)
        guard !lookup.isDeleted, let file = lookup.file else { return }
        guard let stored = secretStore.readModelSecret(for: file), !stored.isEmpty else { return }
        let liveSecret = CloudModelSecretSanitizer.confirmingOrigin(of: file, secret: stored)
        try secretStore.writeModelSecret(liveSecret, for: file.objectId)
        if let area {
            try? LocalSecretFailures.clearFailure(kind: .model, id: file.objectId, in: LocalSecretFailures.fileURL(for: area))
        }
        _ = endpointOriginMismatch(for: identifier)
        cloudModels.send(scanCloudModels())
        secretStateChangedPublisher.send(())
    }

    func isMissingSecret(forCloudModel identifier: CloudModelIdentifier) -> Bool {
        cloudModelSecretStatus(for: identifier) != .available || hasEndpointOriginMismatch(forCloudModel: identifier)
    }

    /// Plain localized status shown when a model's expected API key is missing on this device or blocked by an
    /// unconfirmed external endpoint origin change (nil when available or keyless).
    func missingSecretMessage(forCloudModel identifier: CloudModelIdentifier) -> String? {
        if SubscriptionModels.isSubscriptionModel(identifier) { return subscriptionProblem(forModel: identifier)?.errorDescription }
        if let mismatch = endpointOriginMismatch(for: identifier) {
            return Self.originMismatchMessage(for: mismatch.address)
        }
        switch cloudModelSecretStatus(for: identifier) {
        case .available:
            return nil
        case .missingOnDevice:
            return String(localized: "The authorization token is not on this device yet.")
        case .saveFailed:
            return String(localized: "Please re-enter the authorization token.")
        }
    }

    /// Live Keychain guard invoked immediately before sending any request for `identifier`.
    /// Refuses sending with empty credentials when a secret is expected or when the endpoint origin changed externally.
    func ensureCloudModelSecretAvailable(for identifier: ModelIdentifier) throws {
        if let problem = subscriptionProblem(forModel: identifier) { throw problem }
        if let mismatch = endpointOriginMismatch(for: identifier) {
            throw CloudModelSecretError.endpointOriginChanged(
                expectedOrigin: mismatch.expectedOrigin,
                actualOrigin: mismatch.actualOrigin,
                message: Self.originMismatchMessage(for: mismatch.address),
            )
        }
        if let message = missingSecretMessage(forCloudModel: identifier) {
            throw CloudModelSecretError.missingSecret(message)
        }
    }

    /// Hydrates a cloud model with live Keychain credentials when backed by a data-area `.fdmodel`.
    func hydratedCloudModel(_ model: CloudModel) -> CloudModel {
        cloudModel(identifier: model.id) ?? model
    }

    /// Encodes a cloud model for explicit user export (`.fdmodel` XML plist), hydrating `token` and `headers` live
    /// from Keychain so exported files preserve user credentials.
    func exportCloudModelData(identifier: CloudModelIdentifier) throws -> Data {
        guard let model = cloudModel(identifier: identifier), !SubscriptionModels.isSubscriptionModel(model.id) else {
            throw NSError.localized(String(localized: "Model not found."), domain: "ModelExport")
        }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .xml
        return try encoder.encode(model)
    }

    // MARK: Data-Area CRUD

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
        // Data-area `.fdmodel` files override DB rows by objectId and hydrate live from Keychain (enforcing origin binding).
        var mismatchedIds: Set<String> = []
        for (key, file) in snapshot.files where !snapshot.deletedIds.contains(key) {
            let liveSecret = store.readModelSecret(for: file)
            let restored = CloudModelSecretSanitizer.restore(file: file, secret: liveSecret, allowUnboundOrigin: false)
            if restored.originMismatch { mismatchedIds.insert(key) }
            mergedByLowerId[key] = restored.model
        }
        cloudDataArea.setEndpointOriginMismatchIds(mismatchedIds)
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
            let liveSecret = secretStore.readModelSecret(for: file)
            if let liveSecret, !liveSecret.isEmpty, let area {
                let failureFile = LocalSecretFailures.fileURL(for: area)
                if LocalSecretFailures.hasFailure(kind: .model, id: file.objectId, in: failureFile) {
                    DataAreaQueue.smallFiles(.model).enqueue {
                        try? LocalSecretFailures.clearFailure(kind: .model, id: file.objectId, in: failureFile)
                    }
                }
            }
            let restored = CloudModelSecretSanitizer.restore(file: file, secret: liveSecret, allowUnboundOrigin: false)
            cloudDataArea.updateEndpointOriginMismatch(id: file.objectId, isMismatched: restored.originMismatch)
            return restored.model
        }
        guard DataAreaMigrationCoordinator.shared.shouldOverlayLegacySmallFiles(for: area) else { return nil }
        return legacyDB.cloudModel(with: identifier)
    }

    /// A subscription's model has no file of its own: what is known of it is in its account's file, which only the account
    /// store writes.
    private func refusesWriting(_ identifier: CloudModelIdentifier) -> Bool {
        guard SubscriptionModels.isSubscriptionModel(identifier) else { return false }
        Logger.model.errorFile("[SmallFiles] refusing to write \(identifier) as a cloud model: it belongs to a subscription")
        return true
    }

    func saveCloudModelInDataArea(
        _ model: CloudModel,
        secretPolicy: SmallFileSecretSavePolicy = .updateFromModel,
        replacing row: CloudModelFile? = nil,
        waitsForKey: Bool = false,
    ) {
        model.repairEmptyObjectIdIfNeeded()
        guard !refusesWriting(model.objectId) else { return }
        let area = dataAreaForCloudModels
        guard area?.access.isReadOnly != true else { return }
        if area == nil, FDConvSession.rootState() != .opening {
            Logger.model.errorFile("[SmallFiles] refusing cloud model write for \(model.objectId): data area is unavailable")
            return
        }
        cloudDataArea.syncAreaIfNeeded(area)

        let areaPath = area?.rootURL.standardizedFileURL.path
        let existingLookup = cloudDataArea.file(for: model.objectId, areaRootPath: areaPath)
        let existingFile = existingLookup.isDeleted ? nil : existingLookup.file

        let now = dateProvider()
        let nowMs = ConversationTimestamp.milliseconds(of: now)
        let previousMs = cloudDataArea.existingModifiedMs(for: model.objectId)
        let modifiedMs = previousMs.map { max(ConversationTimestamp.after($0), nowMs) } ?? nowMs
        model.markModified(now)
        model.update(\.removed, to: false)

        let rawFile = CloudModelFile(cloudModel: model, modifiedMs: modifiedMs, hasSecret: nil, stripSecrets: false)
        let store = secretStore
        // The secret in use is the one that goes with the version that is replaced.
        let replaced = existingFile ?? row ?? rawFile

        let file: CloudModelFile
        let expectsSecret: Bool
        let secretPayload: ModelSecret?
        let shouldUpdateKeychain: Bool
        let hasUnsanitizableContent: Bool

        switch secretPolicy {
        case .updateFromModel where waitsForKey:
            // The entry for all devices has the key, and is not here to be changed. Only what was entered here is known.
            let sanitized = CloudModelSecretSanitizer.sanitize(rawFile, isInAppEdit: true)
            var cleaned = sanitized.file
            cleaned.hasSecret = true
            do {
                if var entered = sanitized.secret {
                    (entered.keptForMs, entered.waitsForKey) = (modifiedMs, true)
                    try store.writeModelSecret(entered, for: model.objectId)
                } else {
                    try store.deleteLocalFallbackModelSecret(for: model.objectId)
                }
            } catch {
                Logger.model.errorFile("[SmallFiles] cannot keep what was entered for model \(model.objectId): \(error.logCode)")
                secretStateChangedPublisher.send(())
                return
            }
            file = cleaned
            secretPayload = nil
            expectsSecret = true
            shouldUpdateKeychain = false
            hasUnsanitizableContent = sanitized.hasUnsanitizableContent
        case .updateFromModel:
            let existingSecret = store.readModelSecret(for: replaced)
            let sanitized = CloudModelSecretSanitizer.sanitize(rawFile, existingSecret: existingSecret, isInAppEdit: true)
            let saved = sanitized.secret ?? (existingSecret?.keptForMs == nil ? nil : ModelSecret())
            secretPayload = saved.flatMap { existingSecret?.goingOn(with: $0, from: replaced.effectiveModifiedMs, to: modifiedMs) } ?? sanitized.secret
            var cleaned = sanitized.file
            // The other devices have one.
            if secretPayload?.isKeyLeftBlank == true { cleaned.hasSecret = true }
            file = cleaned
            expectsSecret = cleaned.hasSecret == true
            shouldUpdateKeychain = true
            hasUnsanitizableContent = sanitized.hasUnsanitizableContent
        case let .preserveExisting(preservedHasSecret):
            let sanitized = CloudModelSecretSanitizer.sanitize(rawFile, existingSecret: nil, isInAppEdit: false)
            if sanitized.didExtractSecrets {
                // Plaintext credentials were introduced during an edit: never write them to disk; move to Keychain.
                let existingSecret = store.readModelSecret(for: replaced)
                let merged = CloudModelSecretSanitizer.sanitize(rawFile, existingSecret: existingSecret, isInAppEdit: false)
                // An edit in the app: bound to the addresses as they are now, unless the person has yet to be asked about them.
                var mergedSecret = merged.secret
                if mergedSecret?.expectsSecret == true, CloudModelSecretSanitizer.originMismatch(of: replaced, secret: existingSecret) == nil {
                    let origin = CloudModelSecretSanitizer.normalizedEndpointOrigin(of: merged.file.endpoint)
                    mergedSecret?.boundEndpointOrigin = origin
                    mergedSecret?.boundModelListOrigin = CloudModelSecretSanitizer.trustedModelListOrigin(of: merged.file, endpointOrigin: origin)
                }
                if let saved = mergedSecret, let own = existingSecret?.goingOn(with: saved, from: replaced.effectiveModifiedMs, to: modifiedMs) {
                    mergedSecret = own
                }
                secretPayload = mergedSecret
                expectsSecret = merged.file.hasSecret == true || preservedHasSecret
                // The headers every model has are moved too: without a key beside them, there still is one on the other devices.
                var preservedFile = merged.file
                preservedFile.hasSecret = expectsSecret
                file = preservedFile
                // An unchanged secret is not written again: that could replace a newer one another device just saved.
                shouldUpdateKeychain = mergedSecret != existingSecret
                hasUnsanitizableContent = merged.hasUnsanitizableContent
            } else {
                var preservedFile = sanitized.file
                preservedFile.hasSecret = preservedHasSecret
                file = preservedFile
                secretPayload = nil
                expectsSecret = preservedHasSecret
                shouldUpdateKeychain = false
                store.goOnWithOwnModelSecret(from: replaced, to: modifiedMs)
                hasUnsanitizableContent = sanitized.hasUnsanitizableContent
            }
        }

        // Write Keychain FIRST when the data area is already resolved (and confirmed writable above).
        // If Keychain write fails on an existing model, NEVER overwrite/destroy the user's existing config!
        if shouldUpdateKeychain, let area {
            var keychainWriteFailed = false
            do {
                try store.writeModelSecret(secretPayload, for: model.objectId)
            } catch {
                keychainWriteFailed = expectsSecret || (secretPayload != nil)
                Logger.model.errorFile("[SmallFiles] failed to write Keychain secret for model \(model.objectId): \(error.logCode)")
            }

            let failureFile = LocalSecretFailures.fileURL(for: area)
            if keychainWriteFailed {
                try? LocalSecretFailures.recordFailure(kind: .model, id: model.objectId, in: failureFile, now: now)
                if existingFile != nil || hasUnsanitizableContent {
                    secretStateChangedPublisher.send(())
                    return
                }
            } else {
                try? LocalSecretFailures.clearFailure(kind: .model, id: model.objectId, in: failureFile)
                let mismatch = CloudModelSecretSanitizer.originMismatch(of: file, secret: secretPayload)
                cloudDataArea.updateEndpointOriginMismatch(id: model.objectId, isMismatched: mismatch != nil)
            }
        }

        let writeGen = cloudDataArea.recordOptimisticWrite(file, areaRootPath: areaPath)
        cloudModels.send(scanCloudModels())
        secretStateChangedPublisher.send(())

        let capturedArea = area
        let modelId = file.objectId
        let hadExistingFile = existingFile != nil
        let box = cloudDataArea
        final class WeakModelManager: @unchecked Sendable {
            weak var value: ModelManager?
            init(_ value: ModelManager) { self.value = value }
        }
        let weakManager = WeakModelManager(self)
        DataAreaQueue.smallFiles(.model).enqueue {
            defer { box.clearPendingWriteAfterEarlierLoads(id: modelId, generation: writeGen) }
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
                    keychainWriteFailed = expectsSecret || (secretPayload != nil)
                    Logger.model.errorFile("[SmallFiles] failed to write Keychain secret for model \(modelId): \(error.logCode)")
                }
                let failureFile = LocalSecretFailures.fileURL(for: targetArea)
                if keychainWriteFailed {
                    try? LocalSecretFailures.recordFailure(kind: .model, id: modelId, in: failureFile, now: now)
                    if hadExistingFile || hasUnsanitizableContent {
                        box.clearPendingWrite(id: modelId, generation: writeGen)
                        let refreshed = SmallFileStore.loadAll(CloudModelFile.self, in: targetArea)
                        DispatchQueue.main.async {
                            weakManager.value?.adoptDataAreaLoad(refreshed, for: targetArea)
                        }
                        return
                    }
                } else {
                    try? LocalSecretFailures.clearFailure(kind: .model, id: modelId, in: failureFile)
                    box.updateEndpointOriginMismatch(id: modelId, isMismatched: false)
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
                Logger.model.errorFile("[SmallFiles] cannot save \(modelId).fdmodel: \(error.logCode)")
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
        guard !refusesWriting(identifier) else { return }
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
        let hadOriginMismatch: Bool
        var replacedRow: CloudModelFile?
        if let file = lookup.file {
            liveSecret = secretStore.readModelSecret(for: file)
            if let liveSecret, !liveSecret.isEmpty, let area {
                let failureFile = LocalSecretFailures.fileURL(for: area)
                if LocalSecretFailures.hasFailure(kind: .model, id: file.objectId, in: failureFile) {
                    DataAreaQueue.smallFiles(.model).enqueue {
                        try? LocalSecretFailures.clearFailure(kind: .model, id: file.objectId, in: failureFile)
                    }
                }
            }
            let restored = CloudModelSecretSanitizer.restore(file: file, secret: liveSecret, allowUnboundOrigin: false)
            existing = restored.model
            hadOriginMismatch = restored.originMismatch
        } else {
            guard DataAreaMigrationCoordinator.shared.shouldOverlayLegacySmallFiles(for: area),
                  let row = legacyDB.cloudModel(with: identifier)
            else { return }
            liveSecret = nil
            existing = row
            var file = CloudModelFile(cloudModel: row, stripSecrets: false)
            // Only the token and the headers were looked at.
            file.hasSecret = nil
            // Another device's key may be stored already.
            _ = try? secretStore.keepModelSecretBesideAnother(of: file)
            replacedRow = file
            hadOriginMismatch = false
        }

        var editable = existing.clone()
        block(&editable)

        let sameObjectId = editable.objectId.lowercased() == existing.objectId.lowercased()
        let tokenOrHeadersChanged = editable.token != existing.token || editable.headers != existing.headers
        let endpointOrBodyChanged = editable.endpoint != existing.endpoint
            || editable.model_list_endpoint != existing.model_list_endpoint
            || editable.bodyFields != existing.bodyFields
        let secretFieldsChanged = tokenOrHeadersChanged || endpointOrBodyChanged
        let editableHasPlaintext = CloudModelSecretSanitizer.hasPlaintextSecrets(
            in: CloudModelFile(cloudModel: editable, stripSecrets: false),
        )

        // The key is another device's, and was not entered here: what is written now would take its place everywhere.
        let waitsForKey = {
            guard sameObjectId, let file = lookup.file, file.hasSecret == true, !hadOriginMismatch, editable.token.isEmpty,
                  liveSecret?.isEmpty != false || (liveSecret?.waitsForKey == true && liveSecret?.token.isEmpty == true)
            else { return false }
            return area.map { LocalSecretFailures.hasFailure(kind: .model, id: file.objectId, in: LocalSecretFailures.fileURL(for: $0)) } != true
        }()

        let secretPolicy: SmallFileSecretSavePolicy
        if waitsForKey {
            let hasEntered = editableHasPlaintext || !editable.headers.isEmpty || liveSecret?.isEmpty == false
            secretPolicy = secretFieldsChanged && hasEntered ? .updateFromModel : .preserveExisting(hasSecret: true)
        } else if sameObjectId, hadOriginMismatch, editable.token.isEmpty {
            // The key was withheld, not taken away: it stays, and so does the question about the address.
            secretPolicy = .preserveExisting(hasSecret: lookup.file?.hasSecret == true || liveSecret?.expectsSecret == true)
        } else if !sameObjectId || updatesSecrets {
            secretPolicy = .updateFromModel
        } else if let existingFile = lookup.file {
            let hasLocalFailure: Bool = if let area {
                LocalSecretFailures.hasFailure(kind: .model, id: existing.objectId, in: LocalSecretFailures.fileURL(for: area))
            } else {
                false
            }
            let liveKeychainMissing = liveSecret == nil || liveSecret?.isEmpty == true
            if !secretFieldsChanged {
                if liveKeychainMissing {
                    secretPolicy = .preserveExisting(hasSecret: existingFile.hasSecret == true || hasLocalFailure)
                } else {
                    secretPolicy = .preserveExisting(hasSecret: liveSecret?.expectsSecret == true || liveSecret?.isKeyLeftBlank == true)
                }
            } else if liveKeychainMissing, !tokenOrHeadersChanged, !editableHasPlaintext {
                // Editing endpoint/body without pasting secrets on a device before Keychain arrived: keep remote Keychain intact.
                secretPolicy = .preserveExisting(hasSecret: existingFile.hasSecret == true || hasLocalFailure)
            } else {
                secretPolicy = .updateFromModel
            }
        } else {
            secretPolicy = .updateFromModel
        }

        saveCloudModelInDataArea(editable, secretPolicy: secretPolicy, replacing: replacedRow, waitsForKey: waitsForKey)
    }

    func removeCloudModelInDataArea(identifier: CloudModelIdentifier) {
        guard !refusesWriting(identifier) else { return }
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
                DispatchQueue.main.async {
                    weakManager.value?.clearDefaultModel(ifDeleted: identifier)
                }
            } catch {
                Logger.model.errorFile("[SmallFiles] cannot delete \(identifier).fdmodel: \(error.logCode)")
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
