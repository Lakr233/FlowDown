import Foundation
import os
import Storage

/// Carries out in the archive what the person changed in Files (`FilesRequest`), one change after the other, in the order
/// they were made. Nothing else from Files changes the archive.
///
/// A change is removed only after the archive and the copy have it, so an app that is stopped anywhere in between does it
/// again at the next launch, which changes nothing the second time.
final class FilesRequestRunner: @unchecked Sendable {
    static let shared = FilesRequestRunner()

    /// After which step a test stops the app.
    enum Step: CaseIterable, Sendable { case begun, archived, refreshed, removed }

    private struct Retry {
        var delay: TimeInterval
        var date: Date
        /// Whether what was changed later about the same item waits for it.
        var isBlocking = true
        /// Its item was not there. When it comes the request does not wait for `date`.
        var isMissing = false
    }

    /// Taken back when what a run changes could come too late: a switch goes on without it, or the data is wiped. What waits
    /// for a file is ended then, so it does not hold up the conversation's queue, which both wait for.
    private final class Permit: Sendable {
        private let canceller = CoordinationCanceller()
        var isTakenBack: Bool { canceller.isCancelled }
        func takeBack() { canceller.cancel() }
        func run<Value>(in area: any DataArea, _ work: () throws -> Value) throws -> Value {
            try canceller.run(mayWrite: { try self.check(area) }, work)
        }
        /// Asked right before each write.
        func check(_ area: any DataArea) throws {
            guard !isTakenBack, FDConvDataArea.isStillCurrent(area) else { throw CancellationError() }
        }
    }

    private struct State {
        var isWoken = false
        var retries: [String: Retry] = [:]
        /// Since when a delete of one file of several waits for a download or fails.
        var waitingSince: [String: Date] = [:]
        var logged: Set<String> = []
        /// Where the conversations are that were taken in under another path than Files has.
        var importedPaths: [String: String] = [:]
        /// Of the run that is under way.
        var permit: Permit?
        var stepHook: (@Sendable (Step, FilesRequest) throws -> Void)?
        var afterWrite: (@Sendable () -> Void)?
    }

    /// What a carried out request needs once the archive has it.
    private enum Result {
        case done(path: String?, conversationId: String?)
        /// An import is at this path, and what Files shows at the request's path is another conversation.
        case madeAnother(path: String, conversationId: String)
        /// One of several files with the conversation is gone, and what it had is in the one at this path.
        case merged(into: String, conversationId: String)
        case superseded(String)
        case waiting(URL)
        case missing
    }

    private struct StoppedForTesting: Error {}

    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    private let gate = AsyncSerialGate()
    /// The archive's files are read and written with coordination here, which can take long.
    private let queue = DispatchQueue(label: "wiki.qaq.flowdown.files-requests", qos: .utility)

    private init() {}

    /// Something happened after which a change may be carried out. Returns at once; costs one look at an empty folder.
    func wake() {
        guard FilesCopyKeeper.shared.target != nil else { return }
        let isFirst = state.withLockUnchecked { s in
            defer { s.isWoken = true }
            return !s.isWoken
        }
        guard isFirst else { return }
        Task.detached(priority: .utility) { [self] in await run() }
    }

