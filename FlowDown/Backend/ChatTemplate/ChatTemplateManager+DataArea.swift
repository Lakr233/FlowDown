import Foundation
import OrderedCollections
import os
import Storage

/// Thread-safe data-area overlay state for `ChatTemplateManager` (step 3, commit 5).
final class ChatTemplateDataAreaBox: @unchecked Sendable {
    private struct State {
        var areaRootPath: String?
        /// Whether at least one `SmallFileStore.loadAll` has been adopted for `areaRootPath`.
        var hasCompletedInitialLoad = false
        /// Lowercased UUID string -> `.fdtemplate` file record.
        var files: [String: ChatTemplateFile] = [:]
        /// Lowercased UUID strings present in `Deleted/*.fdtemplate`.
        var remoteDeletedIds: Set<String> = []
        /// Lowercased UUID strings deleted locally while disk delete is in flight.
        var localDeletedIds: Set<String> = []
        /// Corrupt `.fdtemplate` filenames with no valid conflict version.
        var unreadableFiles: [String] = []
        /// Filenames of `.fdtemplate` files currently downloading from iCloud.
        var downloadingFiles: [String] = []
        /// Lowercased UUID string -> monotonic generation while a local write is in flight.
        var pendingWriteGeneration: [String: Int] = [:]
        var nextWriteGeneration = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let syncLog = SmallFileSyncLog()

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
            s.files = [:]
            s.remoteDeletedIds = []
            s.localDeletedIds = []
            s.unreadableFiles = []
            s.downloadingFiles = []
            s.pendingWriteGeneration = [:]
        }
    }

    func syncAreaIfNeeded(_ area: (any DataArea)?) {
        let targetPath = area?.rootURL.standardizedFileURL.path
        state.withLock { s in
            guard s.areaRootPath != targetPath else { return }
            s.areaRootPath = targetPath
            s.hasCompletedInitialLoad = false
            s.files = [:]
            s.remoteDeletedIds = []
            s.localDeletedIds = []
            s.unreadableFiles = []
            s.downloadingFiles = []
            s.pendingWriteGeneration = [:]
        }
    }

    func adoptLoad(_ result: SmallFileLoadResult<ChatTemplateFile>, areaRootPath: String) {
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
            s.remoteDeletedIds = result.deletedIds
            s.unreadableFiles = result.unreadableFiles
            s.downloadingFiles = result.downloadingFiles
            for id in Array(s.localDeletedIds) where result.deletedIds.contains(id) {
                s.localDeletedIds.remove(id)
            }
            var next: [String: ChatTemplateFile] = [:]
            for item in result.items {
                let key = item.id.uuidString.lowercased()
                guard !s.remoteDeletedIds.contains(key), !s.localDeletedIds.contains(key) else { continue }
                if s.pendingWriteGeneration[key] != nil, let optimistic = s.files[key] {
                    next[key] = optimistic
                } else {
                    next[key] = item
                }
            }
            for (key, _) in s.pendingWriteGeneration where next[key] == nil && !s.remoteDeletedIds.contains(key) && !s.localDeletedIds.contains(key) {
                if let optimistic = s.files[key] { next[key] = optimistic }
            }
            s.files = next
        }
    }

    func snapshot(forAreaPath areaRootPath: String?) -> (files: [String: ChatTemplateFile], deletedIds: Set<String>) {
        state.withLock { s in
            if let areaRootPath, s.areaRootPath != areaRootPath {
                return ([:], [])
            }
            return (s.files, s.remoteDeletedIds.union(s.localDeletedIds))
        }
    }

    func file(for id: UUID, areaRootPath: String?) -> ChatTemplateFile? {
        let key = id.uuidString.lowercased()
        return state.withLock { s in
            if let areaRootPath, s.areaRootPath != areaRootPath { return nil }
            guard !s.remoteDeletedIds.contains(key), !s.localDeletedIds.contains(key) else { return nil }
            return s.files[key]
        }
    }

    func recordOptimisticWrites(_ files: [ChatTemplateFile], areaRootPath: String?) -> [String: Int] {
        state.withLock { s in
            if let areaRootPath, s.areaRootPath != areaRootPath {
                s.areaRootPath = areaRootPath
                s.files = [:]
                s.remoteDeletedIds = []
                s.localDeletedIds = []
                s.unreadableFiles = []
                s.pendingWriteGeneration = [:]
            }
            var tokens: [String: Int] = [:]
            for file in files {
                let key = file.id.uuidString.lowercased()
                s.remoteDeletedIds.remove(key)
                s.localDeletedIds.remove(key)
                s.files[key] = file
                s.nextWriteGeneration += 1
                let token = s.nextWriteGeneration
                s.pendingWriteGeneration[key] = token
                tokens[key] = token
            }
            return tokens
        }
    }

    /// For writes that are done, as `CloudModelDataAreaBox` does it: a load from before them may still be on its way.
    func clearPendingWritesAfterEarlierLoads(_ tokens: [String: Int]) {
        DispatchQueue.main.async { self.clearPendingWrites(tokens) }
    }

    func clearPendingWrites(_ tokens: [String: Int]) {
        state.withLock { s in
            for (key, token) in tokens where s.pendingWriteGeneration[key] == token {
                s.pendingWriteGeneration.removeValue(forKey: key)
            }
        }
    }

    func recordOptimisticDelete(id: UUID, areaRootPath: String?) {
        let key = id.uuidString.lowercased()
        state.withLock { s in
            if let areaRootPath, s.areaRootPath != areaRootPath {
                s.areaRootPath = areaRootPath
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

    func clearOptimisticDelete(id: UUID) {
        let key = id.uuidString.lowercased()
        state.withLock { s in
            _ = s.localDeletedIds.remove(key)
        }
    }
}

extension ChatTemplateManager {
    /// Active data area for chat templates.
    var dataAreaForTemplates: (any DataArea)? {
        if let active = SmallFilesCoordinator.shared.activeArea {
            return active
        }
        guard let root = FDConvSession.packageRootWithoutWaiting() else { return nil }
        return DataAreaRegistry.area(containing: root)
    }

    /// Count of corrupt `.fdtemplate` files with no valid conflict version.
    var unreadableTemplateCount: Int { templateDataArea.unreadableFiles.count }

    /// Filenames of corrupt `.fdtemplate` files with no valid conflict version.
    var unreadableTemplateFiles: [String] { templateDataArea.unreadableFiles }

    func resetDataAreaState() {
        templateDataArea.reset()
        reloadFromStorage()
    }

    func adoptDataAreaLoad(_ result: SmallFileLoadResult<ChatTemplateFile>, for area: any DataArea) {
        templateDataArea.adoptLoad(result, areaRootPath: area.rootURL.standardizedFileURL.path)
        reloadFromStorage()
    }

    // MARK: Data-Area CRUD

    private func mergedTemplateFilesInDataArea() -> [ChatTemplateFile] {
        let area = dataAreaForTemplates
        templateDataArea.syncAreaIfNeeded(area)
        let snapshot = templateDataArea.snapshot(forAreaPath: area?.rootURL.standardizedFileURL.path)

        var mergedByLowerId: [String: ChatTemplateFile] = [:]
        // Pre-6.0 DB overlay (retired once Phase 1 small-file migration completes for `area`; Ato 5817 item 2).
        if DataAreaMigrationCoordinator.shared.shouldOverlayLegacySmallFiles(for: area) {
            for record in legacyDB.templateList() {
                let key = record.objectId.lowercased()
                guard !snapshot.deletedIds.contains(key), let uuid = UUID(uuidString: record.objectId) else { continue }
                mergedByLowerId[key] = ChatTemplateFile(
                    id: uuid,
                    name: record.name,
                    avatar: record.avatar,
                    prompt: record.prompt,
                    inheritApplicationPrompt: record.inheritApplicationPrompt,
                    deviceId: record.deviceId,
                    sortIndex: Int(record.sortIndex.rounded()),
                    creation: record.creation,
                    modified: record.modified,
                    modifiedMs: ConversationTimestamp.milliseconds(of: record.modified),
                )
            }
        }
        // Data-area `.fdtemplate` files override DB rows by UUID.
        for (key, file) in snapshot.files where !snapshot.deletedIds.contains(key) {
            mergedByLowerId[key] = file
        }
        return mergedByLowerId.values.sorted { lhs, rhs in
            let ls = lhs.sortIndex ?? Int.max
            let rs = rhs.sortIndex ?? Int.max
            if ls != rs { return ls < rs }
            let lc = lhs.creation ?? .distantFuture
            let rc = rhs.creation ?? .distantFuture
            if lc != rc { return lc < rc }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }

    func reloadFromDataArea() {
        let items = mergedTemplateFilesInDataArea().map { file in
            ChatTemplate(
                id: file.id,
                name: file.name,
                avatar: file.avatar,
                prompt: file.prompt,
                inheritApplicationPrompt: file.inheritApplicationPrompt,
            )
        }
        replaceTemplates(OrderedDictionary(uniqueKeysWithValues: items.map { ($0.id, $0) }))
        Logger.model.infoFile("loaded \(templates.count) chat templates from data area")
    }

    func addTemplateInDataArea(_ template: ChatTemplate) {
        let area = dataAreaForTemplates
        guard area?.access.isReadOnly != true else { return }
        if area == nil, FDConvSession.rootState() != .opening {
            Logger.model.errorFile("[SmallFiles] refusing chat template add for \(template.id): data area is unavailable")
            return
        }
        let existing = mergedTemplateFilesInDataArea()
        let lastSort = existing.compactMap(\.sortIndex).max() ?? -1
        // A file can say the largest number there is.
        let nextSort = lastSort == .max ? lastSort : lastSort + 1
        let now = Date.now
        let file = ChatTemplateFile(
            id: template.id,
            name: template.name,
            avatar: template.avatar,
            prompt: template.prompt,
            inheritApplicationPrompt: template.inheritApplicationPrompt,
            deviceId: Storage.deviceId,
            sortIndex: nextSort,
            creation: now,
            modified: now,
            modifiedMs: ConversationTimestamp.milliseconds(of: now),
        )
        persistTemplateFilesInDataArea([file])
    }

    func updateTemplateInDataArea(_ template: ChatTemplate) {
        let area = dataAreaForTemplates
        guard area?.access.isReadOnly != true else { return }
        if area == nil, FDConvSession.rootState() != .opening {
            Logger.model.errorFile("[SmallFiles] refusing chat template update for \(template.id): data area is unavailable")
            return
        }
        let existingAll = mergedTemplateFilesInDataArea()
        let key = template.id.uuidString.lowercased()
        guard let existing = existingAll.first(where: { $0.id.uuidString.lowercased() == key }) else {
            addTemplateInDataArea(template)
            return
        }
        let now = Date.now
        let nowMs = ConversationTimestamp.milliseconds(of: now)
        let modifiedMs = max(ConversationTimestamp.after(existing.effectiveModifiedMs), nowMs)
        let file = ChatTemplateFile(
            id: template.id,
            name: template.name,
            avatar: template.avatar,
            prompt: template.prompt,
            inheritApplicationPrompt: template.inheritApplicationPrompt,
            deviceId: existing.deviceId ?? Storage.deviceId,
            sortIndex: existing.sortIndex,
            creation: existing.creation ?? now,
            modified: now,
            modifiedMs: modifiedMs,
        )
        persistTemplateFilesInDataArea([file])
    }

    func removeTemplateInDataArea(for itemIdentifier: ChatTemplate.ID) {
        let area = dataAreaForTemplates
        guard area?.access.isReadOnly != true else { return }
        if area == nil, FDConvSession.rootState() != .opening {
            Logger.model.errorFile("[SmallFiles] refusing chat template delete for \(itemIdentifier): data area is unavailable")
            return
        }
        templateDataArea.syncAreaIfNeeded(area)
        templateDataArea.recordOptimisticDelete(id: itemIdentifier, areaRootPath: area?.rootURL.standardizedFileURL.path)
        reloadFromStorage()

        let capturedArea = area
        let idString = itemIdentifier.uuidString
        let box = templateDataArea
        final class WeakChatTemplateManager: @unchecked Sendable {
            weak var value: ChatTemplateManager?
            init(_ value: ChatTemplateManager) { self.value = value }
        }
        let weakManager = WeakChatTemplateManager(self)
        DataAreaQueue.smallFiles(.template).enqueue {
            let targetArea: (any DataArea)? = capturedArea ?? (try? FDConvSession.packageRoot()).flatMap {
                DataAreaRegistry.area(containing: $0)
            }
            guard let targetArea, DataAreaRegistry.area(containing: targetArea.rootURL) === targetArea else {
                box.clearOptimisticDelete(id: itemIdentifier)
                DispatchQueue.main.async {
                    weakManager.value?.reloadFromStorage()
                }
                return
            }
            if targetArea.access.isReadOnly {
                Logger.model.errorFile("[SmallFiles] refusing delete of \(idString).fdtemplate in read-only data area")
                box.clearOptimisticDelete(id: itemIdentifier)
                let refreshed = SmallFileStore.loadAll(ChatTemplateFile.self, in: targetArea)
                DispatchQueue.main.async {
                    weakManager.value?.adoptDataAreaLoad(refreshed, for: targetArea)
                }
                return
            }
            do {
                try SmallFileStore.delete(id: idString, kind: .template, in: targetArea)
            } catch {
                Logger.model.errorFile("[SmallFiles] cannot delete \(idString).fdtemplate: \(error.logCode)")
                box.clearOptimisticDelete(id: itemIdentifier)
                let refreshed = SmallFileStore.loadAll(ChatTemplateFile.self, in: targetArea)
                DispatchQueue.main.async {
                    weakManager.value?.adoptDataAreaLoad(refreshed, for: targetArea)
                }
            }
        }
    }

    func reorderTemplatesInDataArea(_ orderedIDs: [ChatTemplate.ID]) {
        guard !orderedIDs.isEmpty else { return }
        let area = dataAreaForTemplates
        guard area?.access.isReadOnly != true else { return }
        if area == nil, FDConvSession.rootState() != .opening {
            Logger.model.errorFile("[SmallFiles] refusing chat template reorder: data area is unavailable")
            return
        }
        templateDataArea.syncAreaIfNeeded(area)
        let areaRootPath = area?.rootURL.standardizedFileURL.path

        let merged = mergedTemplateFilesInDataArea()
        let byId = Dictionary(uniqueKeysWithValues: merged.map { ($0.id, $0) })
        let now = Date.now
        let nowMs = ConversationTimestamp.milliseconds(of: now)

        var changed: [ChatTemplateFile] = []
        for (index, id) in orderedIDs.enumerated() {
            guard var file = byId[id] else { continue }
            let alreadyOnDisk = templateDataArea.file(for: id, areaRootPath: areaRootPath) != nil
            guard file.sortIndex != index || !alreadyOnDisk else { continue }
            let nextMs = max(ConversationTimestamp.after(file.effectiveModifiedMs), nowMs)
            file.sortIndex = index
            file.deviceId = file.deviceId ?? Storage.deviceId
            file.creation = file.creation ?? now
            file.modified = now
            file.modifiedMs = nextMs
            changed.append(file)
        }
        guard !changed.isEmpty else { return }
        persistTemplateFilesInDataArea(changed)
    }

    func exportTemplateFileDataInDataArea(_ template: ChatTemplate) throws -> Data {
        let area = dataAreaForTemplates
        let existing = templateDataArea.file(for: template.id, areaRootPath: area?.rootURL.standardizedFileURL.path)
        let file = ChatTemplateFile(
            id: template.id,
            name: template.name,
            avatar: template.avatar,
            prompt: template.prompt,
            inheritApplicationPrompt: template.inheritApplicationPrompt,
            deviceId: existing?.deviceId,
            sortIndex: existing?.sortIndex,
            creation: existing?.creation,
            modified: existing?.modified,
            modifiedMs: existing?.modifiedMs,
        )
        let data = try file.encode()
        _ = try ChatTemplateFile.decode(from: data)
        return data
    }

    private func persistTemplateFilesInDataArea(_ files: [ChatTemplateFile]) {
        guard !files.isEmpty else { return }
        let area = dataAreaForTemplates
        guard area?.access.isReadOnly != true else { return }
        if area == nil, FDConvSession.rootState() != .opening {
            Logger.model.errorFile("[SmallFiles] refusing chat template write: data area is unavailable")
            return
        }
        templateDataArea.syncAreaIfNeeded(area)
        let tokens = templateDataArea.recordOptimisticWrites(files, areaRootPath: area?.rootURL.standardizedFileURL.path)
        reloadFromStorage()

        let capturedArea = area
        let box = templateDataArea
        final class WeakChatTemplateManager: @unchecked Sendable {
            weak var value: ChatTemplateManager?
            init(_ value: ChatTemplateManager) { self.value = value }
        }
        let weakManager = WeakChatTemplateManager(self)
        DataAreaQueue.smallFiles(.template).enqueue {
            defer { box.clearPendingWritesAfterEarlierLoads(tokens) }
            let targetArea: (any DataArea)? = capturedArea ?? (try? FDConvSession.packageRoot()).flatMap {
                DataAreaRegistry.area(containing: $0)
            }
            guard let targetArea, DataAreaRegistry.area(containing: targetArea.rootURL) === targetArea else {
                box.clearPendingWrites(tokens)
                DispatchQueue.main.async {
                    weakManager.value?.reloadFromStorage()
                }
                return
            }
            if targetArea.access.isReadOnly {
                Logger.model.errorFile("[SmallFiles] refusing template batch save into read-only data area")
                box.clearPendingWrites(tokens)
                let refreshed = SmallFileStore.loadAll(ChatTemplateFile.self, in: targetArea)
                DispatchQueue.main.async {
                    weakManager.value?.adoptDataAreaLoad(refreshed, for: targetArea)
                }
                return
            }
            do {
                try SmallFileStore.saveBatch(files, in: targetArea)
            } catch {
                Logger.model.errorFile("[SmallFiles] cannot save template batch: \(error.logCode)")
                box.clearPendingWrites(tokens)
                let refreshed = SmallFileStore.loadAll(ChatTemplateFile.self, in: targetArea)
                DispatchQueue.main.async {
                    weakManager.value?.adoptDataAreaLoad(refreshed, for: targetArea)
                }
            }
        }
    }

    /// Awaits all pending off-main `.fdtemplate` writes/deletes (for tests).
    func waitForPendingTemplateWrites() async {
        _ = try? await DataAreaQueue.smallFiles(.template).perform {}
    }
}
