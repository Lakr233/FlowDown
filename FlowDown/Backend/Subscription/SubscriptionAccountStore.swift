import Combine
import Foundation
import os
import Storage

/// The accounts of subscriptions someone signed in to (`ManagedModels/*.fdmm`), the same on every device. The sign-ins
/// themselves are in the Keychain of each device: `removals` and `eraseCredentials` say when one has to go.
///
/// Any thread may read and change them. A change shows at once and is written in the background; `accounts` and `removals`
/// send on the main thread.
final class SubscriptionAccountStore: @unchecked Sendable {
    static let shared = SubscriptionAccountStore()

    /// Those of a provider this version knows, the oldest first. Empty while another data area is opened, see `hasLoaded`.
    let accounts = CurrentValueSubject<[ManagedModelFile], Never>([])
    /// The lowercased id of an account that was removed, here or on another device, or erased. The markers a launch finds are
    /// sent, too, so the same id can come again. What was sent before someone listened is in `removedIDs`.
    let removals = PassthroughSubject<String, Never>()
    /// Emitted on the main thread after each `adoptDataAreaLoad`, even when the account list remains empty.
    let didAdoptLoad = PassthroughSubject<Void, Never>()

    private static let credentialEraser = OSAllocatedUnfairLock<@Sendable () -> Void>(initialState: {})
    /// Deletes every sign-in to a subscription from this device's Keychain, for "Erase All Data" and both resets.
    static var eraseCredentials: @Sendable () -> Void {
        get { credentialEraser.withLock { $0 } }
        set { credentialEraser.withLock { $0 = newValue } }
    }

    /// By lowercased id.
    private struct State {
        var areaRootPath: String?
        var hasLoaded = false
        var files: [String: ManagedModelFile] = [:]
        /// With a marker in `Deleted/`.
        var deletedIds: Set<String> = []
        /// Removed here, until a load finds the marker.
        var removedHereIds: Set<String> = []
        var sentRemovals: Set<String> = []
        var downloadingFiles: [String] = []
        /// The last write of each file that is still on its way. A load from before it knows less than `files`.
        var pendingWrites: [String: Int] = [:]
        var writeCount = 0

        /// What was changed while the data area was being opened goes into it.
        mutating func enter(areaRootPath path: String?) {
            guard areaRootPath != path else { return }
            if areaRootPath != nil { self = State(writeCount: writeCount) }
            areaRootPath = path
        }
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let syncLog = SmallFileSyncLog()

    private init() {}

    // MARK: Reading

    /// Whether the files of the data area in use were read. Before that, an account that is missing may still come.
    var hasLoaded: Bool { state.withLock { $0.hasLoaded } }
    /// Also those of a provider only a newer FlowDown knows.
    var files: [ManagedModelFile] { state.withLock { Array($0.files.values) } }
    /// The names of files iCloud has not brought to this device yet.
    var downloadingFiles: [String] { state.withLock { $0.downloadingFiles } }
    /// Lowercased ids of all accounts known to be removed.
    var removedIDs: Set<String> { state.withLock { $0.deletedIds.union($0.removedHereIds) } }

    func account(id: String) -> ManagedModelFile? {
        state.withLock { $0.files[id.lowercased()] }.flatMap { Self.isKnown($0) ? $0 : nil }
    }

    /// Removed for good, on every device. Not when its file is only away: with sync off, or in another iCloud account.
    func isRemoved(id: String) -> Bool { removedIDs.contains(id.lowercased()) }

    private static func isKnown(_ account: ManagedModelFile) -> Bool { SubscriptionProvider(rawValue: account.provider) != nil }

    // MARK: Changing

    /// Adds an account, or puts what `account` says into the one that has its id.
    func save(_ account: ManagedModelFile) {
        let area = area
        guard SmallFileKind.isValidObjectId(account.objectId), canWrite(in: area, "save", account.objectId) else { return }
        guard !isRemoved(id: account.objectId) else {
            Logger.model.errorFile("[SmallFiles] not saving the subscription account \(SyncLog.name(account.objectId)): it was removed")
            return
        }
        if !write(account, replacing: nil, in: area) { edit(id: account.objectId) { $0 = account } }
    }