    private func wake(after delay: TimeInterval) {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) { [weak self] in self?.wake() }
    }

    /// `run(whileSwitching:)` for those who have something more important to do: iCloud can hold up a file for long. After
    /// `limit` it goes on by itself, but not past a switch: what was not carried out by then waits, also when the archive
    /// that is left just got it. Doing it twice changes nothing.
    func run(whileSwitching: Bool = false, waitingAtMost limit: TimeInterval) async {
        let permit = Permit()
        let isDone = await Self.wait(atMost: limit) { [self] in await run(whileSwitching: whileSwitching, permit) }
        guard !isDone, whileSwitching else { return }
        permit.takeBack()
        state.withLockUnchecked { $0.permit }?.takeBack()
    }

    /// Drains any pending File Provider requests (O(1) no-op when not in iCloud mode or when no requests wait).
    /// Returns true if all pending requests were processed within `limit`, false if timed out.
    @discardableResult
    func drainPendingRequests(waitingAtMost limit: TimeInterval = 5) async -> Bool {
        guard let target = FilesCopyKeeper.shared.target else { return true }
        guard !target.requests.names().isEmpty else { return true }
        let permit = Permit()
        return await Self.wait(atMost: limit) { [self] in await run(whileSwitching: false, permit) }
    }

    /// Another account may be coming. What is under way writes nothing any more; the rest goes on once that is settled.
    func stop() {
        state.withLockUnchecked { $0.permit }?.takeBack()
        wake()
    }

    /// Whether `work` was done after `limit`.
    private static func wait(atMost limit: TimeInterval, for work: @escaping @Sendable () async -> Void) async -> Bool {
        let waiting = OSAllocatedUnfairLock<CheckedContinuation<Bool, Never>?>(uncheckedState: nil)
        return await withCheckedContinuation { continuation in
            waiting.withLockUnchecked { $0 = continuation }
            let resume: @Sendable (Bool) -> Void = { isDone in
                waiting.withLockUnchecked { value in
                    defer { value = nil }
                    return value
                }?.resume(returning: isDone)
            }
            Task.detached(priority: .utility) {
                await work()
                resume(true)
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + limit) { resume(false) }
        }
    }

    /// Carries out what can be now. `whileSwitching`: called by the switch itself, before it touches the data.
    func run(whileSwitching: Bool = false) async { await run(whileSwitching: whileSwitching, Permit()) }

    private func run(whileSwitching: Bool, _ permit: Permit) async {
        await gate.withLock {
            state.withLockUnchecked { s in
                s.isWoken = false
                s.permit = permit
            }
            defer { state.withLockUnchecked { $0.permit = nil } }
            guard let target = FilesCopyKeeper.shared.target else { return }
            await onQueue {
                for path in FilesCopy.takeWanted(root: target.root) {
                    try? DataAreaPackageDownloads(area: target.area).startDownloading(target.area.conversationsURL.appendingPathComponent(path, isDirectory: true))
                }
            }
            guard !target.requests.names().isEmpty else { return }
            do { try DataEraser.eraseIncomingOfClosedErase() } catch {
                Logger.app.errorFile("[FilesRequests] cannot tell what was erased: \(error.logCode)")
                return wake(after: 60)
            }
            // Read before the look at the switch: a switch closes the target, and a request says whose it is.
            let requests = target.requests.all().filter { $0.areaId == target.areaId }
            guard !requests.isEmpty else { return }
            guard whileSwitching || !DataAreaSwitchCoordinator.shared.isTransitioning else {
                return DataAreaSwitchCoordinator.shared.whenTransitionFinished { FilesRequestRunner.shared.wake() }
            }
            var blocked: Set<String> = []
            /// Items with a change that failed. A delete made after it does not wait for it: the marker ends the change.
            var failing: Set<String> = []
            /// A delete that failed holds up a later one too: with two files of one conversation, the first goes into the second.
            func hold(_ request: FilesRequest) {
                failing.formUnion(request.itemKeys)
                if request.action == .deleteConversation { blocked.formUnion(request.itemKeys) }
            }
            var nextLook: Date?
            var changed = false
            var index = 0
            var waiting = requests
            while index < waiting.count {
                let request = waiting[index]
                index += 1
                guard !permit.isTakenBack, FilesCopyKeeper.shared.target?.areaId == target.areaId else { break }
                let retry = state.withLockUnchecked { $0.retries[request.id] }
                let isBlocked = !blocked.isDisjoint(with: request.itemKeys)
                let isBehindFailed = !request.action.isDelete && !failing.isDisjoint(with: request.itemKeys)
                // `!(a < b)`, not `<=`: see Date+BackDeployedComparison.swift.
                guard !isBlocked, !isBehindFailed, retry.map({ !(Date() < $0.date) || $0.isMissing && hasCome(request, in: target.area) }) ?? true else {
                    if isBlocked { blocked.formUnion(request.itemKeys) }
                    if isBehindFailed || retry?.isBlocking ?? false { hold(request) }
                    if let retry { nextLook = min(nextLook ?? retry.date, retry.date) }
                    continue
                }
                guard await isStillCurrent(target.area) else {
                    note("waits: the iCloud account is another one", request)
                    break
                }
                do {
                    try step(.begun, request)
                    var result: Result
                    do { result = try await carryOut(request, in: target, permit) } catch where !(error is CancellationError) && !permit.isTakenBack && hasWaitedTooLong(request) {
                        // As when it waits for a download: Files shows the file again, and later changes go on.
                        result = .superseded("it failed for too long: \(error.logCode)")
                    }
                    // One that is in the archive is finished also then: a switch copies the archive after the last write.
                    switch result {
                    case .done, .madeAnother, .merged: break
                    default: if permit.isTakenBack { throw CancellationError() }
                    }
                    if case let .waiting(url) = result {
                        await onQueue { _ = try? target.area.startDownloading(url) }
                        if hasWaitedTooLong(request) {
                            // Changes to the file that stays would wait for ever too. Files shows this one again.
                            result = .superseded("what it waits for is not downloaded")
                        } else {
                            note("waits for a download", request)
                            blocked.formUnion(request.itemKeys)
                            // Its arrival wakes this too.
                            let later = Date().addingTimeInterval(60)
                            nextLook = min(nextLook ?? later, later)
                            continue
                        }
                    }
                    if case .missing = result {
                        let tries = retry?.delay ?? 0
                        guard tries >= 80, Date().timeIntervalSince1970 - Double(request.createdMs) / 1000 > Self.missingLifetime else {
                            // It may be on its way. A later change to the same item does not wait: an edit has all of it.
                            let date = putOff(request, after: retry, isBlocking: false, isMissing: true)
                            nextLook = min(nextLook ?? date, date)
                            note("waits: its item is not there", request)
                            continue
                        }
                        result = .superseded("its item is gone")
                    }
                    try step(.archived, request)
                    try await finish(request, result, in: target, later: &waiting, from: index)
                    changed = true
                } catch is StoppedForTesting {
                    return
                } catch is CancellationError {
                    note("stopped, carried out later", request)
                    break
                } catch {
                    guard !permit.isTakenBack else {
                        // Whatever it stopped at, it did not fail.
                        note("stopped, carried out later", request)
                        break
                    }
                    let payload = target.requests.payloadURL(of: request)
                    if (try? await onQueue({ FilesRequestArchive.isHopeless(request, payload: payload) })) == true {
                        // It would never work, and everything after it for the same item would wait for ever.
                        if request.action.hasPayload, await !keepAside(payload, of: request) {
                            let date = putOff(request, after: retry, isBlocking: false)
                            nextLook = min(nextLook ?? date, date)
                            continue
                        }
                        Logger.app.errorFile("[FilesRequests] \(request.action.rawValue) dropped: \(error.logCode)")
                        await onQueue { FilesCopyKeeper.shared.refresh(request.path, kind: Self.refreshKind(of: request.action), done: request.id) }
                        try? target.requests.remove(request)
                        changed = true
                        continue
                    }
                    let date = putOff(request, after: retry)
                    nextLook = min(nextLook ?? date, date)
                    note("failed, tried again later: \(error.logCode)", request)
                    hold(request)
                }
            }
            if let nextLook { wake(after: max(nextLook.timeIntervalSinceNow, 0.5)) }
            guard changed else { return }
            #if !targetEnvironment(macCatalyst)
                SharedFilesDomain.signalChanges()
            #endif
        }
    }

    /// How long a change to an item that is not there is kept, and a delete of one file of several that cannot be made.
    private static let missingLifetime: TimeInterval = 7 * 86400

    /// Only for a delete of one file of several that waits for a download or fails. FlowDown may not have run since it was
    /// made, so it gets some time from now too.
    private func hasWaitedTooLong(_ request: FilesRequest) -> Bool {
        guard request.isForOneFile else { return false }
        let now = Date()
        let since = state.withLockUnchecked { s in
            let first = s.waitingSince[request.id] ?? now
            s.waitingSince[request.id] = first
            return first
        }
        return now.timeIntervalSince(since) >= 80 && now.timeIntervalSince1970 - Double(request.createdMs) / 1000 > Self.missingLifetime
    }

    private func putOff(_ request: FilesRequest, after retry: Retry?, isBlocking: Bool = true, isMissing: Bool = false) -> Date {
        let delay = min((retry?.delay ?? 2.5) * 2, 3600)
        let next = Retry(delay: delay, date: Date().addingTimeInterval(delay), isBlocking: isBlocking, isMissing: isMissing)
        state.withLockUnchecked { $0.retries[request.id] = next }
        return next.date
    }

    private func hasCome(_ request: FilesRequest, in area: any DataArea) -> Bool {
        let folder = if request.action.isModel {
            area.modelsURL
        } else if request.action.isSubscriptionModel {
            area.managedModelsURL
        } else {
            area.conversationsURL
        }
        return DataAreaItems.status(of: folder.appendingPathComponent(request.path)) != .missing
    }

    private static func refreshKind(of action: FilesRequest.Action) -> FilesCopyKeeper.RefreshKind {
        if action.isModel { return .cloudModel }
        if action.isSubscriptionModel { return .subscriptionModel }
        return .conversation
    }

    private func isStillCurrent(_ area: any DataArea) async -> Bool {
        (try? await onQueue { FDConvDataArea.isStillCurrent(area) }) ?? false
    }

    private func keepAside(_ payload: URL, of request: FilesRequest) async -> Bool {
        (try? await onQueue { Self.keepAside(payload, of: request) }) ?? false
    }

    /// What can never be carried out is not thrown away: it is what the person wrote. False when it could not be kept.
    private static func keepAside(_ payload: URL, of request: FilesRequest) -> Bool {
        guard FileManager.default.fileExists(atPath: payload.path) else { return true }
        guard let containerURL = FDConvDataArea.fileProviderContainerURLProvider() else { return false }
        let leafName: String = if request.action.isConversationFile, let subpath = request.subpath, !subpath.isEmpty {
            {
                let raw = (subpath as NSString).lastPathComponent
                return (raw.isEmpty || raw == "." || raw == ".." || raw == "/") ? "file" : raw
            }()
        } else {
            (request.path as NSString).lastPathComponent
        }
        let secretStripping: FilesUnsavedFolder.SecretStrippingMode = if request.action.isModel {
            .model
        } else if request.action.isSubscriptionModel {
            .subscriptionModel
        } else {
            .none
        }
        do {
            try FilesUnsavedFolder.keep(
                payload, as: leafName, atMs: request.createdMs,
                stateFolder: FileProviderBridgeContract.stateDirectoryURL(containerURL: containerURL),
                secretStripping: secretStripping,
            )
            return true
        } catch {
            let error = error as NSError
            Logger.app.errorFile("[FilesRequests] what is to be dropped cannot be kept: \(error.domain) \(error.code)")
            return false
        }
    }

    /// The person wipes the data: every change waiting goes too, and the copy. The one being carried out writes nothing any
    /// more; iCloud can hold it up for long, so after `limit` the wipe goes on. The copy is not made again before
    /// `FilesCopyKeeper.resume()`, or before a data area is opened. `names`: only these changes go (`FilesRequestStore.names`).
    func wipe(only names: [String]? = nil, waitingAtMost limit: TimeInterval = 10) async {
        guard let containerURL = FDConvDataArea.fileProviderContainerURLProvider() else { return }
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                // First: no run starts after this.
                FilesCopyKeeper.shared.empty(containerURL: containerURL)
                state.withLockUnchecked { $0.permit }?.takeBack()
                let store = FilesRequestStore(containerURL: containerURL)
                let count = names.map { $0.count { (try? store.remove(named: $0)) != nil } } ?? store.removeAll()
                if count > 0 { Logger.app.infoFile("[FilesRequests] data wiped: \(count) changes from Files dropped") }
                continuation.resume()
            }
        }
        if await !Self.wait(atMost: limit, for: { [gate] in await gate.withLock {} }) {
            Logger.app.errorFile("[FilesRequests] the data is wiped while a change from Files still waits for iCloud")
        }
        state.withLockUnchecked { s in
            s.retries = [:]
            s.waitingSince = [:]
            s.importedPaths = [:]
        }
    }

    /// Where a conversation is that Files put at `path`, when that is somewhere else.
    func importedPath(of path: String) -> String? { state.withLockUnchecked { $0.importedPaths[path] } }

    // MARK: One Request

    private func carryOut(_ request: FilesRequest, in target: FilesCopyKeeper.Target, _ permit: Permit) async throws -> Result {
        if request.action == .deleteConversation { return try await delete(request, in: target, permit) }
        let outcome = try await onQueue { [self] in
            defer { state.withLockUnchecked { $0.afterWrite }?() }
            return try permit.run(in: target.area) {
                try FilesRequestArchive.carryOut(
                    request, payload: target.requests.payloadURL(of: request), in: target.area, secretStore: ModelManager.shared.secretStore,
                    mayWrite: { try permit.check(target.area) },
                )
            }
        }
        switch outcome {
        case let .waiting(url):
            return .waiting(url)
        case .missing:
            return .missing
        case let .superseded(reason):
            if request.action.isModel { await SmallFilesCoordinator.shared.reloadNow(kinds: [.model]) }
            if request.action.isSubscriptionModel { await SmallFilesCoordinator.shared.reloadNow(kinds: [.managedModel]) }
            return .superseded(reason)
        case let .done(path, conversationId):
            if request.action.isModel {
                await SmallFilesCoordinator.shared.reloadNow(kinds: [.model])
            } else if request.action.isSubscriptionModel {
                await SmallFilesCoordinator.shared.reloadNow(kinds: [.managedModel])
            } else if let conversationId {
                await show(conversationId, at: path ?? request.path, in: target)
            }
            return .done(path: path, conversationId: conversationId)
        case let .madeAnother(path, conversationId):
            await show(conversationId, at: path, in: target)
            return .madeAnother(path: path, conversationId: conversationId)
        }
    }

    private func show(_ conversationId: String, at path: String, in target: FilesCopyKeeper.Target) async {
        let package = target.area.conversationsURL.appendingPathComponent(path, isDirectory: true)
        await MainActor.run {
            ConversationManager.shared.conversationFileWritten(conversationId, packageURL: package)
            // An open conversation shows it at once.
            ConversationSessionManager.shared.cachedSession(for: conversationId)?.engine?.watcher?.check()
        }
    }

    /// A delete has the time it was made at in Files. A conversation that went on after that stays, as when any device
    /// deletes one that another still writes to. While another file has the conversation too, only the one that was deleted
    /// goes, and the conversation stays.
    private func delete(_ request: FilesRequest, in target: FilesCopyKeeper.Target, _ permit: Permit) async throws -> Result {
        let area = target.area
        let root = area.conversationsURL
        let (result, deleted) = try await onQueue { try permit.run(in: area) { () throws -> (Result, (package: URL, id: String)?) in
            let package: URL
            switch try FilesRequestArchive.place(of: request, in: area) {
            case let .notDownloaded(url): return (.waiting(url), nil)
            case .missing where request.isForOneFile:
                if let id = FilesRequestArchive.conversationId(of: request), try Self.passOnName(of: request, id, root: root),
                   let other = FDConvStore.existingPackage(conversationId: id, root: root), let path = FDConvStore.relativePath(ofPackage: other, root: root)
                {
                    return (.merged(into: path, conversationId: id), nil)
                }
                return (.done(path: nil, conversationId: nil), nil)
            case .missing(deletedAt: _?): return (.done(path: nil, conversationId: nil), nil)
            // Nothing says it is deleted: after signing in again, say, conversations come one by one.
            case .missing(deletedAt: nil): return (.missing, nil)
            case let .here(url): package = url
            }
            guard let id = FilesRequestArchive.conversationId(of: request) ?? FDConvStore.conversationId(ofPackage: package)?.lowercased(),
                  ConversationDeletion.isValidMarkerConversationId(id)
            else { return (.superseded("the conversation has no id to delete it by"), nil) }
            // The look and the delete are one step on the conversation's queue, where the app writes too.
            return try DataAreaQueue.conversation(id).run("carry out a delete from Files") {
                // What another device wrote may still be only in a conflict version.
                try ConversationConflicts.resolve(package: package)
                let others = try FilesExtraCopy.others(of: id, besides: request.path, root: root)
                guard others.isEmpty else { return try (Self.removeExtra(package, of: id, others: others, request, in: target), nil) }
                // The other one went meanwhile.
                guard !request.isForOneFile else { return (.superseded("no other file has the conversation any more"), nil) }
                let contents = try ConversationFileContents.parse(DataAreaFiles.read(ConversationPackage.jsonlURL(package: package)))
                let edit = PendingConversationEdits.matching(
                    conversationId: id, packagePath: FDConvStore.relativePath(ofPackage: package, root: root),
                    in: PendingConversationEdits.fileURL(root: root),
                )
                guard !ConversationDeletion.hasRecords(after: request.createdMs, in: contents), (edit?.updatedAtMs ?? .min) <= request.createdMs else {
                    return (.superseded("the conversation went on after it was deleted in Files"), nil)
                }
                try permit.check(area)
                try ConversationDeletion.delete(conversationId: id, package: package, root: root, deletedAt: request.createdMs)
                return (.done(path: nil, conversationId: nil), (package, id))
            }
        } }
        if case let .merged(path, id) = result {
            await MainActor.run {
                let manager = ConversationManager.shared
                guard manager.files.activeReconciler?.area === area else { return }
                for path in [path, request.path] {
                    manager.conversationFileWritten(id, packageURL: root.appendingPathComponent(path, isDirectory: true))
                }
                ConversationSessionManager.shared.cachedSession(for: id)?.engine?.watcher?.check()
            }
        }
        guard let deleted else { return result }
        // Without a list yet (woken in the background) there is nothing to take it from.
        await MainActor.run {
            let manager = ConversationManager.shared
            guard manager.files.activeReconciler?.area === area, let listed = manager.files.entry(for: deleted.id) else { return }
            manager.deleteConversationInDataArea(
                identifier: listed.id, session: ConversationSessionManager.shared.cachedSession(for: listed.id),
                package: deleted.package, root: root, deletedInFilesAt: request.createdMs,
            )
        }
        return result
    }

    private static func removeExtra(
        _ package: URL, of id: String, others: FilesExtraCopy.Others, _ request: FilesRequest, in target: FilesCopyKeeper.Target,
    ) throws -> Result {
        if !request.isForOneFile {
            // Before the file goes: when this is carried out again, the other one is all there is.
            var request = request
            request.limitToOneFile()
            try target.requests.update(request)
        }
        do {
            switch try FilesExtraCopy.remove(package, others: others, versions: target.area.versions) {
            case let .notDownloaded(url): return .waiting(url)
            case let .merged(other):
                try passOnName(of: request, id, root: target.area.conversationsURL)
                let path = FDConvStore.relativePath(ofPackage: other, root: target.area.conversationsURL)
                return .merged(into: path ?? request.path, conversationId: id)
            }
        } catch let error where error is FilesChangeError || error is ConversationMerge.MergeError {
            // It would fail each time. Both stay, and Files shows the file again.
            return .superseded("it cannot be merged into the other file of its conversation: \(error.logCode)")
        }
    }

    /// A name given in FlowDown while the file was not downloaded, and kept for its path only, goes to the file that stays.
    /// After the merge: only that file knows all the names given. When it fails, the name stays where it is kept. Returns
    /// whether there was one.
    @discardableResult
    private static func passOnName(of request: FilesRequest, _ id: String, root: URL) throws -> Bool {
        do { return try PendingConversationEdits.flushIfDownloaded(conversationId: id, packagePath: request.path, root: root) } catch where !(error is CancellationError) {
            Logger.app.errorFile("[FilesRequests] a name given to a deleted file cannot be passed on: \(error.logCode)")
            return false
        }
    }

    private func finish(
        _ request: FilesRequest, _ result: Result, in target: FilesCopyKeeper.Target, later: inout [FilesRequest], from index: Int,
    ) async throws {
        var newPath: String?
        switch result {
        case let .superseded(reason): Logger.app.infoFile("[FilesRequests] \(request.action.rawValue) not needed: \(reason)")
        case let .done(path, _):
            Logger.app.infoFile("[FilesRequests] \(request.action.rawValue) carried out")
            newPath = path
            if let path, request.action == .importConversation { state.withLockUnchecked { $0.importedPaths[request.path] = path } }
            if request.action.isDelete, !request.isForOneFile { dropRenames(of: request, in: target) }
        case let .madeAnother(path, _):
            Logger.app.infoFile("[FilesRequests] \(request.action.rawValue) carried out: as a conversation of its own")
            newPath = path
        case let .merged(path, _):
            Logger.app.infoFile("[FilesRequests] \(request.action.rawValue) carried out: another file has the conversation")
            newPath = path
        case .waiting, .missing: return
        }
        /// The item came back under another name. What the person did to it afterwards is meant for that one, also what they
        /// did while this was carried out. Not what they did to a conversation of its own that was made in the copy only.
        func passOn() throws {
            guard case let .done(path?, conversationId) = result else { return }
            for var next in target.requests.all()
                where next.areaId == request.areaId && next.id != request.id && next.order > request.order
                && next.action.isModel == request.action.isModel
                && next.action.isSubscriptionModel == request.action.isSubscriptionModel
                && next.path == request.path && next.conversationId == request.conversationId
            {
                next.path = path
                next.conversationId = conversationId
                try target.requests.update(next)
                if let position = later[index...].firstIndex(where: { $0.id == next.id }) { later[position] = next }
            }
        }
        try passOn()
        let paths = [request.path] + [newPath].compactMap(\.self)
        let kind = Self.refreshKind(of: request.action)
        await onQueue {
            for path in paths { FilesCopyKeeper.shared.refresh(path, kind: kind, done: request.id) }
        }
        // Files does not have it at the old place from here on.
        try passOn()
        try step(.refreshed, request)
        try target.requests.remove(request)
        state.withLockUnchecked { s in
            s.retries[request.id] = nil
            s.waitingSince[request.id] = nil
        }
        try step(.removed, request)
    }

    /// Renames that wait for an item to come, which the person deleted after them.
    private func dropRenames(of request: FilesRequest, in target: FilesCopyKeeper.Target) {
        for earlier in target.requests.all() where earlier.areaId == request.areaId && earlier.order < request.order
            && [.renameConversation, .renameModel].contains(earlier.action) && !earlier.itemKeys.isDisjoint(with: request.itemKeys)
        { try? target.requests.remove(earlier) }
    }

    /// Once for each request and reason, without what it is about.
    private func note(_ text: String, _ request: FilesRequest) {
        let isNew = state.withLockUnchecked { $0.logged.count < 500 && $0.logged.insert("\(request.id) \(text)").inserted }
        if isNew { Logger.app.infoFile("[FilesRequests] \(request.action.rawValue) \(text)") }
    }

    private func onQueue<Value>(_ work: @escaping () throws -> Value) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Swift.Result { try work() }) }
        }
    }

    private func onQueue(_ work: @escaping () -> Void) async {
        await withCheckedContinuation { continuation in
            queue.async {
                work()
                continuation.resume()
            }
        }
    }

    // MARK: Tests

    private func step(_ step: Step, _ request: FilesRequest) throws {
        guard let hook = state.withLockUnchecked({ $0.stepHook }) else { return }
        do { try hook(step, request) } catch { throw StoppedForTesting() }
    }

    /// Runs after each step; throwing stops there, as if the app was killed.
    func setStepHookForTesting(_ hook: (@Sendable (Step, FilesRequest) throws -> Void)?) {
        state.withLockUnchecked { s in
            s.stepHook = hook
            s.retries = [:]
        }
    }

    /// Runs when the archive has a change, before the run knows.
    func setAfterWriteForTesting(_ hook: (@Sendable () -> Void)?) { state.withLockUnchecked { $0.afterWrite = hook } }

    /// As if it had failed for some minutes.
    func setTriedForTesting(_ id: String) {
        state.withLockUnchecked { s in
            s.retries[id] = Retry(delay: 80, date: .distantPast, isBlocking: false)
            s.waitingSince[id] = .distantPast
        }
    }
}
