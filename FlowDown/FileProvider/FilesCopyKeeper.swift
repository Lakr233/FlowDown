import CryptoKit
import Darwin
import Foundation
import os
import Storage

/// Keeps `FilesCopy`, the copy of the iCloud data area that the Files extension reads, up to date.
///
/// Sync comes first: this runs on a queue of its own at a low priority, reads the archive without file coordination and
/// without downloading anything, waits on none of the app's own queues, and only logs what goes wrong. The copy is the
/// only thing it writes. On Mac Catalyst there is no such extension and `open` is never called, so all of it does nothing.
final class FilesCopyKeeper: @unchecked Sendable {
    static let shared = FilesCopyKeeper()

    /// The data area the copy is of.
    struct Target: Sendable {
        let area: any DataArea
        let areaId: String
        let root: URL
        let requests: FilesRequestStore
        fileprivate let generation: Int
    }

    /// The packages of the app's list by path, with their ids. `isWhole`: false while the index is being made.
    struct List: Sendable {
        var packages: [String: String]
        var isWhole: Bool
    }

    private struct State {
        var target: Target?
        var generation = 0
        var paths: Set<String> = []
        var looksAtModels = false
        var looksAtSubscriptionModels = false
        var looksAtEverything = false
        /// Items to look at again, and when. "" for the models.
        var later: [String: Date] = [:]
        var subscriptionModelsAt: Date?
        var everythingAt: Date?
        /// When the next look is. Only the look with the last number is made: an earlier one takes the place of a later one.
        var due: DispatchTime?
        var lookNumber = 0
        /// The data is being wiped: nothing of it gets into the copy again.
        var isPaused = false
        var batchDelay: TimeInterval = 0.5
        var itemInterval: TimeInterval = 3
        var beforeSwap: (@Sendable (String) -> Void)?
        var list: @Sendable (any DataArea) -> List? = { ConversationManager.shared.files.packages(of: $0) }
    }

    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    private let queue = DispatchQueue(label: "wiki.qaq.flowdown.files-copy", qos: .utility)
    /// Held while an item is put into the copy and while the copy goes away, so nothing of an account that was left gets
    /// into the copy afterwards.
    private let swapLock = NSLock()

    // Only on `queue`.
    private var catalog: FilesCopyCatalog?
    private var copyState: FilesCopyState?
    private var writtenState: FilesCopyState?
    private var catalogGeneration = -1
    private var catalogSavedAt = Date.distantPast
    private var catalogWrites = 0
    /// When an item may be copied again: a conversation being written to changes many times a second.
    private var nextCopy: [String: Date] = [:]
    /// The looks at a list that was not whole, one after the other.
    private var unfinishedLooks = 0
    /// The looks at everything that could not write into the copy, one after the other: the disk is full, say.
    private var failedLooks = 0
    private var loggedErrors: Set<String> = []

    init() {}

    /// Nil also while the data is wiped.
    var target: Target? { state.withLockUnchecked { $0.isPaused ? nil : $0.target } }

    // MARK: The Data Area

    /// A data area was opened. The copy, and what else Files keeps of the data, goes when it is not of the same account's
    /// data; that comes before the new state is published. `areaId` is nil for local data, which needs no copy.
    /// `isOtherAccount`: the data takes the place of another account's. Only then the files other apps have open go too:
    /// after a sync switch or an update they are still the same person's, and may hold an edit that is not saved yet.
    func open(area: any DataArea, areaId: String?, isOtherAccount: Bool = false, containerURL: URL) {
        let root = FilesCopy.rootURL(containerURL: containerURL)
        let published = FileProviderActiveAreaState.read(from: FileProviderBridgeContract.activeAreaStateURL(containerURL: containerURL))
        swapLock.withLock {
            state.withLockUnchecked { s in
                s.generation += 1
                s.target = areaId.map {
                    Target(area: area, areaId: $0, root: root, requests: FilesRequestStore(containerURL: containerURL), generation: s.generation)
                }
                Self.forgetLooks(&s)
                s.isPaused = false
            }
            // Asked for in here: a pass over the data that was open before may just have made it.
            if FileManager.default.fileExists(atPath: root.path), areaId == nil || FilesCopyState.read(root: root)?.areaId != areaId { Self.removeCopy(root) }
            if isOtherAccount { Self.removeOpenedFiles(containerURL) }
            if let published, published.areaId != areaId {
                try? FileManager.default.removeItem(at: FileProviderBridgeContract.conversationTitlesURL(containerURL: containerURL))
            }
        }
        Self.removeLeftovers(beside: root)
        target?.requests.removeLeftovers()
        // After an app that was stopped in the middle of a copy. In order with the looks, which use it.
        queue.async { try? FileManager.default.removeItem(at: FilesCopy.stagingURL(root: root)) }
    }

    /// The data is about to be wiped: the copy goes, and is not made again before `resume()`.
    func empty(containerURL: URL) {
        swapLock.withLock {
            state.withLockUnchecked { s in
                s.generation += 1
                s.isPaused = true
                Self.forgetLooks(&s)
                guard let target = s.target else { return }
                s.target = Target(area: target.area, areaId: target.areaId, root: target.root, requests: target.requests, generation: s.generation)
            }
            Self.removeCopy(FilesCopy.rootURL(containerURL: containerURL))
            Self.removeOpenedFiles(containerURL)
        }
        ConversationManager.removeFileProviderTitles(containerURL: containerURL)
    }

    /// The data was wiped, or could not be: the copy is made from what there is now.
    func resume() {
        state.withLockUnchecked { $0.isPaused = false }
        changed(everything: true)
    }