    /// Writes nothing when `change` changes nothing. `change` can run again when the account changed meanwhile. Its id and
    /// times are not for it to change.
    func edit(id: String, _ change: (inout ManagedModelFile) -> Void) {
        let area = area
        guard canWrite(in: area, "edit", id) else { return }
        while let existing = account(id: id) {
            var edited = existing
            change(&edited)
            (edited.formatVersion, edited.objectId, edited.creation) = (existing.formatVersion, existing.objectId, existing.creation)
            (edited.modified, edited.modifiedMs) = (existing.modified, existing.modifiedMs)
            guard edited != existing else { return }
            edited.modified = .now
            edited.modifiedMs = max(ConversationTimestamp.after(existing.effectiveModifiedMs), ConversationTimestamp.milliseconds(of: edited.modified))
            if write(edited, replacing: existing, in: area) { return }
        }
    }

    /// On every device: a marker says so. `removals` sends the id once it is written.
    func remove(id: String) {
        let area = area
        guard SmallFileKind.isValidObjectId(id), canWrite(in: area, "remove", id) else { return }
        let key = id.lowercased()
        state.withLock { s in
            s.enter(areaRootPath: Self.path(of: area))
            guard !s.deletedIds.contains(key), s.removedHereIds.insert(key).inserted else { return }
            let name = s.files.removeValue(forKey: key)?.objectId ?? id
            s.pendingWrites[key] = nil
            delete(name, in: area)
        }
        publish()
    }

    // MARK: The Data Area

    private var area: (any DataArea)? {
        SmallFilesCoordinator.shared.activeArea ?? FDConvSession.packageRootWithoutWaiting().flatMap(DataAreaRegistry.area(containing:))
    }

    private static func path(of area: (any DataArea)?) -> String? { area?.rootURL.standardizedFileURL.path }

    /// While the data area is being opened, a change waits for it.
    private func canWrite(in area: (any DataArea)?, _ action: String, _ id: String) -> Bool {
        if let area, !area.access.isReadOnly { return true }
        if area == nil, FDConvSession.rootState() == .opening { return true }
        Logger.model.errorFile("[SmallFiles] refusing to \(action) the subscription account \(SyncLog.name(id)): data area is \(area == nil ? "unavailable" : "read-only")")
        return false
    }

    /// False when the account there is not `existing`.
    private func write(_ account: ManagedModelFile, replacing existing: ManagedModelFile?, in area: (any DataArea)?) -> Bool {
        // As the next load will say it: a property list has no fractions of a second.
        guard let file = try? ManagedModelFile.decode(from: account.encode()) else { return true }
        let key = file.objectId.lowercased()
        let isWritten = state.withLock { s in
            s.enter(areaRootPath: Self.path(of: area))
            guard s.files[key] == existing else { return false }
            s.files[key] = file
            s.writeCount += 1
            s.pendingWrites[key] = s.writeCount
            // Within the lock, so the last change is the last to be written.
            store(file, count: s.writeCount, in: area)
            return true
        }
        publish()
        return isWritten
    }

    private func store(_ file: ManagedModelFile, count: Int, in area: (any DataArea)?) {
        let key = file.objectId.lowercased()
        DataAreaQueue.smallFiles(.managedModel).enqueue { [self] in
            // A load from before the write may still wait for the main thread.
            defer { DispatchQueue.main.async { self.endWrite(of: key, count: count) } }
            guard let target = Self.opened(area) else {
                state.withLock { s in
                    guard s.pendingWrites[key] == count else { return }
                    s.pendingWrites[key] = nil
                    s.files[key] = nil
                }
                return publish()
            }
            do { try SmallFileStore.save(file, in: target) } catch {
                Logger.model.errorFile("[SmallFiles] cannot save the subscription account \(SyncLog.name(key)): \(error.logCode)")
                endWrite(of: key, count: count)
                loadAgain(in: target)
            }
        }
    }

