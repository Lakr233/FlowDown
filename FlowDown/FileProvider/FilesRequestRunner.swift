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
    }

    private struct State {
        var isWoken = false
        var retries: [String: Retry] = [:]
        var logged: Set<String> = []
        var stepHook: (@Sendable (Step, FilesRequest) throws -> Void)?
    }

    /// What a carried out request needs once the archive has it.
    private enum Result {
        case done(path: String?, conversationId: String?)
        case superseded(String)
        case waiting(URL)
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
    /// `limit` it goes on by itself.
    func run(whileSwitching: Bool = false, waitingAtMost limit: TimeInterval) async {
        let waiting = OSAllocatedUnfairLock<CheckedContinuation<Void, Never>?>(uncheckedState: nil)
        await withCheckedContinuation { continuation in
            waiting.withLockUnchecked { $0 = continuation }
            let resume: @Sendable () -> Void = {
                waiting.withLockUnchecked { value in
                    defer { value = nil }
                    return value
                }?.resume()
            }
            Task.detached(priority: .utility) { [self] in
                await run(whileSwitching: whileSwitching)
                resume()
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + limit, execute: resume)
        }
    }

    /// Carries out what can be now. `whileSwitching`: called by the switch itself, before it touches the data.
    func run(whileSwitching: Bool = false) async {
        await gate.withLock {
            state.withLockUnchecked { $0.isWoken = false }
            guard let target = FilesCopyKeeper.shared.target else { return }
            // Read before the look at the switch: a switch closes the target, and a request says whose it is.
            let requests = target.requests.all().filter { $0.areaId == target.areaId }
            guard !requests.isEmpty else { return }
            guard whileSwitching || !DataAreaSwitchCoordinator.shared.isTransitioning else {
                return DataAreaSwitchCoordinator.shared.whenTransitionFinished { FilesRequestRunner.shared.wake() }
            }
            var blocked: Set<String> = []
            var nextLook: Date?
            var changed = false
            var index = 0
            var waiting = requests
            while index < waiting.count {
                let request = waiting[index]
                index += 1
                guard FilesCopyKeeper.shared.target?.areaId == target.areaId else { break }
                let retry = state.withLockUnchecked { $0.retries[request.id] }
                guard blocked.isDisjoint(with: request.itemKeys), retry.map({ $0.date <= Date() }) ?? true else {
                    blocked.formUnion(request.itemKeys)
                    if let retry { nextLook = min(nextLook ?? retry.date, retry.date) }
                    continue
                }
                do {
                    try step(.begun, request)
                    let result = try await carryOut(request, in: target)
                    if case let .waiting(url) = result {
                        await onQueue { _ = try? target.area.startDownloading(url) }
                        note("waits for a download", request)
                        blocked.formUnion(request.itemKeys)
                        // Its arrival wakes this too.
                        let later = Date().addingTimeInterval(60)
                        nextLook = min(nextLook ?? later, later)
                        continue
                    }
                    try step(.archived, request)
                    try await finish(request, result, in: target, later: &waiting, from: index)
                    changed = true
                } catch is StoppedForTesting {
                    return
                } catch {
                    if Self.isHopeless(error) {
                        // It would never work, and everything after it for the same item would wait for ever.
                        Logger.app.errorFile("[FilesRequests] \(request.action.rawValue) dropped: \(error)")
                        await onQueue { FilesCopyKeeper.shared.refresh(request.path, isModel: request.action.isModel, done: request.id) }
                        try? target.requests.remove(request)
                        changed = true
                        continue
                    }
                    let delay = min((retry?.delay ?? 2.5) * 2, 3600)
                    let date = Date().addingTimeInterval(delay)
                    state.withLockUnchecked { $0.retries[request.id] = Retry(delay: delay, date: date) }
                    nextLook = min(nextLook ?? date, date)
                    note("failed, tried again in \(Int(delay)) s or later: \(error)", request)
                    blocked.formUnion(request.itemKeys)
                }
            }
            if let nextLook { wake(after: max(nextLook.timeIntervalSinceNow, 0.5)) }
            guard changed else { return }
            #if !targetEnvironment(macCatalyst)
                SharedFilesDomain.signalChanges()
            #endif
        }
    }

    /// The person wiped the data: every change waiting goes too, and the copy.
    func wipe() async {
        await gate.withLock {
            guard let containerURL = FDConvDataArea.fileProviderContainerURLProvider() else { return }
            await onQueue {
                let count = FilesRequestStore(containerURL: containerURL).removeAll()
                if count > 0 { Logger.app.infoFile("[FilesRequests] data wiped: \(count) changes from Files dropped") }
                FilesCopyKeeper.shared.empty(containerURL: containerURL)
            }
            state.withLockUnchecked { $0.retries = [:] }
        }
    }

    // MARK: One Request

    private func carryOut(_ request: FilesRequest, in target: FilesCopyKeeper.Target) async throws -> Result {
        if request.action == .deleteConversation { return try await delete(request, in: target.area) }
        let outcome = try await onQueue {
            try FilesRequestArchive.carryOut(
                request, payload: target.requests.payloadURL(of: request), in: target.area, secretStore: ModelManager.shared.secretStore,
            )
        }
        switch outcome {
        case let .waiting(url):
            return .waiting(url)
        case let .superseded(reason):
            if request.action.isModel { await SmallFilesCoordinator.shared.reloadNow(kinds: [.model]) }
            return .superseded(reason)
        case let .done(path, conversationId):
            if request.action.isModel {
                await SmallFilesCoordinator.shared.reloadNow(kinds: [.model])
            } else if let conversationId {
                let package = target.area.conversationsURL.appendingPathComponent(path ?? request.path, isDirectory: true)
                await MainActor.run {
                    ConversationManager.shared.conversationFileWritten(conversationId, packageURL: package)
                    // An open conversation shows it at once.
                    ConversationSessionManager.shared.cachedSession(for: conversationId)?.engine?.watcher?.check()
                }
            }
            return .done(path: path, conversationId: conversationId)
        }
    }

    /// A delete is FlowDown's own, with the time it was made in Files. A conversation that went on after that stays, as when
    /// any device deletes one that another still writes to.
    private func delete(_ request: FilesRequest, in area: any DataArea) async throws -> Result {
        let root = area.conversationsURL
        enum Look { case result(Result), package(URL, id: String) }
        let look = try await onQueue { () throws -> Look in
            switch FilesRequestArchive.place(of: request, in: area) {
            case let .notDownloaded(url): return .result(.waiting(url))
            case .missing(deletedAt: _?): return .result(.done(path: nil, conversationId: nil))
            case .missing(deletedAt: nil): return .result(.superseded("the conversation is gone"))
            case let .here(package):
                let contents = try ConversationFileContents.parse(DataAreaFiles.read(ConversationPackage.jsonlURL(package: package)))
                guard !ConversationDeletion.hasRecords(after: request.createdMs, in: contents) else {
                    return .result(.superseded("the conversation went on after it was deleted in Files"))
                }
                guard let id = contents.header?.id?.lowercased() ?? request.conversationId, ConversationDeletion.isValidMarkerConversationId(id) else {
                    throw FilesChangeError.invalidDocument("the conversation has no valid id")
                }
                return .package(package, id: id)
            }
        }
        guard case let .package(package, id) = look else {
            if case let .result(result) = look { return result }
            return .superseded("")
        }
        let isListed = await MainActor.run { () -> Bool in
            let manager = ConversationManager.shared
            guard manager.files.activeReconciler?.area === area, let listed = manager.files.entry(for: id) else { return false }
            manager.deleteConversationInDataArea(
                identifier: listed.id, session: ConversationSessionManager.shared.cachedSession(for: listed.id),
                package: package, root: root, deletedInFilesAt: request.createdMs,
            )
            return true
        }
        try await onQueue {
            try DataAreaQueue.conversation(id).run("carry out a delete from Files") {
                // Without a list yet (woken in the background), or when the app's delete was stopped half-way.
                let marker = ConversationDeletion.marker(at: ConversationDeletion.markerURL(root: root, conversationId: id))
                if !isListed || marker == nil || FDConvStore.packageStatus(of: package) == .downloaded {
                    try ConversationDeletion.delete(conversationId: id, package: package, root: root, deletedAt: request.createdMs)
                }
            }
        }
        return .done(path: nil, conversationId: nil)
    }

    private func finish(
        _ request: FilesRequest, _ result: Result, in target: FilesCopyKeeper.Target, later: inout [FilesRequest], from index: Int,
    ) async throws {
        var newPath: String?
        switch result {
        case let .superseded(reason): Logger.app.infoFile("[FilesRequests] \(request.action.rawValue) not needed: \(reason)")
        case let .done(path, conversationId):
            Logger.app.infoFile("[FilesRequests] \(request.action.rawValue) carried out")
            newPath = path
            if let path {
                // The item came back under another name. What the person did to it afterwards is meant for that one.
                for position in later[index...].indices where later[position].action.isModel == request.action.isModel && later[position].path == request.path {
                    later[position].path = path
                    later[position].conversationId = conversationId
                    try target.requests.update(later[position])
                }
            }
        case .waiting: return
        }
        let paths = [request.path] + [newPath].compactMap(\.self)
        await onQueue {
            for path in paths { FilesCopyKeeper.shared.refresh(path, isModel: request.action.isModel, done: request.id) }
        }
        try step(.refreshed, request)
        try target.requests.remove(request)
        state.withLockUnchecked { $0.retries[request.id] = nil }
        try step(.removed, request)
    }

    /// The change itself is wrong, whatever the archive holds. The extension checks before it writes one down.
    private static func isHopeless(_ error: Error) -> Bool {
        switch error {
        case FilesChangeError.invalidDocument, FilesChangeError.plaintextSecrets, is ConversationMerge.MergeError: true
        default: false
        }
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
}