    private static func forgetLooks(_ s: inout State) {
        s.paths = []
        s.looksAtModels = false
        s.looksAtSubscriptionModels = false
        s.looksAtEverything = false
        s.later = [:]
        s.subscriptionModelsAt = nil
        s.everythingAt = nil
        s.due = nil
        s.lookNumber += 1
    }

    /// What Files gave to other apps to open, and what they wrote that could not be saved.
    private static func removeOpenedFiles(_ containerURL: URL) {
        #if !targetEnvironment(macCatalyst)
            try? FileManager.default.removeItem(at: SharedFiles.mirrorURL(folderURL: SharedFiles.folderURL(containerURL: containerURL)))
        #endif
        let state = FileProviderBridgeContract.stateDirectoryURL(containerURL: containerURL)
        for name in [FileProviderBridgeContract.unsavedFolderName, FileProviderBridgeContract.unsavedStateFileName] {
            try? FileManager.default.removeItem(at: state.appendingPathComponent(name))
        }
    }

    /// Hidden first, which is one step however much there is, then removed.
    private static func removeCopy(_ root: URL) {
        let gone = root.deletingLastPathComponent().appendingPathComponent(goneName + UUID().uuidString, isDirectory: true)
        guard rename(root.path, gone.path) == 0 else {
            if errno != ENOENT { try? FileManager.default.removeItem(at: root) }
            return
        }
        DispatchQueue.global(qos: .utility).async { try? FileManager.default.removeItem(at: gone) }
    }

    private static func removeLeftovers(beside root: URL) {
        DispatchQueue.global(qos: .utility).async {
            let folder = root.deletingLastPathComponent()
            for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where name.hasPrefix(goneName) {
                try? FileManager.default.removeItem(at: folder.appendingPathComponent(name, isDirectory: true))
            }
        }
    }

    private static let goneName = ".FilesCopy-gone-"

    // MARK: What Changed

    /// Conversations changed, by path. What left the app's list is found without being named.
    func changed(conversations paths: Set<String> = []) {
        schedule { $0.paths.formUnion(paths) }
    }

    func changed(models: Bool) {
        schedule { $0.looksAtModels = $0.looksAtModels || models }
    }

    func changed(subscriptionModels: Bool) {
        schedule { $0.looksAtSubscriptionModels = $0.looksAtSubscriptionModels || subscriptionModels }
    }

    /// Looks at every item once, by size and time: after the list was made, and when the data area was opened.
    func changed(everything: Bool) {
        schedule { $0.looksAtEverything = $0.looksAtEverything || everything }
    }

    /// The next look is at `date`, or soon. One that is to come later does not hold it up.
    private func schedule(at date: Date? = nil, _ note: (inout State) -> Void) {
        let next = state.withLockUnchecked { s -> (due: DispatchTime, number: Int)? in
            guard s.target != nil, !s.isPaused else { return nil }
            note(&s)
            let due = DispatchTime.now() + (date.map { max($0.timeIntervalSinceNow, 0.1) } ?? s.batchDelay)
            if let earlier = s.due, earlier <= due { return nil }
            s.due = due
            s.lookNumber += 1
            return (due, s.lookNumber)
        }
        guard let next else { return }
        queue.asyncAfter(deadline: next.due) { [weak self] in self?.look(number: next.number) }
        #if !targetEnvironment(macCatalyst)
            if date == nil { FilesSignals.shared.expectChange() }
        #endif
    }