    private func delete(_ id: String, in area: (any DataArea)?) {
        let key = id.lowercased()
        DataAreaQueue.smallFiles(.managedModel).enqueue { [self] in
            guard let target = Self.opened(area) else {
                return state.withLock { _ = $0.removedHereIds.remove(key) }
            }
            do {
                try SmallFileStore.delete(id: id, kind: .managedModel, in: target)
                DispatchQueue.main.async { self.sendRemovals(of: [key]) }
            } catch {
                Logger.model.errorFile("[SmallFiles] cannot remove the subscription account \(SyncLog.name(key)): \(error.logCode)")
                state.withLock { _ = $0.removedHereIds.remove(key) }
                loadAgain(in: target)
            }
        }
    }

    /// The data area a change belongs to, once it is open. Nil when it is not in use any more.
    private static func opened(_ area: (any DataArea)?) -> (any DataArea)? {
        let target = area ?? (try? FDConvSession.packageRoot()).flatMap(DataAreaRegistry.area(containing:))
        return target.flatMap { DataAreaRegistry.area(containing: $0.rootURL) === $0 ? $0 : nil }
    }

    private func endWrite(of key: String, count: Int) {
        state.withLock { if $0.pendingWrites[key] == count { $0.pendingWrites[key] = nil } }
    }

    /// What is on disk is shown again after a change that failed.
    private func loadAgain(in target: any DataArea) {
        let result = SmallFileStore.loadAll(ManagedModelFile.self, in: target)
        DispatchQueue.main.async { [self] in
            if area === target { adoptDataAreaLoad(result, for: target) }
        }
    }

    /// On the main thread.
    func adoptDataAreaLoad(_ result: SmallFileLoadResult<ManagedModelFile>, for area: any DataArea) {
        let path = area.rootURL.standardizedFileURL.path
        syncLog.note(result, areaRootPath: path)
        let loaded = Dictionary(result.items.map { ($0.objectId.lowercased(), $0) }, uniquingKeysWith: { $1 })
        state.withLock { s in
            s.enter(areaRootPath: path)
            s.hasLoaded = true
            s.downloadingFiles = result.downloadingFiles
            s.deletedIds = result.deletedIds
            s.removedHereIds.subtract(result.deletedIds)
            let changedHere = s.files.filter { s.pendingWrites[$0.key] != nil }
            let gone = s.deletedIds.union(s.removedHereIds)
            s.files = loaded.merging(changedHere) { $1 }.filter { !gone.contains($0.key) }
        }
        publish()
        didAdoptLoad.send(())
        sendRemovals(of: result.deletedIds)
    }

    /// Another data area is about to be opened, or none.
    func resetDataAreaState() {
        state.withLock { $0 = State(writeCount: $0.writeCount) }
        publish()
    }

    /// "Erase All Data" leaves no markers in the data of this device alone.
    @MainActor
    func didErase(_ ids: Set<String>) { sendRemovals(of: ids) }

    /// Awaits all writes and removals handed over so far (for tests).
    func waitForPendingWrites() async {
        _ = try? await DataAreaQueue.smallFiles(.managedModel).perform {}
        await MainActor.run {}
    }

    // MARK: Telling

    private func publish() {
        guard Thread.isMainThread else { return DispatchQueue.main.async { self.publish() } }
        let latest = files.filter(Self.isKnown).sorted { ($0.creation, $0.objectId) < ($1.creation, $1.objectId) }
        if accounts.value != latest { accounts.send(latest) }
    }

    private func sendRemovals(of ids: Set<String>) {
        let new = state.withLock { s in
            defer { s.sentRemovals.formUnion(ids) }
            return ids.subtracting(s.sentRemovals)
        }
        for id in new.sorted() { removals.send(id) }
    }
}