    /// Looks now at what is waiting, also at what was copied a moment ago: the app may be suspended soon.
    func finishNow() async {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                state.withLockUnchecked { s in
                    let soon = Date().addingTimeInterval(s.itemInterval)
                    // `!(a < b)`, not `<=`, for dates in this file: see Date+BackDeployedComparison.swift.
                    for (path, date) in s.later where !path.isEmpty && !(soon < date) {
                        s.later[path] = nil
                        s.paths.insert(path)
                    }
                    for path in s.paths { nextCopy[path] = nil }
                }
                look()
                continuation.resume()
            }
        }
    }

    // MARK: Looking

    /// `number` nil: now, whatever is scheduled.
    private func look(number: Int? = nil) {
        let (target, paths, models, subscriptionModels, everything, listProvider) = state.withLockUnchecked { s -> (Target?, Set<String>, Bool, Bool, Bool, @Sendable (any DataArea) -> List?) in
            guard number == nil || number == s.lookNumber, !s.isPaused else { return (nil, [], false, false, false, s.list) }
            s.due = nil
            let now = Date()
            if let date = s.everythingAt, !(now < date) { s.looksAtEverything = true }
            if let date = s.subscriptionModelsAt, !(now < date) || s.looksAtEverything {
                s.subscriptionModelsAt = nil
                s.looksAtSubscriptionModels = true
            }
            for (path, date) in s.later where !(now < date) || s.looksAtEverything {
                s.later[path] = nil
                if path.isEmpty { s.looksAtModels = true } else { s.paths.insert(path) }
            }
            if s.looksAtEverything { s.everythingAt = nil }
            defer {
                s.paths = []
                s.looksAtModels = false
                s.looksAtSubscriptionModels = false
                s.looksAtEverything = false
            }
            return (s.target, s.paths, s.looksAtModels, s.looksAtSubscriptionModels, s.looksAtEverything, s.list)
        }
        guard let target else { return }
        // Without a list nothing can be told. The next one that is adopted asks for everything.
        guard let list = listProvider(target.area) else { return }
        DataAreaItems.withoutMaterializing {
            var pass = Pass(target: target, waiting: waiting(in: target))
            begin(&pass)
            lookAtConversations(list, named: paths, everything: everything, &pass)
            if models || everything { lookAtModels(&pass) }
            if subscriptionModels || everything { lookAtSubscriptionModels(&pass) }
            guard isCurrent(target) else { return }
            if everything, !pass.isCutShort {
                if list.isWhole {
                    copyState?.isComplete = true
                    unfinishedLooks = 0
                } else {
                    // The whole list asks for everything itself when it is adopted. This is only for when that is missed.
                    pass.again = [10, 60, 300][min(unfinishedLooks, 2)]
                    unfinishedLooks += 1
                }
            }
            finish(&pass, saves: everything)
            if everything { failedLooks = pass.isCutShort ? failedLooks + 1 : 0 }
            putOff(pass)
        }
    }

    /// Each look at everything costs as much as the one before, so they get further apart while nothing can be written.
    static func pause(afterFailedLooks count: Int) -> TimeInterval { [60, 300, 1800][min(max(count, 1), 3) - 1] }

    /// What the pass could not do is looked at again later, and so is what was put off before.
    private func putOff(_ pass: Pass) {
        let again = pass.isCutShort ? Self.pause(afterFailedLooks: failedLooks) : pass.again
        let next = state.withLockUnchecked { s -> Date? in
            guard s.generation == pass.target.generation else { return nil }
            s.later.merge(pass.later) { min($0, $1) }
            if let date = pass.subscriptionModelsAgain.map({ Date().addingTimeInterval($0) }) {
                s.subscriptionModelsAt = min(s.subscriptionModelsAt ?? date, date)
            }
            if let date = again.map({ Date().addingTimeInterval($0) }) { s.everythingAt = min(s.everythingAt ?? date, date) }
            return (Array(s.later.values) + [s.subscriptionModelsAt, s.everythingAt].compactMap(\.self)).min()
        }
        if let next { schedule(at: next) { _ in } }
    }

    private struct Pass {
        let target: Target
        /// The requests not carried out yet, by the item's path and by the model's file name.
        let waiting: (conversations: [String: Bool], models: [String: Bool], subscriptionModels: [String: Bool])
        /// What Files has to list again: these conversations, the models, subscription models, or everything.
        var paths: Set<String> = []
        var modelsChanged = false
        var subscriptionModelsChanged = false
        var everythingChanged = false
        /// Something in the copy itself could not be written, so it does not say all there is.
        var isCutShort = false
        /// After how long to look at everything again.
        var again: TimeInterval?
        var subscriptionModelsAgain: TimeInterval?
        var copied = 0
        /// Items to look at again, and when. "" for the models.
        var later: [String: Date] = [:]
        /// The request that is carried out, when the pass is for it (`refresh`).
        var done: String?
    }

    /// The items with a request, and whether one of those deletes it. `done`: a request that is carried out.
    private func waiting(in target: Target, done: String? = nil) -> (conversations: [String: Bool], models: [String: Bool], subscriptionModels: [String: Bool]) {
        var conversations: [String: Bool] = [:]
        var models: [String: Bool] = [:]
        var subscriptionModels: [String: Bool] = [:]
        for request in target.requests.all() where request.areaId == target.areaId && request.id != done {
            if request.action.isModel {
                models[request.path] = (models[request.path] ?? false) || request.action.isDelete
            } else if request.action.isSubscriptionModel {
                subscriptionModels[request.path] = (subscriptionModels[request.path] ?? false) || request.action.isDelete
            } else {
                conversations[request.path] = (conversations[request.path] ?? false) || request.action.isDelete
            }
        }
        return (conversations, models, subscriptionModels)
    }

    /// Whether the item in the copy stays as the person sees it: they changed it in Files, maybe since the pass began. One
    /// that is not there, after the copy was made anew, is put in.
    private func isKept(_ destination: URL, isDeleted: Bool?) -> Bool { isDeleted.map { $0 || !Self.isMissing(destination) } ?? false }

    private func isCurrent(_ target: Target) -> Bool { state.withLockUnchecked { $0.generation == target.generation } }

    private func begin(_ pass: inout Pass) {
        let target = pass.target
        if catalogGeneration != target.generation {
            catalogGeneration = target.generation
            catalog = FilesCopyCatalog.read(root: target.root, areaId: target.areaId)
            writtenState = FilesCopyState.read(root: target.root).flatMap { $0.areaId == target.areaId ? $0 : nil }
            copyState = writtenState
            nextCopy = [:]
            unfinishedLooks = 0
        } else if !FileManager.default.fileExists(atPath: target.root.path) {
            // Wiped while the app runs.
            catalog = nil
            copyState = nil
            writtenState = nil
        }
        catalog = catalog ?? FilesCopyCatalog(areaId: target.areaId)
        copyState = copyState ?? FilesCopyState(areaId: target.areaId, isComplete: false)
        guard !FileManager.default.fileExists(atPath: target.root.path) else { return }
        do {
            try FileManager.default.createDirectory(at: target.root, withIntermediateDirectories: true)
            var root = target.root
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try root.setResourceValues(values)
        } catch { failed(error, "the folder", &pass) }
        pass.everythingChanged = true
    }

    private func finish(_ pass: inout Pass, saves: Bool) {
        guard isCurrent(pass.target) else { return }
        // A state that is not saved yet only means that items are copied again at the next launch.
        if saves || Date().timeIntervalSince(catalogSavedAt) > 30 {
            do {
                try inCopy(pass.target) { try writeCatalog(pass.target) }
                catalogSavedAt = Date()
            } catch { failed(error, "catalog.json", &pass) }
        }
        if copyState != writtenState {
            do {
                try inCopy(pass.target) { try copyState?.write(root: pass.target.root) }
                // What cannot be copied is signaled with its folder.
                if copyState?.isComplete != writtenState?.isComplete { pass.everythingChanged = true }
                if copyState?.refusedModels != writtenState?.refusedModels { pass.modelsChanged = true }
                if copyState?.refusedSubscriptionModels != writtenState?.refusedSubscriptionModels { pass.subscriptionModelsChanged = true }
                writtenState = copyState
            } catch { failed(error, "copy.json", &pass) }
        }
        #if !targetEnvironment(macCatalyst)
            if pass.everythingChanged { return SharedFilesDomain.signalChanges() }
            if !pass.paths.isEmpty { SharedFilesDomain.signalChanges(inConversations: pass.paths) }
            if pass.modelsChanged { SharedFilesDomain.signalCloudModelChanges() }
            if pass.subscriptionModelsChanged { SharedFilesDomain.signalSubscriptionModelChanges() }
        #endif
    }

    private func writeCatalog(_ target: Target) throws {
        try catalog?.write(root: target.root)
        catalogWrites += 1
    }

    /// Runs `body` unless the copy went away meanwhile.
    @discardableResult
    private func inCopy(_ target: Target, _ body: () throws -> Void) rethrows -> Bool {
        try swapLock.withLock {
            guard isCurrent(target) else { return false }
            try body()
            return true
        }
    }

    private func failed(_ error: Error, _ what: String, _ pass: inout Pass) {
        pass.isCutShort = true
        log(error, "cannot write \(what)")
    }

    private func log(_ error: Error, _ what: String) {
        let error = error as NSError
        guard loggedErrors.count < 100, loggedErrors.insert("\(what) \(error.domain) \(error.code)").inserted else { return }
        Logger.app.errorFile("[FilesCopy] \(what): \(error.domain) \(error.code)")
    }

    // MARK: Conversations

    private func lookAtConversations(_ list: List, named: Set<String>, everything: Bool, _ pass: inout Pass) {
        let target = pass.target
        let known = Set((catalog?.conversations ?? [:]).keys)
        var held: Set<String>?
        if everything {
            let found = Self.packages(under: FilesCopy.conversationsURL(root: target.root))
            held = found
        }
        for path in known.union(held ?? []) where list.packages[path] == nil && pass.waiting.conversations[path] == nil {
            guard isCurrent(target) else { return }
            if isGone(path, in: target) { remove(path, &pass) }
        }
        // Newest first: the folders are dates.
        for path in everything ? list.packages.keys.sorted(by: >) : named.filter({ list.packages[$0] != nil }) {
            guard isCurrent(target), !pass.isCutShort else { return }
            let copied = pass.copied
            autoreleasepool { lookAt(path, isHeld: held.map { $0.contains(path) } ?? true, &pass) }
            // For an app that is stopped in the middle. Only when this one was copied, not for each that follows.
            if everything, pass.copied != copied, pass.copied % 200 == 0 { try? inCopy(target) { try writeCatalog(target) } }
        }
    }

    /// Deleted, or really not there. A list without an item can also be one that is not whole yet.
    private func isGone(_ path: String, in target: Target) -> Bool {
        let package = target.area.conversationsURL.appendingPathComponent(path, isDirectory: true)
        if Self.isMissing(package) { return true }
        if Self.lstatError(package) == 0, Self.isMissing(ConversationPackage.jsonlURL(package: package)) { return true }
        let copy = FilesCopy.conversationsURL(root: target.root).appendingPathComponent(path, isDirectory: true)
        guard let id = Self.conversationId(ofPackage: FDConvStore.packageStatus(of: package) == .downloaded ? package : copy),
              ConversationDeletion.isValidMarkerConversationId(id)
        else { return false }
        // Whether there is one is enough. Reading it would hold up iCloud, or download it.
        return !Self.isMissing(ConversationDeletion.markerURL(root: target.area.conversationsURL, conversationId: id))
    }

    /// `FDConvStore.conversationId(ofPackage:)` coordinates its read, which would hold up iCloud.
    private static func conversationId(ofPackage package: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: ConversationPackage.jsonlURL(package: package)) else { return nil }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 1 << 16), let line = head.split(separator: UInt8(ascii: "\n"), maxSplits: 1).first else { return nil }
        return ConversationFileContents.parse(Data(line) + Data("\n".utf8)).header?.id?.lowercased()
    }

    private func lookAt(_ path: String, isHeld: Bool, isForced: Bool = false, _ pass: inout Pass) {
        let target = pass.target
        if let isDeleted = pass.waiting.conversations[path], isDeleted || isHeld { return }
        let source = target.area.conversationsURL.appendingPathComponent(path, isDirectory: true)
        let known = isHeld && !isForced ? catalog?.conversations[path] : nil
        switch FDConvStore.packageStatus(of: source) {
        case .missing:
            // Also what cannot be looked at counts as missing there. Only what is really gone is left out.
            guard !Self.isMissing(source) else { return }
            let packageError = Self.lstatError(source)
            let reason = packageError == 0 ? Self.lstatError(ConversationPackage.jsonlURL(package: source)) : packageError
            if reason == EDEADLK {
                if known?.state != .notDownloaded { putPlaceholder(path, .notDownloaded, &pass) }
            } else {
                refuse(path, NSError(domain: NSPOSIXErrorDomain, code: Int(reason == 0 ? ENOENT : reason)), &pass)
            }
        case .notDownloaded:
            if known?.state != .notDownloaded { putPlaceholder(path, .notDownloaded, &pass) }
        case .downloaded:
            let stamp = Self.stamp(ofPackage: source)
            if let known, known.stamp == stamp, known.state == .copied || known.state == .incomplete { return }
            if !isForced, let next = nextCopy[path], next > Date() {
                pass.later[path] = next
                return
            }
            copy(path, from: source, stamp: stamp, &pass)
        }
    }

    private func copy(_ path: String, from source: URL, stamp: String, _ pass: inout Pass) {
        let target = pass.target
        let destination = FilesCopy.conversationsURL(root: target.root).appendingPathComponent(path, isDirectory: true)
        let staging = FilesCopy.stagingURL(root: target.root).appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        do {
            let isIncomplete = try FilesCopy.clonePackage(source, to: staging)
            state.withLockUnchecked { $0.beforeSwap }?(path)
            var isWaiting = false
            let isIn = try inCopy(target) {
                isWaiting = isKept(destination, isDeleted: waiting(in: target, done: pass.done).conversations[path])
                guard !isWaiting else { return }
                try FilesCopy.swap(staging, into: destination)
                unlink(FilesCopy.placeholderURL(for: destination).path)
            }
            guard isIn, !isWaiting else { return }
            catalog?.conversations[path] = .init(stamp: stamp, state: isIncomplete ? .incomplete : .copied)
            copyState?.unreadableConversations[path] = nil
            nextCopy[path] = Date().addingTimeInterval(state.withLockUnchecked { $0.itemInterval })
            pass.copied += 1
            pass.paths.insert(path)
        } catch {
            let status = FDConvStore.packageStatus(of: source)
            if status == .missing { return }
            if status == .notDownloaded || DataAreaItems.isEvicted(error) { return putPlaceholder(path, .notDownloaded, &pass) }
            refuse(path, error as NSError, &pass)
        }
    }

    /// The conversation is there but cannot be copied. It is listed in Files with the reason, and tried again later.
    private func refuse(_ path: String, _ cause: NSError, _ pass: inout Pass) {
        log(cause, "cannot copy a conversation")
        pass.later[path] = Date().addingTimeInterval(600)
        // What Files has of it from before is better than nothing.
        let destination = FilesCopy.conversationsURL(root: pass.target.root).appendingPathComponent(path, isDirectory: true)
        let held = catalog?.conversations[path]?.state
        if held == .copied || held == .incomplete, FileManager.default.fileExists(atPath: destination.path) { return }
        copyState?.unreadableConversations[path] = .init(errorDomain: cause.domain, errorCode: cause.code)
        if held != .refused { putPlaceholder(path, .refused, &pass) }
    }

    /// 0 when something is at `url`. `FileManager.fileExists` answers no to every error.
    private static func lstatError(_ url: URL) -> Int32 {
        var info = stat()
        return lstat(url.path, &info) == 0 ? 0 : errno
    }

    /// Neither the item nor its placeholder is there, for certain.
    private static func isMissing(_ url: URL) -> Bool {
        lstatError(url) == ENOENT && lstatError(FilesCopy.placeholderURL(for: url)) == ENOENT
    }

    private func putPlaceholder(_ path: String, _ itemState: FilesCopyCatalog.Item.State, _ pass: inout Pass) {
        let destination = FilesCopy.conversationsURL(root: pass.target.root).appendingPathComponent(path, isDirectory: true)
        do {
            var isWaiting = false
            let isIn = try inCopy(pass.target) {
                isWaiting = isKept(destination, isDeleted: waiting(in: pass.target, done: pass.done).conversations[path])
                if !isWaiting { try Self.replaceByPlaceholder(destination) }
            }
            guard isIn, !isWaiting else { return }
            catalog?.conversations[path] = .init(stamp: "", state: itemState)
            if itemState != .refused { copyState?.unreadableConversations[path] = nil }
            pass.paths.insert(path)
        } catch { failed(error, "a placeholder", &pass) }
    }

    private static func replaceByPlaceholder(_ destination: URL) throws {
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: FilesCopy.placeholderURL(for: destination))
        do { try FileManager.default.removeItem(at: destination) } catch CocoaError.fileNoSuchFile {}
    }

    private func remove(_ path: String, _ pass: inout Pass) {
        let folder = FilesCopy.conversationsURL(root: pass.target.root)
        let destination = folder.appendingPathComponent(path, isDirectory: true)
        guard inCopy(pass.target, {
            try? FileManager.default.removeItem(at: destination)
            unlink(FilesCopy.placeholderURL(for: destination).path)
            // The folders of its date, when it was the last there.
            var parent = destination.deletingLastPathComponent()
            while parent.path.hasPrefix(folder.path + "/"), rmdir(parent.path) == 0 { parent = parent.deletingLastPathComponent() }
        }) else { return }
        catalog?.conversations[path] = nil
        copyState?.unreadableConversations[path] = nil
        nextCopy[path] = nil
        pass.paths.insert(path)
    }

    /// The paths of the packages under `root`, placeholders too.
    private static func packages(under root: URL) -> Set<String> {
        var result: Set<String> = []
        var folders = [""]
        while let folder = folders.popLast() {
            let url = folder.isEmpty ? root : root.appendingPathComponent(folder, isDirectory: true)
            for item in DataAreaItems.list(in: url) {
                let path = folder.isEmpty ? item.name : "\(folder)/\(item.name)"
                if item.url.pathExtension.lowercased() == ConversationFileFormat.packageExtension {
                    result.insert(path)
                } else if item.isDirectory { folders.append(path) }
            }
        }
        return result
    }

    /// Changes whenever the package does (including `attachments/` and recursive `files/`). Taken before the package is
    /// copied, so one that changes meanwhile is copied again.
    static func stamp(ofPackage package: URL) -> String {
        let attachments = DataAreaItems.list(in: package.appendingPathComponent(ConversationFileFormat.attachmentsDirectoryName, isDirectory: true))
            .map { "\($0.name)|\($0.status == .downloaded)" }.sorted()
        let attachmentDigest = attachments.isEmpty ? "" : SHA256.hash(data: Data(attachments.joined(separator: "\n").utf8))
            .prefix(8).map { String(format: "%02x", $0) }.joined()
        return stamp(ofFile: ConversationPackage.jsonlURL(package: package)) + "|" + attachmentDigest + "|" + filesStamp(of: package)
    }

    private static func filesStamp(of package: URL) -> String {
        let filesURL = ConversationPackage.filesURL(package: package)
        guard !ConversationPackage.isSymbolicLink(filesURL) else { return "" }
        switch DataAreaItems.status(of: filesURL) {
        case .missing:
            return ""
        case .notDownloaded:
            return "nd"
        case .downloaded:
            var lines: [String] = []
            func walk(_ dir: URL, prefix: String) {
                guard !ConversationPackage.isSymbolicLink(dir) else { return }
                let items: [DataAreaItem]
                do {
                    items = try DataAreaItems.contents(of: dir)
                } catch {
                    if DataAreaItems.isEvicted(error) {
                        lines.append("\(prefix.isEmpty ? "files" : prefix)|d|0")
                    }
                    return
                }
                for item in items {
                    guard !ConversationPackage.isSymbolicLink(item.url) else { continue }
                    let rel = prefix.isEmpty ? item.name : "\(prefix)/\(item.name)"
                    if item.status == .notDownloaded {
                        lines.append("\(rel)|\(item.isDirectory ? "d" : "f")|0")
                    } else if item.isDirectory {
                        lines.append("\(rel)|d|1")
                        walk(item.url, prefix: rel)
                    } else {
                        lines.append("\(rel)|f|1|\(stamp(ofFile: item.url))")
                    }
                }
            }
            walk(filesURL, prefix: "")
            lines.sort()
            return SHA256.hash(data: Data((["files"] + lines).joined(separator: "\n").utf8))
                .prefix(8).map { String(format: "%02x", $0) }.joined()
        }
    }

    static func stamp(ofFile url: URL) -> String {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return "" }
        return "\(info.st_size)|\(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec)|\(info.st_ino)"
    }

    // MARK: Models

    private func lookAtModels(_ pass: inout Pass) {
        let target = pass.target
        let items: [DataAreaItem]
        do { items = try DataAreaItems.contents(of: target.area.modelsURL) } catch {
            // No folder in a data area that is there otherwise: no models. Anything else is not known, so Files keeps what
            // it has, and a copy that was never whole does not become so.
            guard Self.isMissing(target.area.modelsURL), Self.lstatError(target.area.conversationsURL) == 0 else {
                log(error, "cannot list the models")
                pass.isCutShort = true
                return
            }
            items = []
        }
        var deleted: Set<String> = []
        for item in DataAreaItems.list(in: target.area.deletedURL) {
            if let marker = SmallFileKind.parseMarkerName(item.name), marker.kind == .model { deleted.insert(marker.id.lowercased()) }
        }
        let held = Set(DataAreaItems.list(in: FilesCopy.modelsURL(root: target.root)).map(\.name))
        var here: Set<String> = []
        for item in items where !item.isDirectory {
            guard let id = SmallFileKind.model.parseFileName(item.name), !deleted.contains(id.lowercased()) else { continue }
            guard isCurrent(target), !pass.isCutShort else { return }
            here.insert(item.name)
            lookAt(model: item.name, id: id, isHeld: held.contains(item.name), &pass)
        }
        let known = held.union((catalog?.models ?? [:]).keys).union((copyState?.refusedModels ?? [:]).keys)
        for name in known where !here.contains(name) && pass.waiting.models[name] == nil {
            putModel(name, nil, .refused, stamp: nil, &pass)
        }
    }

    private func lookAt(model name: String, id: String, isHeld: Bool, isForced: Bool = false, _ pass: inout Pass) {
        let target = pass.target
        if let isDeleted = pass.waiting.models[name], isDeleted || isHeld { return }
        let source = target.area.modelsURL.appendingPathComponent(name, isDirectory: false)
        let known = isForced ? nil : catalog?.models[name]
        func refuse(_ reason: FilesCopyState.RefusedModel.Reason, name shown: String? = nil, error: NSError? = nil, modifiedMs: Int64? = nil, stamp: String) {
            putModel(name, nil, .refused, stamp: stamp, &pass)
            copyState?.refusedModels[name] = .init(
                reason: reason, name: shown, errorDomain: error?.domain, errorCode: error?.code, modifiedMs: modifiedMs,
            )
        }
        switch DataAreaItems.status(of: source) {
        case .missing:
            break
        case .notDownloaded:
            if known?.state != .notDownloaded || !isHeld { putModel(name, nil, .notDownloaded, stamp: "", &pass) }
        case .downloaded:
            let stamp = Self.stamp(ofFile: source)
            if let known, known.stamp == stamp, known.state == .refused ? copyState?.refusedModels[name] != nil : isHeld { return }
            let data: Data
            do { data = try Data(contentsOf: source) } catch {
                let error = error as NSError
                let cause = error.userInfo[NSUnderlyingErrorKey] as? NSError ?? error
                switch (cause.domain, cause.code) {
                case (NSPOSIXErrorDomain, Int(ENOENT)): return
                case (NSPOSIXErrorDomain, Int(EDEADLK)): return putModel(name, nil, .notDownloaded, stamp: "", &pass)
                default:
                    // No stamp: read again at the next look.
                    refuse(.unreadable, error: cause, stamp: "")
                    pass.later[""] = Date().addingTimeInterval(60)
                    return
                }
            }
            // The key never gets into the App Group, not for a moment: only what is safe to hand out is written.
            switch FilesModelFile(data: data, storedSecrets: ModelManager.shared.secretStore.allModelSecrets(for: id)) {
            case let .usable(_, data, isCleaned):
                putModel(name, data, isCleaned ? .cleaned : .copied, stamp: stamp, &pass)
            case let .unusable(keepsKey, payload, shown):
                refuse(keepsKey ? .keepsKey : .damaged, name: shown, modifiedMs: payload?.effectiveModifiedMs, stamp: stamp)
            }
        }
    }

    /// Puts a model's safe contents into the copy, or its placeholder, or takes it out. `stamp` nil: it is gone.
    private func putModel(_ name: String, _ data: Data?, _ itemState: FilesCopyCatalog.Item.State, stamp: String?, _ pass: inout Pass) {
        let destination = FilesCopy.modelsURL(root: pass.target.root).appendingPathComponent(name, isDirectory: false)
        do {
            var isWaiting = false
            let isIn = try inCopy(pass.target) {
                isWaiting = isKept(destination, isDeleted: waiting(in: pass.target, done: pass.done).models[name])
                guard !isWaiting else { return }
                if let data {
                    let staging = FilesCopy.stagingURL(root: pass.target.root)
                    try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
                    let file = staging.appendingPathComponent(UUID().uuidString, isDirectory: false)
                    defer { unlink(file.path) }
                    try data.write(to: file)
                    try FilesCopy.swap(file, into: destination)
                    unlink(FilesCopy.placeholderURL(for: destination).path)
                } else if itemState == .notDownloaded {
                    try Self.replaceByPlaceholder(destination)
                } else {
                    unlink(destination.path)
                    unlink(FilesCopy.placeholderURL(for: destination).path)
                }
            }
            guard isIn, !isWaiting else { return }
            catalog?.models[name] = stamp.map { .init(stamp: $0, state: itemState) }
            copyState?.refusedModels[name] = nil
            pass.modelsChanged = true
        } catch { failed(error, "a model", &pass) }
    }

    // MARK: Subscription Models

    private func lookAtSubscriptionModels(_ pass: inout Pass) {
        let target = pass.target
        let items: [DataAreaItem]
        do { items = try DataAreaItems.contents(of: target.area.managedModelsURL) } catch {
            guard Self.isMissing(target.area.managedModelsURL), Self.lstatError(target.area.conversationsURL) == 0 else {
                log(error, "cannot list the subscription models")
                pass.isCutShort = true
                return
            }
            items = []
        }
        var deleted: Set<String> = []
        for item in DataAreaItems.list(in: target.area.deletedURL) {
            if let marker = SmallFileKind.parseMarkerName(item.name), marker.kind == .managedModel { deleted.insert(marker.id.lowercased()) }
        }
        let held = Set(DataAreaItems.list(in: FilesCopy.managedModelsURL(root: target.root)).map(\.name))
        var here: Set<String> = []
        for item in items where !item.isDirectory {
            guard let id = SmallFileKind.managedModel.parseFileName(item.name), !deleted.contains(id.lowercased()) else { continue }
            guard isCurrent(target), !pass.isCutShort else { return }
            here.insert(item.name)
            lookAt(subscriptionModel: item.name, isHeld: held.contains(item.name), &pass)
        }
        let known = held.union((catalog?.subscriptionModels ?? [:]).keys).union((copyState?.refusedSubscriptionModels ?? [:]).keys)
        for name in known where !here.contains(name) && pass.waiting.subscriptionModels[name] == nil {
            putSubscriptionModel(name, nil, .refused, stamp: nil, &pass)
        }
    }

    private func lookAt(subscriptionModel name: String, isHeld: Bool, isForced: Bool = false, _ pass: inout Pass) {
        let target = pass.target
        if let isDeleted = pass.waiting.subscriptionModels[name], isDeleted || isHeld { return }
        let source = target.area.managedModelsURL.appendingPathComponent(name, isDirectory: false)
        let known = isForced ? nil : catalog?.subscriptionModels[name]
        func refuse(_ reason: FilesCopyState.RefusedModel.Reason, name shown: String? = nil, error: NSError? = nil, modifiedMs: Int64? = nil, stamp: String) {
            putSubscriptionModel(name, nil, .refused, stamp: stamp, &pass)
            copyState?.refusedSubscriptionModels[name] = .init(
                reason: reason, name: shown, errorDomain: error?.domain, errorCode: error?.code, modifiedMs: modifiedMs,
            )
        }
        switch DataAreaItems.status(of: source) {
        case .missing:
            break
        case .notDownloaded:
            if known?.state != .notDownloaded || !isHeld { putSubscriptionModel(name, nil, .notDownloaded, stamp: "", &pass) }
        case .downloaded:
            let stamp = Self.stamp(ofFile: source)
            if let known, known.stamp == stamp, known.state == .refused ? copyState?.refusedSubscriptionModels[name] != nil : isHeld { return }
            let data: Data
            do { data = try Data(contentsOf: source) } catch {
                let error = error as NSError
                let cause = error.userInfo[NSUnderlyingErrorKey] as? NSError ?? error
                switch (cause.domain, cause.code) {
                case (NSPOSIXErrorDomain, Int(ENOENT)): return
                case (NSPOSIXErrorDomain, Int(EDEADLK)): return putSubscriptionModel(name, nil, .notDownloaded, stamp: "", &pass)
                default:
                    refuse(.unreadable, error: cause, stamp: "")
                    pass.subscriptionModelsAgain = 60
                    return
                }
            }
            switch FilesManagedModelFile(data: data) {
            case let .usable(_, safeData):
                putSubscriptionModel(name, safeData, .copied, stamp: stamp, &pass)
            case let .unusable(keepsKey, file, shown):
                refuse(keepsKey ? .keepsKey : .damaged, name: shown, modifiedMs: file?.effectiveModifiedMs, stamp: stamp)
            }
        }
    }

    /// Puts a subscription model's validated contents into the copy, or its placeholder, or takes it out. `stamp` nil: gone.
    private func putSubscriptionModel(_ name: String, _ data: Data?, _ itemState: FilesCopyCatalog.Item.State, stamp: String?, _ pass: inout Pass) {
        let destination = FilesCopy.managedModelsURL(root: pass.target.root).appendingPathComponent(name, isDirectory: false)
        do {
            var isWaiting = false
            let isIn = try inCopy(pass.target) {
                isWaiting = isKept(destination, isDeleted: waiting(in: pass.target, done: pass.done).subscriptionModels[name])
                guard !isWaiting else { return }
                if let data {
                    let staging = FilesCopy.stagingURL(root: pass.target.root)
                    try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
                    let file = staging.appendingPathComponent(UUID().uuidString, isDirectory: false)
                    defer { unlink(file.path) }
                    try data.write(to: file)
                    try FilesCopy.swap(file, into: destination)
                    unlink(FilesCopy.placeholderURL(for: destination).path)
                } else if itemState == .notDownloaded {
                    try Self.replaceByPlaceholder(destination)
                } else {
                    unlink(destination.path)
                    unlink(FilesCopy.placeholderURL(for: destination).path)
                }
            }
            guard isIn, !isWaiting else { return }
            catalog?.subscriptionModels[name] = stamp.map { .init(stamp: $0, state: itemState) }
            copyState?.refusedSubscriptionModels[name] = nil
            pass.subscriptionModelsChanged = true
        } catch { failed(error, "a subscription model", &pass) }
    }

    // MARK: After A Request

    enum RefreshKind: Sendable { case conversation, cloudModel, subscriptionModel }

    /// Makes one item of the copy again, whatever the app's list says, after request `id` for it was carried out. Not on
    /// the main thread. An item with more requests waiting is left as the person sees it.
    func refresh(_ path: String, isModel: Bool, done id: String) {
        refresh(path, kind: isModel ? .cloudModel : .conversation, done: id)
    }

    func refresh(_ path: String, kind: RefreshKind, done id: String) {
        queue.sync {
            guard let target else { return }
            DataAreaItems.withoutMaterializing {
                var pass = Pass(target: target, waiting: waiting(in: target, done: id))
                pass.done = id
                switch kind {
                case .conversation:
                    guard pass.waiting.conversations[path] == nil else { return }
                case .cloudModel:
                    guard pass.waiting.models[path] == nil else { return }
                case .subscriptionModel:
                    guard pass.waiting.subscriptionModels[path] == nil else { return }
                }
                begin(&pass)
                switch kind {
                case .cloudModel:
                    guard let modelId = SmallFileKind.model.parseFileName(path) else { return }
                    let source = target.area.modelsURL.appendingPathComponent(path, isDirectory: false)
                    if DataAreaItems.status(of: source) == .missing || SmallFileStore.hasDeletionMarker(id: modelId, kind: .model, in: target.area) {
                        putModel(path, nil, .refused, stamp: nil, &pass)
                    } else {
                        lookAt(model: path, id: modelId, isHeld: false, isForced: true, &pass)
                    }
                case .subscriptionModel:
                    guard let modelId = SmallFileKind.managedModel.parseFileName(path) else { return }
                    let source = target.area.managedModelsURL.appendingPathComponent(path, isDirectory: false)
                    if DataAreaItems.status(of: source) == .missing || SmallFileStore.hasDeletionMarker(id: modelId, kind: .managedModel, in: target.area) {
                        putSubscriptionModel(path, nil, .refused, stamp: nil, &pass)
                    } else {
                        lookAt(subscriptionModel: path, isHeld: false, isForced: true, &pass)
                    }
                case .conversation:
                    if isGone(path, in: target) {
                        remove(path, &pass)
                    } else {
                        lookAt(path, isHeld: false, isForced: true, &pass)
                    }
                }
                finish(&pass, saves: false)
                putOff(pass)
            }
        }
    }

    // MARK: Tests

    static func makeForTesting(batchDelay: TimeInterval = 0, itemInterval: TimeInterval = 0, list: @escaping @Sendable (any DataArea) -> List?) -> FilesCopyKeeper {
        let keeper = FilesCopyKeeper()
        keeper.state.withLockUnchecked { s in
            s.batchDelay = batchDelay
            s.itemInterval = itemInterval
            s.list = list
        }
        return keeper
    }

    func setBeforeSwapForTesting(_ hook: (@Sendable (String) -> Void)?) { state.withLockUnchecked { $0.beforeSwap = hook } }

    var catalogWritesForTesting: Int { queue.sync { catalogWrites } }
    var nextLookAtEverythingForTesting: Date? { state.withLockUnchecked { $0.everythingAt } }

    func closeForTesting() {
        state.withLockUnchecked { s in
            s.generation += 1
            s.target = nil
        }
        queue.sync {}
    }

    /// Waits until everything asked for so far was looked at (not for what is put off to a later moment).
    func drainForTesting() async {
        await withCheckedContinuation { continuation in
            queue.async {
                self.look()
                continuation.resume()
            }
        }
    }
}
