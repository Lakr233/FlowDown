import ChatClientKit
import Darwin
import Foundation
import KWWKAgent
import KWWKAI
import os
import Storage
import UIKit

/// The 6.0 conversation engine (`FDConvStore` + kwwk agent), behind the `ConversationSession` the app holds.
/// `ConversationSessionManager` attaches one to every writable session (except failed-migration read-only fallback).
///
/// - Rows: the view keeps reading `Storage.Message` rows. They are built in memory from the file
///   (`FDConvDisplayRows`), and the rows of a send are kept in memory while it runs. Nothing is written to the database
///   (decision 4); the conversation row alone still is (title, icon, favourite, auto-rename), except in a data area
///   (step 3), where those are records of the file (`ConversationInfo`) and a new conversation gets no row.
/// - Another device's records (step 3): the package of a conversation of a data area is watched
///   (`ConversationPackageWatcher`); what another device wrote is taken into the store and the rows built again, once
///   the send in progress ends. A package in iCloud not downloaded yet shows the activity row until it is here.
/// - Send: the user record (its files into the package, the context block with the timestamp sent), one system record
///   when the system sections or the tools differ from what the file holds, then an agent built from the file's
///   projection (`KWWKProjectionBridge`) runs `continue()`.
/// - Events: a reply is shown as it streams and written when it ends; tool results and the files tools return are
///   written as each call ends, every record under the last one of the send (the turn parent), the select rule applied
///   when the run ends (`keepLastLineOnActiveBranch`).
/// - Interrupted replies (decision 5 of Ato 5291): a stop, the app going to the background mid-reply, and an error each
///   write what was received as one record with stop reason "aborted"; a reply that completes after the app went to
///   the background replaces its record (`replaceInterruptedReply`).
/// - Hints, the system prompt and the rows other features add (`appendNewMessage`) go to the file too: a hint or
///   system row at once, others at `save()` (a row made empty and filled in later when its filler says it is done,
///   `finishFilling`).
/// - Actions on what was written (commit 7): Retry is a new reply to the user's message on a new branch below it, a
///   message written again (Redo) a new message beside it, each run from the projection of its branch; Edit is a
///   `context_edit`; Delete erases in place, Delete and after erases the subtree; the previous versions button switches
///   between the file's branches (`FDConvDisplayRows.branchVersions`, a select record). Auto-compaction and context
///   limit enforcement run via `KWWKContextCompactor`.
/// - A conversation whose file exists but cannot be opened is not read from the database (`unavailable`): it shows the
///   error and takes no message.
/// - The main thread never waits for the file (step 3, commit 3.5; Ato 5711 item 1): the package is opened on the
///   conversation's queue while the activity row shows (`open(for:)`), the store's writes change memory and hand their
///   file work to that queue (`FDConvStore.handsFileWorkOver`), a send awaits the files of the user's message, and the
///   attachment bytes the rows show are read there (`loadAttachments`).
final class FDConvSession: @unchecked Sendable {
    /// Where conversation packages are kept: the data area's `Conversations/` (`FDConvDataArea.conversationsRoot`).
    /// Tests use a folder of their own. Read from any thread and set by tests, so it is kept under a lock: the closure
    /// is read under it and called outside it.
    ///
    /// It may wait for the data area's first opening: never called on the main thread (step 3, commit 3.5), which asks
    /// `rootState` instead. A folder a test sets is known at once.
    /// Thrown internally while `rootState()` probes a wrapped `packageRoot` closure without waiting for the data area.
    struct OpeningWithoutWaiting: Error {}

    private static let checkingRootStateKey = "wiki.qaq.flowdown.root-state-check"

    /// True while `rootState()` is probing `packageRoot` without waiting.
    static var isCheckingRootStateWithoutWaiting: Bool {
        Thread.current.threadDictionary[checkingRootStateKey] != nil
    }

    static var packageRoot: () throws -> URL {
        get { packageRootLock.withLock { packageRootValue.resolve } }
        set {
            packageRootLock.withLock {
                packageRootValue = RootSource(resolve: newValue, state: {
                    let thread = Thread.current
                    thread.threadDictionary[checkingRootStateKey] = true
                    defer { thread.threadDictionary[checkingRootStateKey] = nil }
                    do { return .ready(try newValue()) } catch is OpeningWithoutWaiting {
                        return .opening
                    } catch {
                        return .unavailable
                    }
                })
            }
        }
    }

    /// Where the folder of conversations stands, without waiting (step 3, commit 3.5).
    enum RootState: Equatable {
        case ready(URL)
        /// The data area is being opened (the launch): the folder is known once it is.
        case opening
        /// No folder for conversation files (the data area could not be opened).
        case unavailable
    }

    /// Where the folder comes from: `resolve` (which may wait) and `state` (which never does).
    struct RootSource {
        var resolve: () throws -> URL
        var state: () -> RootState
    }

    /// The folder and its state together: tests make a data area that opens late with it.
    static var packageRootSource: RootSource {
        get { packageRootLock.withLock { packageRootValue } }
        set { packageRootLock.withLock { packageRootValue = newValue } }
    }

    /// The folder of conversations as it stands now, without waiting: the main thread asks this.
    static func rootState() -> RootState { packageRootSource.state() }

    /// The folder of conversations when it is known without waiting.
    static func packageRootWithoutWaiting() -> URL? {
        if case let .ready(root) = rootState() { return root }
        return nil
    }

    private static let packageRootLock = NSLock()
    private nonisolated(unsafe) static var packageRootValue = RootSource(resolve: { try FDConvDataArea.conversationsRoot() }, state: { FDConvDataArea.rootState() })

    /// Starts the agent's run (`continue()`). Tests stand in for it to make a run fail after part of a reply arrived.
    static var runAgent: @MainActor (Agent) async throws -> Void = { try await $0.continue() }

    /// Shown in place of the rows of a conversation whose file cannot be opened.
    /// The row is a damaged package, or a second copy of a conversation (`ConversationPackageProblem`): never opened.
    struct PackageProblemError: Error { let problem: ConversationPackageProblem }

    static func unavailableText(_ error: Error) -> String {
        if let problem = error as? PackageProblemError { return problem.problem.reason }
        return String(localized: "This conversation's file cannot be opened: \(String(describing: error))")
    }

    /// Shown in place of the rows when the file vanished while a reply was being generated.
    static var missingPackageStoppedReplyText: String {
        String(localized: "This conversation's file is no longer available, so the reply stopped. Any text already received is kept on this device.")
    }

    private func unavailableText(for error: Error) -> String {
        if replyStoppedOnMissingPackage, case .missingPackage? = error as? FDConvStore.StoreError {
            return Self.missingPackageStoppedReplyText
        }
        return Self.unavailableText(error)
    }

    /// User-facing message when the conversation's file is still downloading or failed to open (step 3, commit 3.6; Ato
    /// 5757 M3). Nil when the file is open and readable.
    var openFailureMessage: String? {
        if isWaitingForDownload {
            return String(localized: "This conversation is downloading from iCloud. Please try again shortly.")
        }
        return openError.map(unavailableText(for:))
    }

    /// Error describing why the conversation's file cannot be read, or nil when it is open and readable.
    func openFailureError(domain: String = "ConversationManager") -> Error? {
        guard let message = openFailureMessage else { return nil }
        return NSError.localized(message, domain: domain, code: isWaitingForDownload ? 503 : 500)
    }

    /// Work queued while the package opens off the main thread (`afterOpening`).
    private enum OpeningWork {
        case writeRow(Row, [RichEditorView.Object.Attachment])
        case describe(ConversationInfo, Data?, Int?, changedAt: Int64, replacedTitle: String?)
    }

    private static func maxQueuedDescribeGeneration(in work: [OpeningWork]) -> Int? {
        var maxGen: Int?
        for item in work {
            if case let .describe(_, _, gen?, _, _) = item {
                maxGen = max(maxGen ?? gen, gen)
            }
        }
        return maxGen
    }

    /// Waiters awaiting `waitUntilOpen()`, behind a lock so task cancellation and `deinit` can resume them safely from
    /// any thread (step 3, commit 3.6; Ato 5757 M1/L1).
    private struct OpenWaiters {
        var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
        var cancelled: Set<UUID> = []
    }

    /// Outcome of an in-flight data-area duplicate (`duplicateConversationInDataArea`) so an immediate selection of
    /// `copyId` never creates an empty `.fdconv` package if the copy fails (step 3, commit 3.6; Ato 5757 H2).
    private enum DuplicateState { case pending, failed }
    private static let duplicateStates = OSAllocatedUnfairLock<[String: DuplicateState]>(initialState: [:])

    static func beginDuplicate(_ id: Conversation.ID) {
        duplicateStates.withLock { $0[id.lowercased()] = .pending }
    }

    static func finishDuplicate(_ id: Conversation.ID, succeeded: Bool) {
        duplicateStates.withLock { state in
            let key = id.lowercased()
            if succeeded { state.removeValue(forKey: key) } else { state[key] = .failed }
        }
    }

    static func clearDuplicateState(_ id: Conversation.ID) {
        duplicateStates.withLock { _ = $0.removeValue(forKey: id.lowercased()) }
    }

    static func hasDuplicateState(_ id: Conversation.ID) -> Bool {
        duplicateStates.withLock { $0[id.lowercased()] != nil }
    }

    /// Whether a package may be made for the conversation when it has none: never for a copy still being written, nor for one
    /// whose package the index has recorded (downloaded or evicted in iCloud). That one was removed or moved out of the
    /// folder, and is not made again because it is not at its path.
    static func mayCreatePackage(_ id: Conversation.ID) -> Bool {
        guard !hasDuplicateState(id) else { return false }
        guard ConversationIndex.packageProblem(ofRowId: id) == nil else { return false }
        guard let entry = ConversationManager.shared.files.entry(for: id) else { return true }
        return !entry.isIndexed && entry.isDownloaded
    }

    static func isFailedDuplicate(_ id: Conversation.ID) -> Bool {
        duplicateStates.withLock { $0[id.lowercased()] == .failed }
    }

    /// The conversation's file: a closed stand-in while it is being opened (`isOpening`), then the store opened.
    private(set) var store: FDConvStore
    let conversationId: Conversation.ID
    /// Where kwwk sends a cloud model's requests (each on a session of its own, `KWWKModelFactory.httpClient`); tests
    /// script it.
    var httpClient: any HTTPClient = KWWKModelFactory.httpClient
    /// Why the conversation's file could not be opened: the session then shows this and writes nothing (`store` is
    /// closed), and is not read from the database either.
    private(set) var openError: Error?
    /// True when the open package vanished while a reply was being generated, so the unavailable state explains that
    /// generation stopped and any received text is kept on this device.
    private var replyStoppedOnMissingPackage = false
    /// The package is being opened on the conversation's queue (step 3, commit 3.5): the activity row shows, rows added
    /// meanwhile are written once it is open (`afterOpening`), and a send starts then (`waitUntilOpen`).
    private(set) var isOpening = false
    /// Its opening waits for a switch of the data area (`DataAreaSwitchCoordinator.whenChatsGoOn`).
    private(set) var waitsForSwitch = false
    /// What its file says meanwhile: shown, never written to. What is done to these rows waits until the file is open.
    private var treeWhileWaiting: ConversationTree?
    private var actionsAfterOpening: [() -> Void] = []
    private var afterOpening: [OpeningWork] = []
    private let openWaiters = OSAllocatedUnfairLock(initialState: OpenWaiters())
    /// Atomic closed/cancelled flag read by queued background work (`startOpening`, `waitForDownload`) so a closed or
    /// deallocated session never runs `openOnQueue` (step 3, commit 3.6; Ato 5757 H2/M7).
    private let closedState = OSAllocatedUnfairLock(initialState: false)
    /// Attachment bytes asked for by the rows and being read on the conversation's queue, and those found missing there.
    private var loadingAttachments: Set<String> = []
    private var missingAttachments: Set<String> = []
    private var attachmentsToLoad: Set<String> = []

    private weak var session: ConversationSession?
    private var baseRows: [Row] = []
    private var baseAttachments: [Row.ID: [Attachment]] = [:]
    /// Rows added since the rows were last built from the file, in order: a send's rows, and the rows other features add.
    private var tail: [Row] = []
    private var tailAttachments: [Row.ID: [Attachment]] = [:]
    /// Says that something shown is not in the file yet (`FDConvStore.unwrittenError`); in memory only. A new row each time
    /// it appears: Retry on it answers the last message written before it.
    private var unwrittenNotice: Row?
    var unwrittenNoticeId: Row.ID { "\(conversationId).unwritten" }
    /// Rows other features added that are not in the file yet (see `save()`).
    private var pending: [Row.ID: Pending] = [:]
    /// Serial FIFO chain for `write(_:files:)` calls that must persist large-text originals into `files/` before appending JSONL.
    private var pendingAsyncRowWrites: (id: UUID, task: Task<Void, Never>)?
    /// Rows currently queued in `pendingAsyncRowWrites` so an intervening `rebuild()` keeps them in `tail` without flicker.
    private var inFlightAsyncRowIDs: Set<Row.ID> = []
    /// The send in progress: set while `perform` runs. Sends never overlap (`send`); the agent's events go to the turn
    /// they were sent for, never to this.
    private var turn: Turn?
    /// The latest send (`send`): only it clears the session's `currentTask` when it ends.
    private var latestSendId: UUID?
    /// Attachment bytes by file name: names are content hashes, so a name always holds the same bytes.
    private var attachmentCache: [String: Data] = [:]
    /// The copies of the rows last handed to the message list (`publishedRows`), by the row they copy.
    private var published: [ObjectIdentifier: (row: Row, copy: Row)] = [:]
    private var backgroundObserver: NSObjectProtocol?
    /// Watches the package for what other devices write to it (a conversation of a data area, step 3).
    private(set) var watcher: ConversationPackageWatcher?
    /// The package told to the list as open (`ConversationFileList.setOpen`).
    private var watchedPath: String?
    /// The package as another device left it, read by the watcher, to take at the next reload (`packageDidChange`).
    private var incoming: ConversationFileContents?
    /// How many times the rows were built again from what another device wrote (tests: own writes never count).
    private(set) var foreignReloads = 0
    /// The conversation is being deleted (`close()`).
    private(set) var isDeleted = false
    /// The file was closed, and the conversation goes on in another session, which the draft is then for.
    private var leavesDraft = false
    /// The messages whose turn has not come: a reply before them has not stopped, or the file is not open yet.
    private var waitingMessages: [UUID] = []
    /// The user message Redo (Edit) took back to the composer: the next send writes the message beside it.
    private var resending: String?
    /// The rows are shown up to this one only (including it or not), until the send that replaces what follows it ends:
    /// the message taken back by Redo and what follows it, the reply being retried and what follows it.
    private var shownUpTo: (id: String, including: Bool)?

    private struct Pending {
        var files: [RichEditorView.Object.Attachment] = []
        /// Made empty to be filled in later (compressing a conversation streams its summary into one, saving as it goes):
        /// `save()` leaves it, so a save mid-stream never writes half of it (review item 12). It is written whole when its
        /// filler says it is done (`finishFilling`), or when a row is added after it.
        let fillsLater: Bool
    }

    /// One send, from the user's message to the end of the run. Main thread only (it is handed to kwwk's callbacks, which
    /// hop to the main thread before they touch it).
    private final class Turn: @unchecked Sendable {
        let modelID: ModelManager.ModelIdentifier
        /// The record the next one goes under: the send's last record, never the active leaf read again mid-run.
        var parentId: String?
        var bridge: KWWKToolBridge?
        var live: Live?
        /// The tool rows of the run, by call id.
        var toolRows: [String: Row] = [:]
        /// The calls of the run's replies, by id: their group, their place among the reply's calls, their arguments.
        var calls: [String: (group: String?, index: Int, arguments: String)] = [:]
        var summary: AgentRunSummary?
        var cancelled = false
        var failed = false
        var followsToolResults = false
        /// The last reply was cut by the model's output limit.
        var reachedLengthLimit = false
        /// A holder of an image a model generated was written: a stopped retry that wrote one is not undone, so the image
        /// is kept.
        var wroteImages = false
        /// The send has ended: events still on their way from its agent change nothing.
        var ended = false
        /// Retry: the user message the new reply answers (`retry`).
        var retrying: String?
        /// Redo (Edit): the user message the new one was written beside.
        var resent: String?
        /// The send repeats the last user message (Retry of it, or Redo (Edit) of it): its first request only has to keep
        /// the history before it for the prompt cache (`KWWKPromptCache`).
        var resendsLastMessage = false
        /// The records the send wrote, in order.
        var written: [String] = []
        /// The message it writes, kept until then (`ConversationManager.keepUntilWritten`).
        var unwrittenMessage: UUID?
        /// True right after an auto-compaction persisted in this turn so the immediate next cloud request updates
        /// `session.lastSentRequest` without emitting a duplicate cache-reset hint beside the compaction notice.
        var suppressNextCacheResetHint = false

        init(modelID: ModelManager.ModelIdentifier) { self.modelID = modelID }

        /// Whether a reply of the send is in the file (finished, interrupted or an error).
        func wroteReply(in tree: ConversationTree) -> Bool {
            written.contains { id in
                guard let entry = tree.entry(id: id), !entry.isErased, case .message(.assistant) = entry.body else { return false }
                return true
            }
        }
    }

    /// The reply being received: its row (whose id its record gets), what kwwk sent so far, the record written for it
    /// when the app went to the background, and the images it generated so far, attached natively to the assistant row
    /// and written inside its `PIAssistantMessage.content`.
    private final class Live {
        let row: Row
        var partial: KWWKAI.AssistantMessage?
        var interruptedId: String?
        var shownCount = 0
        /// The generated images kept so far on this assistant reply, in order (files already stored in the package).
        var images: [(attachment: RichEditorView.Object.Attachment, block: PIContentBlock)] = []
        /// The image blocks of the reply looked at so far (an image that is not one is skipped, as today).
        var seenImages = 0
        /// When the reply received so far was last kept beside the file (`writeDraft`).
        var draftWrittenAt: Date?
        /// When what arrived was last shown, how many images and tool calls it had, and the next time it is to be shown
        /// (`showReceived`). By the time since the start of the device: its clock can be set back.
        var shownAt: TimeInterval?
        var shownParts = 0
        var nextShow: DispatchWorkItem?
        /// How many of `images` have had their copy kept in Generated Images (`publishGeneratedImages`).
        var publishedImages = 0

        init(row: Row) { self.row = row }
    }

    // MARK: Opening

    /// Opens a session's conversation package under `packageRoot`, converting from read-only legacy database rows on
    /// first open when needed. The main thread never waits for it: the engine returns at once (`isOpening`), and the
    /// package is opened on the conversation's queue, waiting there for the data area when it is still opening. Then:
    /// - opened: rows are built from the file and queued work (`afterOpening`) runs;
    /// - in iCloud and not downloaded yet: the activity row stays until it arrives (`waitForDownload`);
    /// - cannot be opened: returns `.readOnlyMigrationFallback` for a readable legacy conversation or `.unavailable`.
    static func open(for session: ConversationSession) -> FDConvSession? {
        let id = session.id
        let creation = ConversationManager.shared.conversation(identifier: id)?.creation ?? Date()
        let relPath = ConversationManager.shared.packageRelativePath(for: id)
        let package = packageRootWithoutWaiting().map { root in
            relPath.map { root.appendingPathComponent($0, isDirectory: true) }
                ?? FDConvStore.packageURL(conversationId: id, creation: creation, root: root)
        } ?? FileManager.default.temporaryDirectory.appendingPathComponent("opening-\(id.lowercased()).fdconv", isDirectory: true)
        let engine = FDConvSession(session: session, store: FDConvStore.unavailable(conversationId: id, packageURL: package), openError: nil, opening: true)
        if DataAreaSwitchCoordinator.shared.isHoldingChats {
            engine.waitsForSwitch = true
            DataAreaSwitchCoordinator.shared.whenChatsGoOn { [weak engine] in engine?.openAfterSwitch() }
            if ConversationIndex.packageProblem(ofRowId: id) == nil { engine.readWhileWaiting(package) }
            return engine
        }
        // The opened conversation's package is asked for first (Ato 6193), before the open waits for its queue, which
        // migration writes may hold: a package that is not here is requested at once, off the main thread.
        ConversationDownloadFailures.shared.install()
        if ConversationIndex.packageProblem(ofRowId: id) == nil, packageRootWithoutWaiting() != nil, let requester = ConversationDownloadRequester.forPackage(package) {
            requester.requestOpenedSoon(package, conversationId: id, force: true)
        }
        engine.startOpening(creation: creation, packageRelativePath: relPath)
        return engine
    }

    /// The switch is over: opened in the data area that followed, unless that does not have the conversation. It is not made
    /// there then: it is in the iCloud of the account that was left.
    private func openAfterSwitch() {
        waitsForSwitch = false
        guard !isDeleted else { return }
        let manager = ConversationManager.shared
        let creation = manager.conversation(identifier: conversationId)?.creation ?? Date()
        guard manager.conversationExists(conversationId) else {
            let unavailable = FDConvStore.unavailable(conversationId: conversationId, packageURL: store.packageURL, root: Self.packageRootWithoutWaiting())
            return finishOpening(
                .unavailable(unavailable, FDConvStore.StoreError.missingPackage(conversationId)), creation: creation, packageRelativePath: nil,
            )
        }
        startOpening(creation: creation, packageRelativePath: manager.packageRelativePath(for: conversationId))
    }

    /// Reads the file where it was before the switch. One that was moved already shows once the switch is over.
    private func readWhileWaiting(_ package: URL) {
        let id = conversationId
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard FDConvStore.packageStatus(of: package) == .downloaded,
                  let data = try? Data(contentsOf: ConversationPackage.jsonlURL(package: package))
            else { return }
            let tree = ConversationTree(data: data)
            let attachments = AttachmentsBox(Self.shownAttachments(of: tree, conversationId: id) { name in
                try? Data(contentsOf: ConversationPackage.attachmentURL(package: package, fileName: name))
            })
            DispatchQueue.main.async { [weak self] in
                guard let self, isOpening, !isDeleted else { return }
                treeWhileWaiting = tree
                attachmentCache.merge(attachments.found) { known, _ in known }
                rebuild()
            }
        }
    }

    /// What opening the package on the conversation's queue came to (`open(for:)`).
    enum Opening {
        case opened(FDConvStore, attachments: [String: Data])
        case notDownloaded(FDConvStore, Error, root: URL)
        case placeholderDownloaded(FDConvStore, Error, package: URL, root: URL)
        case unavailable(FDConvStore, Error)
        case readOnlyMigrationFallback
    }

    /// `Opening`, handed from the conversation's queue to the main thread.
    private final class OpeningBox: @unchecked Sendable {
        let opening: Opening
        init(_ opening: Opening) { self.opening = opening }
    }

    /// The legacy database reader handed to the conversation's queue, where a first open converts the conversation's rows (read only).
    private final class LegacyReaderBox: @unchecked Sendable {
        let reader: any LegacyDatabaseReading
        init(_ reader: any LegacyDatabaseReading) { self.reader = reader }
    }

    /// How long an open may take before the list says it takes longer than usual (`LoadState.loadingSlowly`).
    static let slowOpeningInterval: TimeInterval = 5
    /// The longest wait between two looks at a package that is actively downloading (`waitForDownload`).
    static let downloadLookMaxInterval: TimeInterval = 10
    /// Upper bound between session looks while a failed download is exponentially backed off (well under `openedExpiry`).
    static let backedOffDownloadLookMaxInterval: TimeInterval = 45
    /// The longest wait between two searches of the whole folder for a package that is not at its places.
    static let folderSearchMaxInterval: TimeInterval = 300

    private struct DownloadWaitContext {
        let creation: Date
        let packageRelativePath: String?
        let root: URL
        let mayCreatePackage: Bool
    }

    /// The open has taken longer than `slowOpeningInterval` (main thread).
    private(set) var isOpeningSlowly = false

    /// Why iCloud cannot download the package the session waits for, as iCloud said (`ubiquitousItemDownloadingErrorKey`)
    /// (main thread). The list shows it (`LoadState.downloadFailed`) while the download is asked for again.
    private(set) var downloadFailure: String?
    private var downloadWaitWork: DispatchWorkItem?
    private var downloadWaitContext: DownloadWaitContext?
    /// Since when the package is not at its places, and when the whole folder is next searched for it (main thread).
    private var missingSince: Date?
    private var nextFolderSearch = Date.distantPast
    private var networkRecoveryObserver: NSObjectProtocol?
    private let openedAt = Date()
    /// A look at the file was left out while a reply ran (`rowDidChange`).
    private var owesLook = false

    /// The session's `loadState`, sent when it changes (main thread).
    private func publishLoadState(_ state: ConversationSession.LoadState) {
        guard let session, session.engine == nil || session.engine === self else { return }
        if session.loadState.value != state { session.loadState.send(state) }
    }

    /// Behind the page of a reset that was closed, only one that may be old waits. A new one has no file before it is opened.
    private var waitsForPerson: Bool {
        DataAreaMigrationCoordinator.shared.holdsOldData
            && !(ICloudResetRun.holdsWhatIsHere && ConversationManager.shared.files.known(conversationId) == .described)
    }

    private func startOpening(creation: Date, packageRelativePath: String?) {
        guard !waitsForPerson else {
            // Opening would move it out of the old data.
            isOpening = true
            return DataAreaMigrationCoordinator.shared.whenOldDataMayMove { [weak self] in
                guard let self, !isDeleted, !closedState.withLock({ $0 }) else { return }
                startOpening(creation: creation, packageRelativePath: packageRelativePath)
            }
        }
        let id = conversationId
        let models = Self.localModelNames()
        let reader = LegacyReaderBox(AppEnvironment.current.legacyDatabase)
        let started = Date()
        let allowsCreatingPackage = Self.mayCreatePackage(id)
        // Not `closedState`: older compilers take the one in the closure above for it.
        let isClosed = closedState
        isOpening = true
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.slowOpeningInterval) { [weak self] in
            guard let self, isOpening, !isDeleted else { return }
            Logger.app.infoFile("[KWWK] conversation \(SyncLog.id(id)) is still opening after \(Int(Self.slowOpeningInterval)) s")
            isOpeningSlowly = true
            rebuild()
        }
        DataAreaQueue.conversation(id).enqueue { [weak self, isClosed] in
            guard self != nil, !isClosed.withLock({ $0 }) else { return }
            if Self.isFailedDuplicate(id) {
                DispatchQueue.main.async { [weak self] in self?.close() }
                return
            }
            // On-device diagnosis: this line without a later "opened" / "not downloaded" line means the open is stuck
            // inside `openOnQueue`; no line at all means the conversation's queue never got to it.
            Logger.app.infoFile("[KWWK] opening conversation \(SyncLog.id(id)) on its queue after \(Int(Date().timeIntervalSince(started) * 1000)) ms")
            let box = OpeningBox(Self.openOnQueue(
                conversationId: id, creation: creation, packageRelativePath: packageRelativePath,
                storage: reader.reader, localModels: models, allowsCreatingPackage: allowsCreatingPackage,
            ))
            guard !isClosed.withLock({ $0 }) else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, !isClosed.withLock({ $0 }) else { return }
                Logger.app.infoFile("[KWWK] conversation \(SyncLog.id(id)) opened off the main thread in \(Int(Date().timeIntervalSince(started) * 1000)) ms")
                finishOpening(box.opening, creation: creation, packageRelativePath: packageRelativePath)
            }
        }
    }

    /// The open itself, on the conversation's queue: the folder (waiting there for the data area), the package (made or
    /// converted when there is none), and the reply draft a crash left (`recoverReplyDraft`); then the bytes of the
    /// attachments its rows show, so they show at once.
    static func openOnQueue(
        conversationId id: Conversation.ID, creation: Date, packageRelativePath: String?,
        storage: any LegacyDatabaseReading, localModels: [String: String], allowsCreatingPackage: Bool = true,
    ) -> Opening {
        let root: URL
        do { root = try packageRoot() } catch {
            if (try? storage.legacyConversationSnapshot(identifier: id)) != nil {
                Logger.app.errorFile("[KWWK] no folder for conversation files; opening legacy \(SyncLog.id(id)) read-only: \(error.logCode)")
                return .readOnlyMigrationFallback
            }
            let fallbackRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("flowdown-unavailable-area", isDirectory: true)
            let fallbackPackage = packageRelativePath.map { fallbackRoot.appendingPathComponent($0, isDirectory: true) }
                ?? FDConvStore.packageURL(conversationId: id, creation: creation, root: fallbackRoot)
            let unavailable = FDConvStore.unavailable(conversationId: id, packageURL: fallbackPackage, root: fallbackRoot)
            Logger.app.errorFile("[KWWK] no folder for conversation files; marking \(SyncLog.id(id)) unavailable: \(error.logCode)")
            return .unavailable(unavailable, error)
        }
        let storage = legacyReader(storage, root: root)
        var package = packageRelativePath.map { root.appendingPathComponent($0, isDirectory: true) }
            ?? FDConvStore.packageURL(conversationId: id, creation: creation, root: root)
        if let problem = ConversationIndex.packageProblem(ofRowId: id) {
            return .unavailable(FDConvStore.unavailable(conversationId: id, packageURL: package, root: root), PackageProblemError(problem: problem))
        }
        // A placeholder session (`fdconv-pending:<path>`) must never load a real `FDConvStore` or run
        // `applyPendingEdits` on the placeholder queue (Ato 5768 H3): wait while `.notDownloaded`, and hand off to
        // `reconciler.reconcilePackage(at:)` once `.downloaded` so the real UUID queue flushes pending edits and
        // `applyIndexUpdate` transitions `ChatSelection` cleanly to the real UUID session.
        if id.lowercased().hasPrefix(ConversationIndex.placeholderIdPrefix) {
            let unavailable = FDConvStore.unavailable(conversationId: id, packageURL: package, root: root)
            let relPath = packageRelativePath
                ?? FDConvStore.relativePath(ofPackage: package, root: root)
                ?? package.lastPathComponent
            let error = DataAreaError.notDownloaded(path: relPath)
            switch FDConvStore.packageStatus(of: package) {
            case .notDownloaded:
                ConversationDownloadRequester.forPackage(package)?.requestOpened(package, conversationId: id)
                Logger.app.infoFile("[KWWK] placeholder conversation \(SyncLog.id(id)) is not downloaded yet, waiting for it")
                return .notDownloaded(unavailable, error, root: root)
            case .downloaded:
                Logger.app.infoFile("[KWWK] placeholder conversation \(SyncLog.id(id)) is downloaded, handing off to index reconciler")
                return .placeholderDownloaded(unavailable, error, package: package, root: root)
            case .missing:
                Logger.app.errorFile("[KWWK] placeholder conversation \(SyncLog.id(id)) has no package on disk")
                return .unavailable(unavailable, FDConvStore.StoreError.missingPackage(id))
            }
        }
        // A conversation that already has a package opens it, whatever its migration state: when the indexed or computed
        // path is missing (a creation time that named another path, an index entry not refreshed yet), the package is
        // looked up by id before any on-demand conversion, which could otherwise wait on iCloud for a deletion marker or
        // write a second copy. A package not downloaded yet is waited for at its real path.
        let existing = FDConvStore.locatePackage(
            conversationId: id, creation: creation, indexedPath: FDConvStore.relativePath(ofPackage: package, root: root), root: root,
        )
        if existing.standardizedFileURL != package.standardizedFileURL, FDConvStore.packageStatus(of: existing) != .missing {
            Logger.app.infoFile("[KWWK] conversation \(id) has no package at \(SyncLog.package(package)); opening its package \(SyncLog.package(existing))")
            package = existing
        }
        let hadPackage = FDConvStore.packageStatus(of: package) != .missing
        var effectivePackage = package
        if !hadPackage, allowsCreatingPackage, let area = DataAreaRegistry.area(containing: root) {
            if DataAreaMigrationCoordinator.shared.isFailedConversation(id, for: area) {
                Logger.app.infoFile("[Migration] opening previously failed conversation \(id) in read-only fallback mode")
                return .readOnlyMigrationFallback
            }
            do {
                let outcome = try DataAreaMigrationCoordinator.shared.ensureConversationMigratedOnQueue(
                    id: id,
                    area: area,
                    legacyReader: storage,
                    localModels: localModels,
                )
                switch outcome {
                case let .migrated(migratedPackage):
                    effectivePackage = migratedPackage
                case .deleted:
                    let unavailable = FDConvStore.unavailable(conversationId: id, packageURL: package, root: root)
                    return .unavailable(unavailable, FDConvStore.StoreError.conversationDeleted(id.lowercased()))
                case .notDownloaded:
                    Logger.app.infoFile("[Migration] converting 5.x conversation \(id) waits for iCloud: its deletion marker or package is not downloaded yet")
                    let unavailable = FDConvStore.unavailable(conversationId: id, packageURL: package, root: root)
                    let relPath = packageRelativePath ?? package.lastPathComponent
                    return .notDownloaded(unavailable, DataAreaError.notDownloaded(path: relPath), root: root)
                case .readOnly:
                    if (try? storage.legacyConversationSnapshot(identifier: id)) != nil {
                        Logger.app.infoFile("[Migration] data area is read-only; opening legacy conversation \(id) in read-only fallback mode")
                        return .readOnlyMigrationFallback
                    }
                    let unavailable = FDConvStore.unavailable(conversationId: id, packageURL: package, root: root)
                    let version: Int? = if case let .readOnly(v) = area.access { v } else { nil }
                    return .unavailable(unavailable, DataAreaError.readOnly(path: area.rootURL.path, formatVersion: version))
                case .notFoundInLegacyDB:
                    if DataAreaMigrationCoordinator.shared.isLeftInOldDatabase(id, for: area) {
                        Logger.app.infoFile("[Migration] 5.x conversation \(id) does not belong into this data area; not making it")
                        let unavailable = FDConvStore.unavailable(conversationId: id, packageURL: package, root: root)
                        return .unavailable(unavailable, FDConvStore.StoreError.missingPackage(id))
                    }
                }
            } catch let error as FDConvStore.StoreError where error == .missingPackage(id.lowercased()) {
                let unavailable = FDConvStore.unavailable(conversationId: id, packageURL: package, root: root)
                Logger.app.infoFile("[Migration] conversation \(id) was converted before and its file is gone; marking unavailable")
                return .unavailable(unavailable, error)
            } catch {
                Logger.app.errorFile("[Migration] on-demand migration failed for \(id); falling back to read-only viewer: \(error.logCode)")
                return .readOnlyMigrationFallback
            }
        }
        do {
            let store = try FDConvStore.open(
                conversationId: id, creation: creation, root: root, packageOverride: effectivePackage,
                storage: ConversationManager.shared.files.isMadeHere(id) ? nil : storage, localModels: localModels, createIfMissing: allowsCreatingPackage,
            )
            Logger.app.infoFile("[KWWK] conversation \(id) opened from \(SyncLog.package(store.packageURL))")
            recoverReplyDraft(in: store)
            return .opened(store, attachments: shownAttachments(of: store.tree, conversationId: id, read: store.attachmentData))
        } catch {
            if let areaError = error as? DataAreaError, case .readOnly = areaError {
                let unavailable = FDConvStore.unavailable(conversationId: id, packageURL: package, root: root)
                Logger.app.errorFile("[KWWK] data area is read-only; refusing fallback to writable database for \(id): \(areaError.logCode)")
                return .unavailable(unavailable, areaError)
            }
            if hadPackage || !allowsCreatingPackage {
                let unavailable = FDConvStore.unavailable(conversationId: id, packageURL: package, root: root)
                if let areaError = error as? DataAreaError, case .notDownloaded = areaError {
                    // In iCloud, not on this device yet (step 3): its download was asked for (`FDConvStore.open`). The view
                    // shows its activity row meanwhile, and the package is opened once it is here (`waitForDownload`).
                    Logger.app.infoFile("[KWWK] the conversation file of \(id) is not downloaded yet, waiting for it")
                    return .notDownloaded(unavailable, error, root: root)
                }
                Logger.app.errorFile("[KWWK] the conversation file of \(id) cannot be opened; it is not read from the database: \(error.logCode)")
                return .unavailable(unavailable, error)
            }
            if (try? storage.legacyConversationSnapshot(identifier: id)) != nil {
                Logger.app.errorFile("[KWWK] cannot make conversation file for legacy \(id); opening read-only fallback: \(error.logCode)")
                return .readOnlyMigrationFallback
            }
            let unavailable = FDConvStore.unavailable(conversationId: id, packageURL: package, root: root)
            Logger.app.errorFile("[KWWK] cannot make conversation file for \(id); marking unavailable: \(error.logCode)")
            return .unavailable(unavailable, error)
        }
    }

    /// What of `storage` belongs into the data area of `root`. A session takes the old database while that is not known yet.
    private static func legacyReader(_ storage: any LegacyDatabaseReading, root: URL) -> any LegacyDatabaseReading {
        guard let area = DataAreaRegistry.area(containing: root) else { return storage }
        return DataAreaMigrationCoordinator.shared.oldDatabase(storage, for: area)
    }

    /// The reply a crash, or a package that went away, left in the draft, written into the package just opened.
    private static func recoverReplyDraft(in store: FDConvStore) {
        do {
            if let kept = try store.recoverReplyDraft() {
                Logger.app.infoFile("[KWWK] kept the reply that was streaming when the app stopped, as interrupted reply \(kept.id)")
            }
        } catch {
            Logger.app.errorFile("[KWWK] cannot keep the reply that was streaming when the app stopped: \(error.logCode)")
        }
    }

    /// The bytes of the attachment files the rows of `tree` show.
    private static func shownAttachments(of tree: ConversationTree, conversationId: Conversation.ID, read: (String) -> Data?) -> [String: Data] {
        var names: Set<String> = []
        _ = FDConvDisplayRows.rows(of: tree, conversationId: conversationId, attachmentData: { name in
            names.insert(name)
            return nil
        })
        var found: [String: Data] = [:]
        for name in names.sorted() {
            if let data = read(name) { found[name] = data }
        }
        return found
    }

    /// The open is done (main thread): the store takes the stand-in's place and the rows are built from it, after what was
    /// asked while it opened (`afterOpening`). Nothing happens once the conversation is deleted or its session gone.
    private func finishOpening(_ opening: Opening, creation: Date, packageRelativePath: String?) {
        guard isOpening else { return }
        isOpening = false
        let work = afterOpening
        afterOpening = []
        let actions = actionsAfterOpening
        actionsAfterOpening = []
        treeWhileWaiting = nil
        let maxDescribeGen = Self.maxQueuedDescribeGeneration(in: work)
        defer { resumeOpenWaiters() }
        guard !isDeleted, let session else {
            if let maxDescribeGen {
                ConversationManager.shared.files.clearLocalInfoPending(conversationId, ifAtMost: maxDescribeGen)
            }
            return
        }
        var skipDescribeHandoff = false
        switch opening {
        case let .opened(opened, attachments):
            store = opened
            ConversationDownloadRequester.forPackage(opened.packageURL)?.openedDidFinish(opened.packageURL)
            installStoreCallbacks()
            attachmentCache.merge(attachments) { known, _ in known }
            startWatching()
        case let .notDownloaded(unavailable, error, root):
            store = unavailable
            openError = error
            waitForDownload(creation: creation, packageRelativePath: packageRelativePath, root: root)
        case let .placeholderDownloaded(unavailable, error, package, root):
            store = unavailable
            openError = error
            handoffDownloadedPlaceholder(package: package, creation: creation, packageRelativePath: packageRelativePath, root: root)
        case let .unavailable(unavailable, error):
            store = unavailable
            openError = error
            skipDescribeHandoff = true
            if case .missingPackage? = error as? FDConvStore.StoreError, !conversationId.lowercased().hasPrefix(ConversationIndex.placeholderIdPrefix) {
                // Its package is gone, and may come back (put back from the trash, or synced late).
                waitForDownload(creation: creation, packageRelativePath: packageRelativePath, root: unavailable.root, mayCreatePackage: false)
            }
            if let maxDescribeGen {
                ConversationManager.shared.files.clearLocalInfoPending(conversationId, ifAtMost: maxDescribeGen)
            }
        case .readOnlyMigrationFallback:
            if let maxDescribeGen {
                ConversationManager.shared.files.clearLocalInfoPending(conversationId, ifAtMost: maxDescribeGen)
            }
            tail.removeAll()
            tailAttachments.removeAll()
            pending.removeAll()
            session.enterReadOnlyMigrationFallback(self)
            return
        }
        for item in work {
            switch item {
            case let .writeRow(row, files):
                guard openError == nil, !store.isClosed, tail.contains(where: { $0 === row }) else { continue }
                write(row, files: files)
            case let .describe(change, iconPicture, writeGen, changedAt, replacedTitle):
                if openError == nil, !store.isClosed {
                    if !describe(change, iconPicture: iconPicture, writeGeneration: writeGen, replacedTitle: replacedTitle, waitingSince: changedAt), let writeGen {
                        ConversationManager.shared.files.clearLocalInfoPending(conversationId, ifAtMost: writeGen)
                    }
                } else if !skipDescribeHandoff {
                    Self.describeOnQueue(
                        change, iconPicture: iconPicture, conversationId: conversationId, creation: creation,
                        packagePath: packageRelativePath, writeGeneration: writeGen, changedAt: changedAt, replacedTitle: replacedTitle,
                    )
                }
            }
        }
        if !isWaitingForDownload { session.endActivity() }
        session.refreshContentsFromDatabase()
        for action in actions { action() }
    }

    /// Waits until the package is open (at once when it is), or until the awaiting task is cancelled (step 3, commit
    /// 3.6; Ato 5757 M1): a send stopped while the file opens wakes immediately without waiting for `openOnQueue`.
    @MainActor
    func waitUntilOpen() async {
        guard isOpening, !Task.isCancelled else { return }
        let waiterId = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let resumeNow: Bool = openWaiters.withLock { state in
                    if !isOpening || state.cancelled.remove(waiterId) != nil { return true }
                    state.waiters[waiterId] = continuation
                    return false
                }
                if resumeNow { continuation.resume() }
            }
        } onCancel: { [weak self] in
            guard let self else { return }
            let continuation: CheckedContinuation<Void, Never>? = openWaiters.withLock { state in
                if let waiting = state.waiters.removeValue(forKey: waiterId) { return waiting }
                state.cancelled.insert(waiterId)
                return nil
            }
            continuation?.resume()
        }
        openWaiters.withLock { _ = $0.cancelled.remove(waiterId) }
    }

    private func resumeOpenWaiters() {
        let waiters: [CheckedContinuation<Void, Never>] = openWaiters.withLock { state in
            let list = Array(state.waiters.values)
            state.waiters.removeAll()
            state.cancelled.removeAll()
            return list
        }
        for waiter in waiters {
            waiter.resume()
        }
    }

    /// What changed about the conversation (the list's rename, favourite, icon, auto-rename) written to its file through
    /// the open store, without waiting (`FDConvStore.describe`); while the package is being opened, once it is (step 3,
    /// commit 3.5), and on the conversation's queue when it then could not be opened, as for a conversation with no
    /// session. False when it is not written. `replacedTitle`: set when the app makes the change up itself, the title in the list
    /// (`FDConvStore.describe(automatic:)`). `waitingSince`: when it was changed, if it had to wait.
    @discardableResult
    func describe(
        _ change: ConversationInfo, iconPicture: Data?, writeGeneration: Int? = nil, replacedTitle: String? = nil, waitingSince changedAt: Int64? = nil,
    ) -> Bool {
        guard !isOpening else {
            let now = ConversationTimestamp.milliseconds(of: Date())
            afterOpening.append(.describe(change, iconPicture, writeGeneration, changedAt: now, replacedTitle: replacedTitle))
            return true
        }
        do {
            let written = if let replacedTitle {
                try store.describe(automatic: change, replacing: replacedTitle, iconPicture: iconPicture)
            } else if let changedAt {
                try store.describe(change, changedAt: changedAt, iconPicture: iconPicture)
            } else {
                try store.describe(change, iconPicture: iconPicture)
            }
            if written.isEmpty {
                if let writeGeneration { ConversationManager.shared.files.clearLocalInfoPending(conversationId, ifAtMost: writeGeneration) }
                // The list shows what the file says.
                ConversationManager.shared.files.activeReconciler?.reconcilePackage(at: store.packageURL)
                return false
            }
        } catch {
            Logger.app.errorFile("[KWWK] cannot write the info of conversation \(conversationId): \(error.logCode)")
            if let writeGeneration {
                ConversationManager.shared.files.clearLocalInfoPending(conversationId, ifAtMost: writeGeneration)
            }
            return false
        }
        return true
    }

    private static func describeOnQueue(
        _ change: ConversationInfo,
        iconPicture: Data?,
        conversationId: Conversation.ID,
        creation: Date,
        packagePath: String?,
        writeGeneration: Int?,
        changedAt: Int64,
        replacedTitle: String?,
    ) {
        let reconciler = ConversationManager.shared.files.activeReconciler
        let fileList = ConversationManager.shared.files
        FDConvStore.describe(
            change, iconPicture: iconPicture, conversationId: conversationId, creation: creation, packagePath: packagePath,
            root: try FDConvSession.packageRoot(), storage: legacyDB, localModels: FDConvSession.localModelNames(),
            createIfMissing: mayCreatePackage(conversationId), changedAt: changedAt, isAutomatic: replacedTitle != nil,
            replacedTitle: replacedTitle,
        ) { error in
            let clearPending = {
                if let writeGeneration {
                    fileList.clearLocalInfoPending(conversationId, ifAtMost: writeGeneration)
                }
            }
            guard error == nil, let reconciler, let resolvedRoot = try? FDConvSession.packageRoot() else {
                clearPending()
                return
            }
            let relPath = packagePath
                ?? ConversationIndex.packagePath(fromPlaceholderId: conversationId.lowercased())
                ?? ConversationPackage.relativePath(
                    conversationId: conversationId, creationMilliseconds: ConversationTimestamp.milliseconds(of: creation),
                )
            let package = FDConvStore.locatePackage(conversationId: conversationId, creation: creation, indexedPath: relPath, root: resolvedRoot)
            if FDConvStore.packageStatus(of: package) == .downloaded {
                // It may not be written: the list takes what the file says.
                if replacedTitle != nil { clearPending() }
                reconciler.reconcilePackage(at: package) {
                    clearPending()
                }
            } else {
                // Handed off to `PendingConversationEdits`: clear `localInfoGeneration` so future remote updates are
                // never masked (Ato 5768 M2).
                clearPending()
                let pending = PendingConversationEdits.all(in: PendingConversationEdits.fileURL(root: resolvedRoot))
                DispatchQueue.main.async {
                    fileList.refreshPendingEdits(pending)
                    ConversationManager.shared.scanAll()
                }
            }
        }
    }

    /// On-device model ids and their names, which the conversion stores with a reply.
    static func localModelNames(_ manager: ModelManager = .shared) -> [String: String] {
        var names: [String: String] = [:]
        for model in manager.localModels.value {
            names[model.id] = model.model_identifier
        }
        if #available(iOS 26.0, macCatalyst 26.0, *) {
            let identifier = AppleIntelligenceModel.shared.modelIdentifier
            names[identifier] = manager.modelName(identifier: identifier)
        }
        names[PrivateCloudComputeCenter.modelIdentifier] = manager.modelName(identifier: PrivateCloudComputeCenter.modelIdentifier)
        return names
    }

    private init(
        session: ConversationSession, store: FDConvStore, openError: Error?, opening: Bool = false, attachments: [String: Data] = [:],
    ) {
        self.session = session
        self.store = store
        self.openError = openError
        conversationId = session.id
        isOpening = opening
        attachmentCache = attachments
        backgroundObserver = NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            self?.writeReplyReceivedSoFar()
        }
        if !opening {
            installStoreCallbacks()
            startWatching()
        }
    }

    /// Notifies the File Provider copy keeper and Files app after the app writes into this conversation's `files/`.
    func notifyConversationFilesChanged() {
        let packageURL = store.packageURL
        let root = DataAreaRegistry.area(containing: packageURL)?.conversationsURL ?? store.root
        guard let path = FDConvStore.relativePath(ofPackage: packageURL, root: root) else { return }
        FilesCopyKeeper.shared.changed(conversations: [path])
        #if !targetEnvironment(macCatalyst)
            SharedFilesDomain.signalChanges(inConversations: [path])
        #endif
    }

    /// Hooks `store` so a persistent async write failure reloads UI + list from disk (Ato 5738 item 1) and a successful
    /// async write keeps the index row and full-text table fresh.
    private func installStoreCallbacks() {
        let location = store.location
        location.onChange = { [weak self] change in
            DispatchQueue.main.async { self?.packageLocationDidChange(change, at: location) }
        }
        if location.isMissing { DispatchQueue.main.async { [weak self] in self?.packageLocationDidChange(.missing, at: location) } }
        store.onReloadedFromFile = { [weak self] in
            guard let self, !isDeleted, !store.isClosed, let session else { return }
            Logger.app.errorFile("[KWWK] reloaded open conversation \(conversationId) from disk after async write failure")
            ConversationManager.shared.conversationFileDescribed(conversationId, info: store.info, replace: true)
            ConversationSessionManager.shared.refreshFromFile(session)
        }
        store.onReloadFailed = { [weak self] in
            guard let self, !isDeleted, !store.isClosed else { return }
            Logger.app.errorFile("[KWWK] failed to reload open conversation \(conversationId) from disk after async write failure")
            if !store.hasAsyncWritesInFlight {
                ConversationManager.shared.files.clearLocalInfoPending(conversationId)
            }
        }
        store.onAsyncWriteSucceeded = { [weak self] in
            guard let self, !isDeleted, !store.isClosed else { return }
            ConversationManager.shared.conversationFileWritten(
                conversationId, packageURL: store.packageURL, clearPendingWrites: !store.hasAsyncWritesInFlight,
            )
        }
        store.onUnwrittenChanged = { [weak self] in
            guard let self, !isDeleted else { return }
            show()
        }
    }

    /// The package of the open conversation was found elsewhere, or nowhere (main thread). Moved: the store writes at its new
    /// place already; the index learns of it. Gone: the session becomes unavailable (`openFailureMessage`) and nothing is
    /// written any more, so the package is not made again. The reply being received is kept beside the folder of
    /// conversations and its run stopped, the composer keeps its text, and the package is looked for in case it comes back.
    private func packageLocationDidChange(_ change: ConversationPackageLocation.Change, at location: ConversationPackageLocation) {
        guard !isDeleted, !isOpening, openError == nil, !store.isClosed, store.location === location, let session else { return }
        switch change {
        case let .moved(_, package, byPresenter):
            if watcher != nil, let area = DataAreaRegistry.area(containing: package),
               let newPath = FDConvStore.relativePath(ofPackage: package, root: area.conversationsURL),
               newPath != watchedPath
            {
                if let oldPath = watchedPath { ConversationManager.shared.files.setOpen(false, packageAt: oldPath) }
                watchedPath = newPath
                ConversationManager.shared.files.setOpen(true, packageAt: newPath)
            }
            if !byPresenter { watcher?.check() }
            ConversationManager.shared.conversationFileWritten(conversationId, packageURL: package)
        case .missing:
            // Found again meanwhile.
            guard location.isMissing else { return }
            let wasGenerating = turn.map { !$0.ended } ?? false
            Logger.app.errorFile("[KWWK] the file of open conversation \(conversationId) is gone; it is shown as unavailable and not made again\(wasGenerating ? ", its reply stops" : "")")
            let creation = ConversationManager.shared.conversation(identifier: conversationId)?.creation
                ?? store.contents.header?.timestampMilliseconds.map { Date(timeIntervalSince1970: TimeInterval($0) / 1000) } ?? Date()
            if let turn, let live = turn.live { writeDraft(live, turn: turn, now: true, launchId: FDConvStore.orphanedLaunchId) }
            replyStoppedOnMissingPackage = wasGenerating
            store.ownFilePresenter = nil
            stopWatching()
            store.close()
            incoming = nil
            pending.removeAll()
            openError = FDConvStore.StoreError.missingPackage(conversationId.lowercased())
            session.currentTask?.cancel()
            rebuild()
            waitForDownload(
                creation: creation, packageRelativePath: FDConvStore.relativePath(ofPackage: location.url, root: store.root),
                root: store.root, mayCreatePackage: false,
            )
        }
    }

    /// A conversation of a data area (step 3): what other devices write to its package is shown as it arrives. The
    /// watcher is on a queue of its own and looks at the package on the conversation's queue; only what it read comes to
    /// the main thread (`packageDidChange`).
    private func startWatching() {
        guard watcher == nil, openError == nil, let area = DataAreaRegistry.area(containing: store.packageURL) else { return }
        let location = store.location
        let watcher = ConversationPackageWatcher(location: location, conversationId: store.conversationId, versions: area.versions) { [weak self] contents in
            DispatchQueue.main.async { self?.packageDidChange(contents) }
        }
        watcher.onPresenterChanged = { [weak self, weak watcher] in
            guard let self, let watcher, !store.isClosed, store.location === location else { return }
            store.ownFilePresenter = watcher.filePresenter
        }
        self.watcher = watcher
        watcher.start()
        if let path = FDConvStore.relativePath(ofPackage: store.packageURL, root: area.conversationsURL) {
            watchedPath = path
            ConversationManager.shared.files.setOpen(true, packageAt: path)
        }
        store.ownFilePresenter = watcher.filePresenter
    }

    private func stopWatching() {
        watcher?.stop()
        if let watchedPath { ConversationManager.shared.files.setOpen(false, packageAt: watchedPath) }
        watchedPath = nil
    }

    deinit {
        closedState.withLock { $0 = true }
        downloadWaitWork?.cancel()
        downloadWaitWork = nil
        if let networkRecoveryObserver { NotificationCenter.default.removeObserver(networkRecoveryObserver) }
        store.ownFilePresenter = nil
        stopWatching()
        if let backgroundObserver { NotificationCenter.default.removeObserver(backgroundObserver) }
        if let maxDescribeGen = Self.maxQueuedDescribeGeneration(in: afterOpening) {
            ConversationManager.shared.files.clearLocalInfoPending(conversationId, ifAtMost: maxDescribeGen)
        }
        resumeOpenWaiters()
    }

    /// Whether the package is nowhere in the folder of conversations any more.
    private var isPackageMissing: Bool {
        if case .missingPackage? = openError as? FDConvStore.StoreError { true } else { store.location.isMissing }
    }

    /// Whether the package is in iCloud and not on this device yet (the session waits for it, `waitForDownload`).
    var isWaitingForDownload: Bool {
        guard let error = openError as? DataAreaError, case .notDownloaded = error else { return false }
        return true
    }

    /// Closes and invalidates a placeholder session whose package vanished or was remotely deleted (Ato 5778 edge case 2).
    private func closeMissingOrDeletedPlaceholder() {
        let id = conversationId
        let currentSession = session
        close()
        currentSession?.cancelCurrentTask {}
        ConversationSessionManager.shared.invalidateSession(for: id)
    }

    /// Hands off a newly downloaded placeholder package to the index reconciler so the real UUID's serial queue flushes
    /// pending offline edits and `applyIndexUpdate` transitions `ChatSelection` to the real UUID session (Ato 5768 H3).
    /// Stops polling and closes the placeholder session cleanly if reconciliation finds the conversation remotely deleted
    /// or its package missing (Ato 5778 edge case 2).
    private func handoffDownloadedPlaceholder(
        package: URL,
        creation: Date,
        packageRelativePath: String?,
        root: URL,
        retryDelay: TimeInterval = 1,
    ) {
        let id = conversationId
        guard !isDeleted, session != nil else { return }
        if let reconciler = ConversationManager.shared.files.activeReconciler {
            reconciler.reconcilePackage(at: package, replacingPlaceholderId: id) { [weak self] result in
                DispatchQueue.main.async { [weak self] in
                    guard let self, !isDeleted, session != nil else { return }
                    switch result {
                    case .deleted, .missing:
                        closeMissingOrDeletedPlaceholder()
                    case .indexed(_, replacedPlaceholder: true):
                        // `applyIndexUpdate` transitions and closes the placeholder session; avoid rescheduling poll.
                        return
                    case .indexed(_, replacedPlaceholder: false), .notDownloaded, .unreadable:
                        waitForDownload(creation: creation, packageRelativePath: packageRelativePath, root: root, delay: retryDelay)
                    }
                }
            }
        } else {
            waitForDownload(creation: creation, packageRelativePath: packageRelativePath, root: root, delay: retryDelay)
        }
    }

    /// What one look at a package that was not downloaded came to (`waitForDownload`), handed to the main thread.
    private enum DownloadLook: @unchecked Sendable {
        /// Still in iCloud: its download was asked for again; the list says it is downloading.
        case stillDownloading
        /// Still in iCloud, and iCloud said why it could not download it (`ubiquitousItemDownloadingErrorKey`): the list
        /// shows the reason, and it is asked for again.
        case downloadFailed(String)
        /// Downloaded and opened: the session takes it.
        case opened(OpenedStore)
        /// The conversation was deleted (its marker): the reason is shown, nothing more is looked for.
        case deleted(Error)
        /// Not there, or there and not readable: the reason is shown, and it is looked for again (it may still come).
        case notReadable(Error)
        /// A 5.x conversation whose package was not there: opened again as at first (`openOnQueue`), which converts it
        /// once what the conversion waited for (its converted package, its deletion marker) is downloaded.
        case reopened(OpeningBox)
    }

    /// Explicitly retries downloading this conversation right now (called when the user taps/re-opens a waiting
    /// conversation in `ChatView` or when network recovers), bypassing backoff and waking `waitForDownload` immediately.
    func retryDownloadOnUserOpen() {
        assert(Thread.isMainThread)
        guard !isDeleted, session != nil, let ctx = downloadWaitContext else { return }
        // Avoid double-triggering during the initial open within the same second.
        guard Date().timeIntervalSince(openedAt) >= 1.0 else { return }
        guard isWaitingForDownload else { return lookForMissingPackageNow() }
        let id = conversationId
        guard ConversationIndex.packageProblem(ofRowId: id) == nil else { return }
        let isPlaceholder = id.lowercased().hasPrefix(ConversationIndex.placeholderIdPrefix)
        let knownPath = isPlaceholder ? ctx.packageRelativePath : (ConversationManager.shared.packageRelativePath(for: id) ?? ctx.packageRelativePath)
        let package = knownPath.map { ctx.root.appendingPathComponent($0, isDirectory: true) } ?? store.packageURL
        ConversationDownloadRequester.forPackage(package)?.requestOpenedSoon(package, conversationId: id, force: true)
        waitForDownload(creation: ctx.creation, packageRelativePath: knownPath, root: ctx.root, delay: 0.5, mayCreatePackage: ctx.mayCreatePackage)
    }

    /// Looks for a package that is gone right away, through the whole folder: the list has it again, or the person opens
    /// the conversation.
    func lookForMissingPackageNow() {
        guard !isDeleted, session != nil, !isWaitingForDownload, let ctx = downloadWaitContext else { return }
        nextFolderSearch = .distantPast
        waitForDownload(creation: ctx.creation, packageRelativePath: ctx.packageRelativePath, root: ctx.root, delay: 0.5, mayCreatePackage: ctx.mayCreatePackage)
    }

    private func installNetworkRecoveryObserverIfNeeded() {
        guard networkRecoveryObserver == nil else { return }
        networkRecoveryObserver = NotificationCenter.default.addObserver(
            forName: ConversationDownloadRequester.networkDidRecoverNotification,
            object: nil,
            queue: .main,
        ) { [weak self] _ in
            guard let self, !isDeleted, session != nil, isWaitingForDownload, let ctx = downloadWaitContext else { return }
            waitForDownload(creation: ctx.creation, packageRelativePath: ctx.packageRelativePath, root: ctx.root, delay: 0.5, mayCreatePackage: ctx.mayCreatePackage)
        }
    }

    private func stopWaitingForDownload() {
        downloadWaitWork?.cancel()
        downloadWaitWork = nil
        downloadWaitContext = nil
        if let networkRecoveryObserver {
            NotificationCenter.default.removeObserver(networkRecoveryObserver)
            self.networkRecoveryObserver = nil
        }
    }

    /// Looks at the package again after `delay` on the conversation's queue, without the main thread waiting, until it is
    /// downloaded. For a placeholder id (`fdconv-pending:<path>`), hands off to `reconciler.reconcilePackage` instead
    /// of loading a real `FDConvStore` on the placeholder queue (Ato 5768 H3). For an evicted real-UUID conversation,
    /// opens it on its own queue and gives the session the new engine (`ConversationSession.replaceEngine`).
    ///
    /// Every look ends in a state the list shows (Ato 6170): downloading, opened, or the reason it cannot be opened. A
    /// package that is not there (a 5.x conversation whose conversion waits for iCloud, a package another device moved)
    /// is no longer a silent stop that left the session waiting for ever.
    /// - Parameter mayCreatePackage: false for a conversation that had its package, which is never converted again.
    private func waitForDownload(creation: Date, packageRelativePath: String?, root: URL, delay: TimeInterval = 1, mayCreatePackage: Bool = true) {
        let id = conversationId
        let isPlaceholder = id.lowercased().hasPrefix(ConversationIndex.placeholderIdPrefix)
        let models = Self.localModelNames()
        let reader = LegacyReaderBox(AppEnvironment.current.legacyDatabase)
        let closedState = closedState
        let baseNextDelay = min(delay * 2, Self.downloadLookMaxInterval)
        downloadWaitContext = DownloadWaitContext(
            creation: creation, packageRelativePath: packageRelativePath, root: root, mayCreatePackage: mayCreatePackage,
        )
        installNetworkRecoveryObserverIfNeeded()
        downloadWaitWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !isDeleted, session != nil else { return }
            // The list may know where the package is by now (it was listed after this session opened, or moved).
            let knownPath = isPlaceholder ? packageRelativePath : (ConversationManager.shared.packageRelativePath(for: id) ?? packageRelativePath)
            let expected = knownPath.map { root.appendingPathComponent($0, isDirectory: true) } ?? store.packageURL
            let allowsCreatingPackage = mayCreatePackage && Self.mayCreatePackage(id)
            let wasMissing = isPackageMissing
            // `!(a < b)`, not `>=`: see Date+BackDeployedComparison.swift.
            let searchesFolder = !(Date() < nextFolderSearch)
            DataAreaQueue.conversation(id).enqueue { [weak self, closedState] in
                guard self != nil, !closedState.withLock({ $0 }) else { return }
                var found: URL? = isPlaceholder ? expected : FDConvStore.packageAtItsPlaces(
                    conversationId: id, creation: creation, indexedPath: FDConvStore.relativePath(ofPackage: expected, root: root), root: root,
                )
                let isAway = found == nil
                var isMarkedDeleted = false
                if isAway, case .deletedAt? = ConversationDeletion.marker(at: ConversationDeletion.markerURL(root: root, conversationId: id)) {
                    isMarkedDeleted = true
                } else if isAway, searchesFolder {
                    found = FDConvStore.existingPackage(conversationId: id, root: root)
                }
                let package = found ?? expected
                let status = FDConvStore.packageStatus(of: package)
                let requester = ConversationDownloadRequester.forPackage(package)
                if isPlaceholder {
                    // Asked for again while it stays away (backed off exponentially).
                    if status == .notDownloaded { requester?.requestOpened(package, conversationId: id) }
                    let retryDelay = requester?.nextRetryDelay(for: package)
                    let effectiveNextDelay = retryDelay.map {
                        min(max(baseNextDelay, $0), Self.backedOffDownloadLookMaxInterval)
                    } ?? baseNextDelay
                    DispatchQueue.main.async { [weak self] in
                        guard let self, !isDeleted, session != nil else { return }
                        switch status {
                        case .downloaded:
                            handoffDownloadedPlaceholder(
                                package: package,
                                creation: creation,
                                packageRelativePath: packageRelativePath,
                                root: root,
                                retryDelay: baseNextDelay,
                            )
                        case .missing:
                            closeMissingOrDeletedPlaceholder()
                        case .notDownloaded:
                            waitForDownload(creation: creation, packageRelativePath: packageRelativePath, root: root, delay: effectiveNextDelay)
                        }
                    }
                    return
                }
                let look: DownloadLook
                switch status {
                case .notDownloaded:
                    // Asked for again while it stays away (backed off exponentially when failing or stalled).
                    let download = requester?.requestOpened(package, conversationId: id)
                    look = download?.failure.map { .downloadFailed($0) } ?? .stillDownloading
                case .downloaded:
                    do {
                        let store = try FDConvStore.open(
                            conversationId: id, creation: creation, root: root, packageOverride: package, localModels: models,
                            createIfMissing: false,
                        )
                        Self.recoverReplyDraft(in: store)
                        look = .opened(OpenedStore(store, attachments: Self.shownAttachments(of: store.tree, conversationId: id, read: store.attachmentData)))
                    } catch let storeError as FDConvStore.StoreError where storeError == .conversationDeleted(id.lowercased()) {
                        look = .deleted(storeError)
                    } catch let areaError as DataAreaError {
                        if case .notDownloaded = areaError {
                            look = requester?.lastFailure(for: package).map { .downloadFailed($0) } ?? .stillDownloading
                        } else {
                            look = .notReadable(areaError)
                        }
                    } catch {
                        Logger.app.errorFile("[KWWK] the downloaded conversation file of \(SyncLog.id(id)) cannot be opened yet: \(error.logCode)")
                        look = .notReadable(error)
                    }
                case .missing:
                    let storage = Self.legacyReader(reader.reader, root: root)
                    if isMarkedDeleted {
                        look = .deleted(FDConvStore.StoreError.conversationDeleted(id.lowercased()))
                    } else if allowsCreatingPackage, (try? storage.legacyConversationSnapshot(identifier: id)) != nil {
                        look = .reopened(OpeningBox(Self.openOnQueue(
                            conversationId: id, creation: creation, packageRelativePath: knownPath,
                            storage: storage, localModels: models, allowsCreatingPackage: allowsCreatingPackage,
                        )))
                    } else {
                        if !wasMissing {
                            Logger.app.errorFile("[KWWK] the conversation file of \(SyncLog.id(id)) is not at \(SyncLog.package(package)) any more")
                        }
                        look = .notReadable(FDConvStore.StoreError.missingPackage(id.lowercased()))
                    }
                }
                // While backed off after a failure, align polling with the requester's retry delay instead of waking
                // every 10 s; while actively downloading with no failure, keep responsive 1 -> 10 s checks.
                let effectiveNextDelay: TimeInterval
                if case .downloadFailed = look, let retryDelay = requester?.nextRetryDelay(for: package), retryDelay > 0 {
                    effectiveNextDelay = min(max(baseNextDelay, retryDelay), Self.backedOffDownloadLookMaxInterval)
                } else {
                    effectiveNextDelay = baseNextDelay
                }
                guard !closedState.withLock({ $0 }) else { return }
                DispatchQueue.main.async { [weak self] in
                    guard let self, !isDeleted, session != nil else { return }
                    if !isAway {
                        (missingSince, nextFolderSearch) = (nil, .distantPast)
                    } else if searchesFolder {
                        // Each search waits as long as the package has been away: a folder of thousands is slow to go through.
                        let since = missingSince ?? Date()
                        missingSince = since
                        nextFolderSearch = Date().addingTimeInterval(min(max(Date().timeIntervalSince(since), 1), Self.folderSearchMaxInterval))
                    }
                    applyDownloadLook(
                        look, creation: creation, packageRelativePath: knownPath, root: root,
                        nextDelay: effectiveNextDelay, mayCreatePackage: mayCreatePackage,
                    )
                }
            }
        }
        downloadWaitWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Shows what a look at a package that was not downloaded came to (main thread), and looks again when it may still
    /// come. Only triggers `rebuild()` when the waiting error or failure message actually changed, avoiding redundant
    /// `MessageListView` diffs while idle.
    private func applyDownloadLook(_ look: DownloadLook, creation: Date, packageRelativePath: String?, root: URL, nextDelay: TimeInterval, mayCreatePackage: Bool) {
        guard let session else { return }
        let waitAgain = { [weak self] in
            self?.waitForDownload(creation: creation, packageRelativePath: packageRelativePath, root: root, delay: nextDelay, mayCreatePackage: mayCreatePackage)
        }
        switch look {
        case .stillDownloading:
            let changed = !isWaitingForDownload || downloadFailure != nil
            downloadFailure = nil
            if changed {
                showWaiting(DataAreaError.notDownloaded(path: packageRelativePath ?? store.packageURL.lastPathComponent))
            }
            waitAgain()
        case let .downloadFailed(reason):
            let changed = !isWaitingForDownload || downloadFailure != reason
            if downloadFailure != reason {
                Logger.app.errorFile("[KWWK] iCloud cannot download the conversation file of \(SyncLog.id(conversationId)); backing off")
            }
            downloadFailure = reason
            if changed {
                showWaiting(DataAreaError.notDownloaded(path: packageRelativePath ?? store.packageURL.lastPathComponent))
            }
            waitAgain()
        case let .opened(opened):
            stopWaitingForDownload()
            ConversationDownloadRequester.forPackage(opened.store.packageURL)?.openedDidFinish(opened.store.packageURL)
            Logger.app.infoFile("[KWWK] conversation \(conversationId) downloaded, opened from \(SyncLog.package(opened.store.packageURL))")
            ConversationManager.shared.conversationFileWritten(opened.store.conversationId, packageURL: opened.store.packageURL)
            session.replaceEngine(FDConvSession(session: session, store: opened.store, openError: nil, attachments: opened.attachments))
        case let .deleted(error):
            let context = downloadWaitContext
            stopWaitingForDownload()
            // Kept for a conversation that comes back (`lookForMissingPackageNow`).
            downloadWaitContext = context
            Logger.app.infoFile("[KWWK] conversation \(conversationId) was deleted while it downloaded")
            showWaiting(error)
        case let .notReadable(error):
            let changed = (openError as NSError?) != (error as NSError)
            if changed { showWaiting(error) }
            waitAgain()
        case let .reopened(box):
            switch box.opening {
            case let .opened(opened, attachments):
                stopWaitingForDownload()
                Logger.app.infoFile("[KWWK] conversation \(conversationId) opened after waiting, from \(SyncLog.package(opened.packageURL))")
                ConversationManager.shared.conversationFileWritten(opened.conversationId, packageURL: opened.packageURL)
                session.replaceEngine(FDConvSession(session: session, store: opened, openError: nil, attachments: attachments))
            case let .notDownloaded(_, error, _), let .placeholderDownloaded(_, error, _, _):
                if !isWaitingForDownload { showWaiting(error) }
                waitAgain()
            case let .unavailable(_, error):
                stopWaitingForDownload()
                showWaiting(error)
            case .readOnlyMigrationFallback:
                stopWaitingForDownload()
                tail.removeAll()
                tailAttachments.removeAll()
                pending.removeAll()
                session.enterReadOnlyMigrationFallback(self)
            }
        }
    }

    /// The reason the rows are not there yet changed: the list shows it (`rebuild`).
    private func showWaiting(_ error: Error) {
        let previous = openFailureMessage
        let wasWaiting = isWaitingForDownload
        openError = error
        if openFailureMessage != previous || wasWaiting || isWaitingForDownload {
            rebuild()
        }
    }

    /// A store opened on the conversation's queue, handed to the main thread with its preloaded attachment bytes.
    private final class OpenedStore: @unchecked Sendable {
        let store: FDConvStore
        let attachments: [String: Data]
        init(_ store: FDConvStore, attachments: [String: Data]) {
            self.store = store
            self.attachments = attachments
        }
    }

    /// The package as it is after a change the watcher saw (main thread). Lines this store has are its own writes coming
    /// back: nothing happens. Otherwise the rows are built again with it, as a change of the database rows did on today's
    /// path (`ConversationSessionManager.refreshFromFile`): at once, or once the send in progress ends
    /// (`resolvePendingRefresh`), so a send's rows are never dropped mid-send.
    private func packageDidChange(_ contents: ConversationFileContents) {
        guard !isDeleted, !isOpening, openError == nil, !store.isClosed else { return }
        if !attachmentCache.isEmpty { store.restoreAttachments(attachmentCache) }
        guard store.isChanged(by: contents), let session else { return }
        incoming = contents
        ConversationSessionManager.shared.refreshFromFile(session)
    }

    // MARK: Rows

    /// Builds the rows from the file again (opening, `refreshContentsFromDatabase`); rows not in the file yet stay after them.
    /// What another device wrote, when the watcher saw some (`packageDidChange`), is taken into the store first.
    func reload() {
        if let incoming {
            self.incoming = nil
            let before = store.contents.lines
            if !store.isClosed, store.isChanged(by: incoming), store.adopt(incoming) {
                foreignReloads += 1
                // Another device's records may name files that were not here when they were looked for.
                missingAttachments.removeAll()
                noteAdopted(incoming.lines, before: before, count: store.contents.lines.count)
                ConversationManager.shared.conversationFileDescribed(conversationId, info: store.info)
                ConversationManager.shared.conversationFileWritten(conversationId, packageURL: store.packageURL)
            }
        }
        session?.linkedContents.removeAll()
        rebuild()
    }

    /// Off the main thread: every record is compared.
    private func noteAdopted(_ lines: [ConversationLine], before: [ConversationLine], count: Int) {
        let id = conversationId
        DispatchQueue.global(qos: .utility).async {
            let known = Dictionary(before.map { ($0.id, $0.raw) }, uniquingKeysWith: { _, last in last })
            let changed = lines.count { line in known[line.id].map { $0 != line.raw } ?? false }
            SyncLog.info("\(id) took another device's change records=\(before.count)->\(count) changed=\(changed) last=\(SyncLog.record(lines.last))")
        }
    }

    private func rebuild() {
        if isOpening {
            // Being opened (step 3, commit 3.5): the rows added meanwhile, and nothing in place of the file's rows (Ato
            // 6170: never a reply's "Thinking…" row, which no reply is behind); the list says so when it takes long.
            let read = treeWhileWaiting.map { tree in
                FDConvDisplayRows.rows(
                    of: tree,
                    conversationId: conversationId,
                    emptyMessage: String(localized: "Empty message."),
                    compactionMessage: KWWKContextPolicy.compactedHintText,
                ) { attachmentCache[$0] }
            }
            baseRows = read?.messages ?? []
            baseAttachments = read?.attachments ?? [:]
            show()
            publishLoadState(read != nil ? .loaded : isOpeningSlowly ? .loadingSlowly : .loading)
            return
        }
        if isWaitingForDownload {
            // Not downloaded yet: the list says it is downloading (`LoadState.downloading`), until the package is here.
            baseRows = []
            baseAttachments = [:]
            tail.removeAll()
            // Never a reply's "Thinking…" row while it downloads (Ato 6193): no reply runs, sends are refused.
            if let session, session.activityText.value != nil, !ConversationSessionManager.shared.isSessionExecuting(conversationId) {
                session.endActivity()
            }
            show()
            publishLoadState(downloadFailure.map { .downloadFailed($0) } ?? .downloading)
            return
        }
        if let openError {
            // The file cannot be opened: its error, in today's red error row, and nothing else (review item 8).
            let message = unavailableText(for: openError)
            let row = newRow(.assistant, id: "\(conversationId).unavailable")
            row.update(\.document, to: ReplyErrorDocument.document(for: message))
            baseRows = [row]
            baseAttachments = [:]
            tail.removeAll()
            show()
            publishLoadState(.failed(message))
            return
        }
        publishLoadState(.loaded)
        let tree = store.tree
        let built = FDConvDisplayRows.rows(
            of: tree,
            conversationId: conversationId,
            emptyMessage: String(localized: "Empty message."),
            compactionMessage: KWWKContextPolicy.compactedHintText,
            attachmentData: attachmentData,
        )
        loadAttachments()
        // The previous versions button switches between the file's branches: each row's versions are the other branches
        // where the conversation forks above it (`branchVersions`), never the converted `fd.versionOf` siblings on their
        // own (they are branches too).
        let switches = FDConvDisplayRows.branchVersions(of: tree, emptyMessage: String(localized: "Empty message."))
        for row in built.messages {
            if let versions = switches[row.objectId] {
                session?.encodeAdditionalInfoAndAttachToMessage(row, dic: [FDConvDisplayRows.Key.previousVersions: versions])
            } else if row.role == .assistant, !tree.versions(of: row.objectId).isEmpty {
                // Only a reply with converted versions has the key (`FDConvDisplayRows.assistantRow`).
                session?.removeAdditionalInfoKeys([FDConvDisplayRows.Key.previousVersions], from: row)
            }
        }
        baseRows = built.messages
        baseAttachments = built.attachments
        // Rows not in the file stay: those other features added that are not written yet, and the rows of a send in
        // progress not written yet (the reply being received, a tool running), which a rebuild mid-send must not drop
        // (review item 13).
        let running = turn.map { !$0.ended } ?? false
        tail.removeAll { row in
            pending[row.objectId] == nil
                && !inFlightAsyncRowIDs.contains(row.objectId)
                && !(running && tree.entry(id: row.objectId) == nil)
        }
        let kept = Set(tail.map(\.objectId))
        tailAttachments = tailAttachments.filter { kept.contains($0.key) }
        show()
    }

    private func show(sent: Row? = nil) {
        var rows = baseRows
        if let shownUpTo, let index = rows.firstIndex(where: { $0.objectId == shownUpTo.id }) {
            rows.removeSubrange((shownUpTo.including ? index + 1 : index)...)
        }
        var displayed = rows + tail
        if !isOpening, openError == nil {
            let shows = displayed.contains { $0.role == .user || $0.role == .assistant }
            Self.shownMessages.withLock { $0[conversationId.lowercased()] = shows }
            ConversationManager.shared.files.updateHasChatMessages(conversationId, hasChatMessages: shows)
            // Not during a send: its next record may still get them written.
            if turn == nil, let error = store.unwrittenError {
                let notice = ReplyErrorDocument.document(for: String(localized: "This reply hasn't been saved yet: \(error.localizedDescription)"))
                let row = unwrittenNotice ?? newRow(.assistant, id: unwrittenNoticeId)
                unwrittenNotice = row
                if row.document != notice { row.update(\.document, to: notice) }
                displayed.append(row)
            } else {
                unwrittenNotice = nil
            }
        }
        session?.showRows(displayed, attachments: baseAttachments.merging(tailAttachments) { _, added in added }, sent: sent)
    }

    private func notify() { session?.notifyMessagesDidChange() }

    /// The rows as the message list gets them (`ConversationSession.notifyMessagesDidChange`): copies made here on the
    /// main thread, where this path changes its rows, since the list reads them on a queue of its own. A row unchanged
    /// since the last call keeps its copy, so only the rows that changed (as a rule the reply streaming) are copied again.
    func publishedRows(_ rows: [Row]) -> [Row] {
        assert(Thread.isMainThread)
        var next: [ObjectIdentifier: (row: Row, copy: Row)] = [:]
        next.reserveCapacity(rows.count)
        let copies = rows.map { row in
            let key = ObjectIdentifier(row)
            if let known = published[key], known.row === row, FDConvDisplayRows.isSnapshot(known.copy, of: row) {
                next[key] = known
                return known.copy
            }
            let copy = FDConvDisplayRows.snapshot(of: row)
            next[key] = (row, copy)
            return copy
        }
        published = next
        return copies
    }

    /// The bytes of an attachment the rows show: from the cache, or nil for now and read on the conversation's queue
    /// (`loadAttachments`), the rows built again once they are here (step 3, commit 3.5: never read on the main thread).
    private func attachmentData(_ name: String) -> Data? {
        if let cached = attachmentCache[name] { return cached }
        if !missingAttachments.contains(name), !loadingAttachments.contains(name) { attachmentsToLoad.insert(name) }
        return nil
    }

    /// Reads the attachment bytes the last rows asked for and the cache did not have, on the conversation's queue; once
    /// they are here they are cached (a name with no file is not asked for again until another device writes) and the
    /// rows built again.
    private func loadAttachments() {
        let names = attachmentsToLoad
        attachmentsToLoad = []
        guard !names.isEmpty, !isOpening, openError == nil else { return }
        loadingAttachments.formUnion(names)
        store.loadAttachmentData(names) { [weak self] found in
            let box = AttachmentsBox(found)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                loadingAttachments.subtract(names)
                attachmentCache.merge(box.found) { known, _ in known }
                let missing = names.subtracting(box.found.keys)
                missingAttachments.formUnion(missing)
                if !missing.isEmpty { noteMissingAttachments(missing, asked: names.count) }
                guard !isDeleted, !box.found.isEmpty else { return }
                rebuild()
            }
        }
    }

    enum LateAttachment {
        case inICloud
        case here(AttachmentsBar.Item?)
    }

    /// Looks again for the file of an attachment the rows show without one: it may have come since they were built, or still
    /// be in iCloud, which is then asked for it. Not on the conversation's queue, which may be waiting for that download.
    @MainActor
    func lookAgain(for item: AttachmentsBar.Item, of messageID: Row.ID) async -> LateAttachment {
        let blocks = store.tree.shownMessage(of: messageID)?["content"]?.arrayValue ?? []
        guard let fd = blocks.lazy.compactMap({ $0["fd"] }).first(where: { $0["id"]?.stringValue.flatMap(UUID.init(uuidString:)) == item.id }),
              let name = fd["file"]?.stringValue
        else { return .here(nil) }
        let file = ConversationPackage.attachmentURL(package: store.packageURL, fileName: name)
        let (isInICloud, data) = await Task.detached { () -> (Bool, Data?) in
            guard DataAreaItems.withoutMaterializing({ DataAreaItems.status(of: file) }) == .notDownloaded else {
                return (false, try? DataAreaFiles.readIfPresent(file))
            }
            try? DataAreaRegistry.area(containing: file)?.startDownloading(file)
            return (true, nil)
        }.value
        guard !isInICloud else { return .inICloud }
        guard let data, !isDeleted else { return .here(nil) }
        attachmentCache[name] = data
        missingAttachments.remove(name)
        rebuild()
        return .here(session?.attachments(for: messageID).lazy.compactMap(\.editorAttachment).first { $0.id == item.id })
    }

    enum ConversationFileResolution: Equatable, Sendable {
        case available(URL)
        case notDownloaded(URL)
        case missing
    }

    /// Walks `files/` and each intermediate ancestor directory along `relativePath` before inspecting the leaf so
    /// an evicted ancestor directory (`.files.icloud`, `files/.sub.icloud`, or dataless `EDEADLK`) returns
    /// `.notDownloaded(ancestorURL)` instead of falsely appearing `.missing`.
    nonisolated static func inspectConversationFile(
        package: URL,
        relativePath: String,
    ) -> ConversationFileResolution {
        guard let normalized = ConversationPackage.normalizedConversationFileRelativePath(relativePath),
              let leafURL = ConversationPackage.conversationFileURL(package: package, relativePath: normalized)
        else {
            return .missing
        }
        let filesDir = ConversationPackage.filesURL(package: package)
        let components = normalized.split(separator: "/").map(String.init)
        var ancestorDirs: [URL] = [filesDir]
        var cursor = filesDir
        for part in components.dropLast() {
            cursor = cursor.appendingPathComponent(part, isDirectory: true)
            ancestorDirs.append(cursor)
        }
        return DataAreaItems.withoutMaterializing {
            let manager = FileManager.default
            for dir in ancestorDirs {
                if ConversationPackage.isSymbolicLink(dir) {
                    return .missing
                }
                let dirStatus: DataAreaItemStatus
                do {
                    dirStatus = try DataAreaItems.readStatus(of: dir)
                } catch {
                    if DataAreaItems.isEvicted(error) {
                        return .notDownloaded(dir)
                    }
                    dirStatus = .downloaded
                }
                switch dirStatus {
                case .notDownloaded:
                    return .notDownloaded(dir)
                case .missing:
                    return .missing
                case .downloaded:
                    var isDir: ObjCBool = false
                    if manager.fileExists(atPath: dir.path, isDirectory: &isDir), !isDir.boolValue {
                        return .missing
                    }
                    if isDirectoryEvicted(dir) {
                        return .notDownloaded(dir)
                    }
                }
            }
            if ConversationPackage.isSymbolicLink(leafURL) {
                return .missing
            }
            let leafStatus: DataAreaItemStatus
            do {
                leafStatus = try DataAreaItems.readStatus(of: leafURL)
            } catch {
                if DataAreaItems.isEvicted(error) {
                    return .notDownloaded(leafURL)
                }
                leafStatus = .downloaded
            }
            switch leafStatus {
            case .downloaded:
                return .available(leafURL)
            case .notDownloaded:
                return .notDownloaded(leafURL)
            case .missing:
                return .missing
            }
        }
    }

    private nonisolated static func isDirectoryEvicted(_ dir: URL) -> Bool {
        if let stream = opendir(dir.path) {
            defer { closedir(stream) }
            errno = 0
            _ = readdir(stream)
            return errno == EDEADLK
        }
        return errno == EDEADLK
    }

    private nonisolated static func triggerConversationFileDownload(for url: URL) {
        if let area = DataAreaRegistry.area(containing: url) {
            try? area.startDownloading(url)
        } else {
            try? FileManager.default.startDownloadingUbiquitousItem(at: url)
        }
    }

    /// Resolves `<package>/files/<conversationFile>` for a truncated text attachment off the main thread after
    /// draining any pending File Provider edits (O(1) no-op when not in iCloud mode or when no requests wait).
    /// Walks `files/` and intermediate ancestor directories first so an evicted ancestor triggers `startDownloading`
    /// on that evicted directory and returns `.notDownloaded(...)` rather than misclassifying the leaf as `.missing`.
    @MainActor
    func resolveConversationFile(
        for item: AttachmentsBar.Item,
        waitForDownload: TimeInterval = 0.25,
    ) async -> ConversationFileResolution {
        guard item.type == .text, let relativePath = item.conversationFile, !relativePath.isEmpty else { return .missing }
        await FilesRequestRunner.shared.drainPendingRequests(waitingAtMost: 2)
        guard !isOpening, openError == nil, !store.isClosed else { return .missing }
        let packageURL = store.packageURL
        guard ConversationPackage.conversationFileURL(package: packageURL, relativePath: relativePath) != nil else {
            return .missing
        }
        return await Task.detached(priority: .userInitiated) {
            let initial = Self.inspectConversationFile(package: packageURL, relativePath: relativePath)
            guard case var .notDownloaded(evictedURL) = initial else { return initial }

            var triggered: Set<URL> = [evictedURL]
            Self.triggerConversationFileDownload(for: evictedURL)

            let afterTrigger = Self.inspectConversationFile(package: packageURL, relativePath: relativePath)
            switch afterTrigger {
            case .available, .missing:
                return afterTrigger
            case let .notDownloaded(nextURL):
                evictedURL = nextURL
                if triggered.insert(nextURL).inserted {
                    Self.triggerConversationFileDownload(for: nextURL)
                }
            }

            if waitForDownload > 0 {
                let deadline = Date().addingTimeInterval(waitForDownload)
                while Date() < deadline {
                    if Task.isCancelled { break }
                    try? await Task.sleep(for: .milliseconds(50))
                    let current = Self.inspectConversationFile(package: packageURL, relativePath: relativePath)
                    switch current {
                    case .available, .missing:
                        return current
                    case let .notDownloaded(nextURL):
                        evictedURL = nextURL
                        if triggered.insert(nextURL).inserted {
                            Self.triggerConversationFileDownload(for: nextURL)
                        }
                    }
                }
            }
            return .notDownloaded(evictedURL)
        }.value
    }

    @MainActor
    func resolveConversationFileURL(for item: AttachmentsBar.Item) async -> URL? {
        if case let .available(url) = await resolveConversationFile(for: item) {
            return url
        }
        return nil
    }

    /// Waits for any queued asynchronous `write(_:files:)` calls (such as Shortcut persistence of large attachments)
    /// to finish writing their files and appending their JSONL records.
    @MainActor
    func waitForPendingRowWrites() async {
        while let current = pendingAsyncRowWrites {
            await current.task.value
            if pendingAsyncRowWrites?.id == current.id { break }
        }
    }

    /// The same for a file of a previous version of `messageID` (`versionAttachments`), whose records have no rows.
    @MainActor
    func lookAgain(for item: AttachmentsBar.Item, inVersionsOf messageID: Row.ID) async -> LateAttachment {
        let files = FDConvDisplayRows.versionAttachments(of: store.tree, forMessage: messageID, attachmentData: { _ in nil }).values.joined()
        guard let file = files.first(where: { UUID(uuidString: $0.id) == item.id }) else { return .here(nil) }
        if case .inICloud = await lookAgain(for: item, of: file.messageId) { return .inICloud }
        return .here(versionAttachments(for: messageID).values.joined().first { $0.id == item.id })
    }

    private func noteMissingAttachments(_ names: Set<String>, asked: Int) {
        let listed = names.count <= SyncLog.namedLimit ? names.map(SyncLog.attachment).sorted().map { " " + $0 }.joined() : ""
        SyncLog.info("\(conversationId) attachments asked=\(asked) found=\(asked - names.count) missing=\(names.count)\(listed)")
    }

    private final class AttachmentsBox: @unchecked Sendable {
        let found: [String: Data]
        init(_ found: [String: Data]) { self.found = found }
    }

    /// Cached attachments for every previous version of `messageID` (never reads disk on the main thread).
    /// Any attachment file not yet in `attachmentCache` is loaded asynchronously on the conversation's queue and
    /// delivered back on the main thread through `onLoaded`.
    func versionAttachments(
        for messageID: Row.ID,
        onLoaded: (@MainActor ([String: [AttachmentsBar.Item]]) -> Void)? = nil,
    ) -> [String: [AttachmentsBar.Item]] {
        assert(Thread.isMainThread)
        guard !isOpening, openError == nil, !store.isClosed else { return [:] }
        let tree = store.tree
        let empty = String(localized: "Empty message.")
        var toLoad: Set<String> = []
        let built = FDConvDisplayRows.versionAttachments(of: tree, forMessage: messageID, emptyMessage: empty) { name in
            if let cached = attachmentCache[name] { return cached }
            if !missingAttachments.contains(name) { toLoad.insert(name) }
            return nil
        }
        let initial = Self.editorAttachmentItems(from: built)
        if !toLoad.isEmpty, let onLoaded {
            let names = toLoad
            store.loadAttachmentData(names) { [weak self] found in
                let box = AttachmentsBox(found)
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    attachmentCache.merge(box.found) { known, _ in known }
                    missingAttachments.formUnion(names.subtracting(box.found.keys))
                    guard !isDeleted, !box.found.isEmpty else { return }
                    let refreshed = FDConvDisplayRows.versionAttachments(
                        of: store.tree, forMessage: messageID, emptyMessage: empty,
                        attachmentData: { [weak self] in self?.attachmentCache[$0] },
                    )
                    onLoaded(Self.editorAttachmentItems(from: refreshed))
                }
            }
        }
        return initial
    }

    private static func editorAttachmentItems(from map: [String: [Attachment]]) -> [String: [AttachmentsBar.Item]] {
        var result: [String: [AttachmentsBar.Item]] = [:]
        for (versionId, list) in map {
            let items = list.compactMap { UUID(uuidString: $0.id) != nil ? $0.editorAttachment : nil }
            if !items.isEmpty { result[versionId] = items }
        }
        return result
    }

    private func newRow(_ role: Row.Role, id: String = FDConvStore.newId()) -> Row {
        FDConvDisplayRows.makeRow(id: id, conversationId: conversationId, role: role, creation: Date())
    }

    static func onMain(_ work: @escaping () -> Void) {
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }

    // MARK: Rows Other Features Add

    /// `appendNewMessage` on this path: a row in memory. A hint or system row is written to the file at once (inside a
    /// send, under the send's last record); a user or assistant row when `save()` is called, as today's callers do once
    /// they have filled it in.
    func appendRow(role: Row.Role, _ block: Storage.MessageMakeInitDataBlock?) -> Row {
        let row = newRow(role)
        block?(row)
        row.update(\.role, to: role)
        guard openError == nil else {
            Logger.app.errorFile("[KWWK] a \(role.rawValue) row was not kept: the conversation's file cannot be opened")
            return row
        }
        let fillsLater = (role == .user || role == .assistant) && !Self.hasContent(row, files: [])
        Self.onMain { [self] in
            // A row being filled in is done once another row follows it.
            writeFilledRows()
            tail.append(row)
            switch role {
            case .hint, .system:
                write(row, files: [])
            case .user, .assistant:
                pending[row.objectId] = Pending(fillsLater: fillsLater)
            default:
                Logger.app.errorFile("[KWWK] a \(role.rawValue) row is not kept in the conversation file")
            }
            show(sent: role == .user ? row : nil)
        }
        return row
    }

    /// `addAttachments` on this path: the files of a row not in the file yet, written with it.
    func addAttachments(_ objects: [RichEditorView.Object.Attachment], to row: Row) {
        Self.onMain { [self] in
            if pending[row.objectId] != nil {
                pending[row.objectId]?.files += objects
                tailAttachments[row.objectId, default: []] += displayAttachments(objects, rowId: row.objectId, creation: row.creation)
                show()
                return
            }
            if row.role == .toolHint, tail.contains(where: { $0.objectId == row.objectId }) {
                tailAttachments[row.objectId, default: []] += displayAttachments(objects, rowId: row.objectId, creation: row.creation)
                show()
                return
            }
            Logger.app.errorFile("[KWWK] attachments for row \(row.objectId), which is in the file already, are not kept")
        }
    }

    /// `updateAttachments` on this path: replaces the files of a row not in the file yet that have the same ids.
    func updateAttachments(_ objects: [RichEditorView.Object.Attachment], for row: Row) {
        Self.onMain { [self] in
            guard var entry = pending[row.objectId] else { return }
            for object in objects {
                if let index = entry.files.firstIndex(where: { $0.id == object.id }) { entry.files[index] = object }
            }
            pending[row.objectId] = entry
            tailAttachments[row.objectId] = displayAttachments(entry.files, rowId: row.objectId, creation: row.creation)
            show()
        }
    }

    /// `save()` on this path: writes the rows other features added that are not in the file yet, in order, except a row
    /// being filled in (see `Pending.fillsLater`).
    func save() {
        Self.onMain { [self] in
            for row in tail {
                guard let entry = pending[row.objectId], !entry.fillsLater, Self.hasContent(row, files: entry.files) else { continue }
                pending[row.objectId] = nil
                write(row, files: entry.files)
            }
        }
    }

    /// A row made empty and filled in is done (compressing a conversation, at the end of the summary): written whole, or
    /// left out when nothing was filled in.
    func finishFilling(_ row: Row) {
        Self.onMain { [self] in
            writeFilledRows(only: row.objectId)
            show()
        }
    }

    private func writeFilledRows(only id: Row.ID? = nil) {
        for row in tail {
            guard let entry = pending[row.objectId], entry.fillsLater, id == nil || id == row.objectId else { continue }
            pending[row.objectId] = nil
            if Self.hasContent(row, files: entry.files) { write(row, files: entry.files) } else { tail.removeAll { $0 === row } }
        }
    }

    private static func hasContent(_ row: Row, files: [RichEditorView.Object.Attachment]) -> Bool {
        !row.document.isEmpty || !row.reasoningContent.isEmpty || !files.isEmpty
    }

    // MARK: Actions

    /// Delete (review: Ato 5184, 5219): the record erased in place, with the hints and steps shown right before it as
    /// today deletes the supplement rows before a message (`deleteSupplementMessage`); its files go with it. A reply that
    /// called tools keeps its calls, so their results stay answered, unless its version goes with it (`FDConvStore`'s
    /// `erase(deleting:)`). Deleting one of several replies to a message opens the reply that remains; the message itself
    /// when none does. The conversation ends at the leaf below the deepest record of the branch shown before the delete
    /// that still shows (`FDConvStore`'s `deepestShown`, then `leafId(below:)`), so deleting a later reply never changes a
    /// turn above (review of commit 15, Medium A).
    func delete(_ messageIdentifier: Row.ID) {
        clearRedo()
        if dropUnwritten(messageIdentifier) { return show() }
        guard store.tree.entry(id: messageIdentifier) != nil else { return Logger.app.errorFile("[KWWK] delete: no record \(messageIdentifier)") }
        var ids: Set<String> = [messageIdentifier]
        let allRows = baseRows + tail
        if let index = allRows.firstIndex(where: { $0.objectId == messageIdentifier }) {
            for row in allRows[..<index].reversed() {
                guard row.role.isSupplementKind else { break }
                if store.tree.entry(id: row.objectId) != nil { ids.insert(row.objectId) }
            }
        }
        // A version deleted among several goes with the system record its turn wrote, the selects that opened it, the
        // edits of it (every one below it: review of commit 8, S1; of commit 9, H-1), and, once it has no reply row left
        // in its turn, the rest of it (the PM's rule, review of commit 12): the hints (a stop: review of commit 10, L-1),
        // the prompt cache's hint and its tool steps (review of commit 11, M-1), and the calls of the reply deleted when
        // it said something before them (M-b), so no call is left unanswered. The turn opens on a remaining version (the
        // newest with a reply row when the branch it would open shows only tool steps or hints: review of commit 13, L-2;
        // of commit 14, Medium 1; the one shown before when it still is one: of commit 15, Low B), with the switcher when
        // two or more remain, and the next message goes below it; the messages above show the edits they showed (Medium
        // 2). A reply deleted below a version picked in a turn above leaves that version open (commit 15, Medium A). A
        // hint of a retry with no reply row, deleted (or taken as a row right before the message deleted), takes the rest
        // of the retry the same way when that then shows nothing: a reply with only an unanswered call, and the system
        // record above it (PM msgs 5466, 5468 and 5480).
        do {
            let left = try store.erase(deleting: ids, fileSteps: fileSteps(deletedWith: [messageIdentifier]))
            ids.formUnion(left)
        } catch {
            Logger.app.errorFile("[KWWK] cannot erase \(messageIdentifier): \(error.logCode)")
        }
        Logger.app.infoFile("[KWWK] erased \(ids.count) records in \(conversationId)")
        rebuild()
    }

    /// Delete and after (Ato 5291, 5314): today's delete of the record (with the hints right before it), then the record
    /// and everything below it on every branch erased (`eraseSubtree`, the conversation's title and meta kept), with the
    /// system record a retry wrote for it (review of commit 10, H-A) and the rest of a retried reply's version: its prompt
    /// cache hint and its tool steps (review of commit 11, M-1). Nothing above the turn of the record goes: on a message
    /// of the user, the turn above keeps its tool rows and its version (review of commit 12, M-a), but for a retry there
    /// that showed only hints right before the message, which then shows nothing and goes, as when its hint is deleted
    /// (review of commit 17, msg 5468: the hints are erased in the same write), and the messages above
    /// keep the edits they showed, even those made while the record's turn showed, which hang below it (review of commit
    /// 13, M-1). The active branch then ends at the record before it, on through the replies left there (the newest
    /// version with a reply row when the branch it would open shows only tool steps or hints: L-2; review of commit 14,
    /// Low 1). For the message Redo (Edit) took back to the composer (`noteResending`) nothing is erased: the rows from it
    /// are left out until the edited message is sent beside it.
    func deleteCurrentAndAfter(_ messageIdentifier: Row.ID) {
        if resending == messageIdentifier, store.tree.entry(id: messageIdentifier) != nil {
            shownUpTo = (messageIdentifier, false)
            return show()
        }
        clearRedo()
        if let index = tail.firstIndex(where: { $0.objectId == messageIdentifier }), store.tree.entry(id: messageIdentifier) == nil {
            for row in tail[index...] where pending[row.objectId] != nil || store.tree.entry(id: row.objectId) == nil {
                pending[row.objectId] = nil
                tailAttachments[row.objectId] = nil
                session?.stopThinking(for: row.objectId)
            }
            tail.removeSubrange(index...)
            return show()
        }
        guard store.tree.entry(id: messageIdentifier) != nil else { return Logger.app.errorFile("[KWWK] delete and after: no record \(messageIdentifier)") }
        var before: Set<String> = []
        let allRows = baseRows + tail
        if let index = allRows.firstIndex(where: { $0.objectId == messageIdentifier }) {
            for row in allRows[..<index].reversed() {
                guard row.role.isSupplementKind else { break }
                if store.tree.entry(id: row.objectId) != nil { before.insert(row.objectId) }
            }
        }
        do {
            // One write: the hints go by the same rules as the record (review of commit 17, msg 5468).
            let after = allRows.drop { $0.objectId != messageIdentifier }.map(\.objectId)
            try store.eraseSubtree(from: messageIdentifier, with: before, fileSteps: fileSteps(deletedWith: Set(after)))
        } catch {
            Logger.app.errorFile("[KWWK] cannot erase from \(messageIdentifier): \(error.logCode)")
        }
        // Rows not written yet that followed it go with it.
        for row in tail where pending[row.objectId] != nil { pending[row.objectId] = nil }
        Logger.app.infoFile("[KWWK] erased from \(messageIdentifier) in \(conversationId)")
        rebuild()
    }

    /// What goes with the messages in `deleted` besides them: the files the model wrote for the user in their turn, with the
    /// calls that made them, when the turn's last answer is among them, since their cards show below that one. In a turn
    /// stopped or failed before any answer the user's message takes them: a card has no Delete of its own. An error row
    /// takes none: it can be left below another turn, whose files are not its own.
    private func fileSteps(deletedWith deleted: Set<Row.ID>) -> FDConvStore.FileSteps {
        let rows = baseRows + tail
        guard let first = rows.firstIndex(where: { deleted.contains($0.objectId) }) else { return .init() }
        let start = rows[...first].lastIndex { $0.role == .user } ?? rows.startIndex
        let turn = rows[start...].prefix { $0 === rows[start] || $0.role != .user }
        let owner: Row? = if let answer = turn.last(where: { isAnswer($0) }) {
            deleted.contains(answer.objectId) ? answer : nil
        } else if rows[start].role == .user, deleted.contains(rows[start].objectId) {
            // By a result: from the user's message the turn would be looked for above it.
            turn.last { $0.role == .toolHint && store.tree.entry(id: $0.objectId) != nil }
        } else {
            nil
        }
        guard let owner, store.tree.entry(id: owner.objectId) != nil else { return .init() }
        return store.fileSteps(inTurnOf: owner.objectId)
    }

    /// Whether the row shows as an answer, which has a Delete: not an error, nor thinking alone, which folds into the steps.
    private func isAnswer(_ row: Row) -> Bool {
        guard row.role == .assistant, ReplyErrorDocument.description(in: row.document) == nil else { return false }
        if row.reasoningContent.isEmpty || session?.attachments(for: row.objectId).isEmpty == false { return true }
        let text = row.document.trimmingCharacters(in: .whitespacesAndNewlines)
        return !text.isEmpty && session?.documentIsPlaceholder(row) != true && !MessageListView.emptyReplyPlaceholders.contains(text)
    }

    /// `discard` on this path: as today, the row goes at once, with nothing else; a row already written is erased.
    func discard(_ messageIdentifier: Row.ID) {
        session?.stopThinking(for: messageIdentifier)
        if dropUnwritten(messageIdentifier) { return show() }
        guard store.tree.entry(id: messageIdentifier) != nil else { return }
        do { try store.erase([messageIdentifier]) } catch {
            Logger.app.errorFile("[KWWK] cannot erase \(messageIdentifier): \(error.logCode)")
        }
        rebuild()
    }

    /// Edit (text or thinking) without sending again: a `context_edit` record (mapping v2 section 6); the view and the
    /// model see the edited message on this branch and on branches started below it. Empty text becomes "Empty message."
    /// only when the message carries no attachments; messages with attachments allow empty text. A row not written yet
    /// is edited in place, as today.
    func edit(_ messageIdentifier: Row.ID, text: String? = nil, thinking: String? = nil) {
        let hasAttachments = !(session?.attachments(for: messageIdentifier).isEmpty ?? true)
        let text = text.map { $0.isEmpty && !hasAttachments ? String(localized: "Empty message.") : $0 }
        if store.tree.entry(id: messageIdentifier) == nil, let row = tail.first(where: { $0.objectId == messageIdentifier }) {
            if let text { row.update(\.document, to: text) }
            if let thinking { row.update(\.reasoningContent, to: thinking) }
            return notify()
        }
        clearRedo()
        do { try store.editMessage(messageIdentifier, text: text, thinking: thinking) } catch {
            Logger.app.errorFile("[KWWK] cannot edit \(messageIdentifier): \(error.logCode)")
        }
        rebuild()
    }

    /// The previous versions button's choice: the branch that ends at `leafId` (`FDConvDisplayRows.branchVersions`)
    /// opened with a select record. It stays open when the conversation is opened again.
    func selectBranch(_ leafId: String) {
        clearRedo()
        guard store.tree.entry(id: leafId) != nil else { return Logger.app.errorFile("[KWWK] no branch ends at \(leafId)") }
        do { try store.select(leaf: leafId) } catch {
            Logger.app.errorFile("[KWWK] cannot open the branch at \(leafId): \(error.logCode)")
        }
        rebuild()
    }

    /// Redo (Edit) of a user message: the next send writes the edited message beside it, as a new branch.
    func noteResending(_ messageIdentifier: Row.ID) {
        clearRedo()
        guard let entry = store.tree.entry(id: messageIdentifier), case .message(.user) = entry.body else { return }
        resending = messageIdentifier
    }

    /// Retry: a new reply to the closest message the user wrote at or before `messageIdentifier`, on a new branch below
    /// it; nothing new is written for the message, and the reply it had stays on its branch. The message goes out as it
    /// was sent (its text, files and time); the tools and the system prompt are those of now, as today's retry takes the
    /// composer's settings at the time of the retry (`retry(byClearAfter:)`), so a retry after the tools were switched
    /// writes a system record on its branch.
    func retry(from messageIdentifier: Row.ID, modelID: ModelManager.ModelIdentifier?, object: RichEditorView.Object) {
        if treeWhileWaiting != nil {
            return actionsAfterOpening.append { [weak self] in self?.retry(from: messageIdentifier, modelID: modelID, object: object) }
        }
        clearRedo()
        let shown = session?.nearestUserMessage(beforeOrEqual: messageIdentifier)?.objectId
        guard let modelID, let user = userMessage(atOrBefore: messageIdentifier) ?? shown.flatMap({ store.tree.entry(id: $0) != nil ? $0 : nil }) else {
            return Logger.app.errorFile("[KWWK] retry: no model, or no message of the user at or before \(messageIdentifier)")
        }
        send(modelID: modelID, object: object, retrying: user) {}
    }

    /// The last user message (not a holder of a tool's files) on the active branch: today's `isLastUserMessage`.
    private var activeLastUserMessage: String? {
        store.tree.activePath.last.flatMap { userMessage(atOrBefore: $0.id) }
    }

    /// The closest user message (not a holder of a tool's files) at or before the record on the active branch.
    func userMessage(atOrBefore messageIdentifier: Row.ID) -> String? {
        let path = store.tree.activePath
        guard let index = path.firstIndex(where: { $0.id == messageIdentifier }) else { return nil }
        return path[...index].last { entry in
            guard !entry.isErased, case let .message(.user(user)) = entry.body else { return false }
            return user.fd?.attachmentHolder != true
        }?.id
    }

    private func clearRedo() {
        resending = nil
        if shownUpTo != nil, turn == nil { shownUpTo = nil }
    }

    /// Drops a row that is not in the file (one other features added, not saved yet, or a row only shown); true when it
    /// was one.
    private func dropUnwritten(_ messageIdentifier: Row.ID) -> Bool {
        guard store.tree.entry(id: messageIdentifier) == nil, let row = tail.first(where: { $0.objectId == messageIdentifier }) else { return false }
        pending[messageIdentifier] = nil
        tailAttachments[messageIdentifier] = nil
        tail.removeAll { $0 === row }
        return true
    }

    /// Closes the conversation's file (the conversation is being deleted): a send still ending writes nothing more, and
    /// puts nothing back in the composer. `keepingDraft`: the data area is switched, and the conversation stays. What waits
    /// for a reply to stop goes back to the composer at once then: that reply may run on for long.
    func close(keepingDraft: Bool = false) {
        closedState.withLock { $0 = true }
        isDeleted = true
        leavesDraft = keepingDraft
        if keepingDraft { waitingMessages.forEach(ConversationManager.shared.putBackUnwrittenMessage) }
        waitingMessages = []
        stopWaitingForDownload()
        if isOpening {
            isOpening = false
            afterOpening = []
            treeWhileWaiting = nil
            actionsAfterOpening = []
            resumeOpenWaiters()
        }
        store.ownFilePresenter = nil
        stopWatching()
        store.close()
        ConversationManager.shared.files.clearLocalInfoPending(conversationId)
        Logger.app.infoFile("[KWWK] closed the file of conversation \(SyncLog.id(conversationId))")
    }

    /// Removes a conversation's package (deleting the conversation), coordinated and off the main thread
    /// (`DataAreaFiles.remove`). Tests stand in for it to check the order of a delete.
    static var removePackage: (URL) throws -> Void = { try DataAreaFiles.remove($0) }

    /// The list of the conversations being deleted (`FDConvStore.pendingDeletions`), in the root.
    static func pendingDeletionsURL(root: URL) -> URL { FDConvStore.pendingDeletionsURL(root: root) }

    /// At launch with the switch on: removes the packages of the conversations deleted on purpose that a delete could not
    /// remove (the app killed between marking the row and removing the file, or a file that could not be removed; review
    /// item 5 of commit 7), and of those whose rows the database removed for good (review of commit 9, M-1).
    ///
    /// A package on the list of deletions (`FDConvStore.pendingDeletions`) goes when its row is marked deleted, or when
    /// the entry says the row was (`PendingDeletion.marked`: a delete here once the mark went through, a delete from
    /// another device, which arrives as the row's removal (`Storage.handleRemoteDeleted`), Erase All Data, rows purged)
    /// and the row is not active. A package not on the list goes when its row is marked deleted (a delete here, or Erase
    /// All Data here, whose file is still there). A package whose conversation has no row and no such entry stays (review
    /// of commit 8, H2): a sign-out or an account switch empties the synced tables, a database restored may lack some,
    /// and the messages since 6.0 are in the file alone.
    ///
    /// An entry comes off the list only once its package is gone (review of commit 9, L-b), or when it names no package
    /// of that conversation, or when it says the row was deleted and the row is active (the conversation came back:
    /// restored, or made again with its id; its package stays). An entry written before the mark, with its row active or
    /// gone, stays with its package: a delete may be marking the row right now, or one stopped before the mark, and
    /// nothing says the conversation was deleted, even once a sign-out took the row. Nothing is removed when the database
    /// cannot be read, nor a package whose header names another conversation, nor one marked deleted whose header cannot
    /// be read. The packages are listed before the database is read: a conversation is made before its package, so one
    /// made meanwhile is never taken for deleted. Returns the packages removed.
    ///
    /// The conversations of a data area (step 3) go by their deletion markers instead (`ConversationDeletion.cleanUp`):
    /// the rows decide nothing there, except for an entry step 2 listed before its row was marked.
    @discardableResult
    static func removeDeletedPackages(storage: (any LegacyDatabaseReading)? = nil) -> [URL] {
        let resolvedStorage: any LegacyDatabaseReading = storage ?? legacyDB
        let manager = FileManager.default
        let root: URL
        do { root = try packageRoot() } catch {
            Logger.app.errorFile("[KWWK] no clean-up of conversation files: \(error.logCode)")
            return []
        }
        if DataAreaRegistry.area(containing: root) != nil {
            return ConversationDeletion.cleanUp(root: root, rows: { try resolvedStorage.conversationIdentifiersByRemoval() }).removed
        }
        let packages = FDConvStore.packages(root: root)
        let list = pendingDeletionsURL(root: root)
        let pending = FDConvStore.pendingDeletions(in: list)
        let active: Set<String>
        let markedRemoved: Set<String>
        do {
            let rows = try resolvedStorage.conversationIdentifiersByRemoval()
            active = Set(rows.active.map { $0.lowercased() })
            markedRemoved = Set(rows.removed.map { $0.lowercased() })
        } catch {
            Logger.app.errorFile("[KWWK] no clean-up of conversation files: \(error.logCode)")
            return []
        }
        var removed: [URL] = []
        /// Removes a package; true when it is gone.
        func remove(_ package: URL, of id: String) -> Bool {
            guard manager.fileExists(atPath: package.path) else { return true }
            do {
                try DataAreaFiles.remove(package)
                removed.append(package)
                return true
            } catch {
                Logger.app.errorFile("[KWWK] cannot remove the file of deleted conversation \(SyncLog.id(id)): \(error.logCode)")
                return false
            }
        }
        for entry in pending {
            let id = entry.conversationId
            let package = root.appendingPathComponent(entry.package, isDirectory: true).standardizedFileURL
            let done: Bool
            if package.pathExtension != ConversationFileFormat.packageExtension || FDConvStore.relativePath(ofPackage: package, root: root) != entry.package {
                Logger.app.errorFile("[KWWK] the file listed for deleted conversation \(SyncLog.id(id)) is not a conversation file, it stays")
                done = true
            } else if !manager.fileExists(atPath: package.path) {
                done = true
            } else if FDConvStore.conversationId(ofPackage: package).map({ $0 != id }) == true {
                Logger.app.errorFile("[KWWK] the file listed for deleted conversation \(SyncLog.id(id)) is not its, it stays")
                done = true
            } else if active.contains(id) {
                if entry.marked {
                    Logger.app.infoFile("[KWWK] conversation \(SyncLog.id(id)) is back since its delete, its file stays")
                } else {
                    Logger.app.infoFile("[KWWK] conversation \(SyncLog.id(id)) is not marked deleted (yet), its file stays listed")
                }
                done = entry.marked
            } else if markedRemoved.contains(id) || entry.marked {
                done = remove(package, of: id)
            } else {
                Logger.app.infoFile("[KWWK] conversation \(SyncLog.id(id)) has no row and was not marked deleted, its file stays listed")
                done = false
            }
            guard done else { continue }
            do { try FDConvStore.removePendingDeletion(entry, in: list) } catch {
                Logger.app.errorFile("[KWWK] cannot take conversation \(SyncLog.id(id)) off the list of deletions: \(error.logCode)")
            }
        }
        for package in packages where manager.fileExists(atPath: package.path) {
            guard let id = FDConvStore.conversationId(ofPackage: package), markedRemoved.contains(id), !active.contains(id) else { continue }
            _ = remove(package, of: id)
        }
        if !removed.isEmpty { Logger.app.infoFile("[KWWK] removed \(removed.count) files of deleted conversations") }
        return removed
    }

    /// Whether a conversation shows a message of the user or a reply, read without opening a session (the conversation
    /// list's menu), and without the main thread waiting for its file (step 3, commit 3.5): what its session's rows said
    /// last, or its file said when it was read; nil when that is not known (no file, or not read yet). Not known, its file
    /// is read on its queue, so the next menu knows.
    static func showsMessages(conversationId: Conversation.ID, creation: Date) -> Bool? {
        let id = conversationId.lowercased()
        if let known = shownMessages.withLock({ $0[id] }) { return known }
        DataAreaQueue.conversation(id).enqueue {
            guard let root = try? packageRoot() else { return }
            let indexedPath = ConversationManager.shared.packageRelativePath(for: id)
            let package = FDConvStore.locatePackage(conversationId: id, creation: creation, indexedPath: indexedPath, root: root)
            guard FDConvStore.packageStatus(of: package) == .downloaded,
                  let data = try? DataAreaFiles.read(ConversationPackage.jsonlURL(package: package))
            else { return }
            let shows = showsMessages(in: ConversationTree(data: data), conversationId: conversationId)
            shownMessages.withLock { $0[id] = $0[id] ?? shows }
        }
        return nil
    }

    /// Whether the rows of `tree` show a message of the user or a reply.
    private static func showsMessages(in tree: ConversationTree, conversationId: Conversation.ID) -> Bool {
        FDConvDisplayRows.rows(of: tree, conversationId: conversationId, attachmentData: { _ in nil }).messages.contains { $0.role == .user || $0.role == .assistant }
    }

    /// What the conversations shown last showed (`showsMessages`), by id lowercased.
    private static let shownMessages = OSAllocatedUnfairLock<[String: Bool]>(initialState: [:])

    /// A row other features added, as its record: under the send's last record during a send, otherwise under the active
    /// leaf. While the package is being opened, once it is (a row dropped meanwhile is not written).
    private func write(_ row: Row, files: [RichEditorView.Object.Attachment]) {
        guard !isOpening else {
            afterOpening.append(.writeRow(row, files))
            return
        }
        let needsConversationFileWrite = row.role == .user && files.contains(where: \.hasReadableFullTextOriginal)
        if pendingAsyncRowWrites != nil || needsConversationFileWrite {
            let previous = pendingAsyncRowWrites?.task
            let writeID = UUID()
            inFlightAsyncRowIDs.insert(row.objectId)
            let task = Task { @MainActor [weak self] in
                await previous?.value
                await self?.writeRowWithConversationFiles(row, files: files)
                if let self, pendingAsyncRowWrites?.id == writeID {
                    pendingAsyncRowWrites = nil
                }
            }
            pendingAsyncRowWrites = (writeID, task)
            return
        }
        appendRowRecord(row, files: files)
    }

    @MainActor
    private func writeRowWithConversationFiles(_ row: Row, files: [RichEditorView.Object.Attachment]) async {
        defer { inFlightAsyncRowIDs.remove(row.objectId) }
        if isOpening { await waitUntilOpen() }
        guard !isDeleted, !store.isClosed else { return }
        guard row.role == .user, !files.isEmpty else {
            appendRowRecord(row, files: files)
            inFlightAsyncRowIDs.remove(row.objectId)
            rebuild()
            return
        }
        let prepared = (try? await storeLargeTextConversationFiles(in: files, throwsOnError: false))
            ?? (attachments: files, wroteConversationFile: false, stagedFileNames: [])
        appendRowRecord(row, files: prepared.attachments)
        if prepared.wroteConversationFile { notifyConversationFilesChanged() }
        LargeTextAttachmentStaging.removeIfUnreferenced(prepared.stagedFileNames)
        inFlightAsyncRowIDs.remove(row.objectId)
        rebuild()
    }

    private func appendRowRecord(_ row: Row, files: [RichEditorView.Object.Attachment]) {
        let ms = Self.now()
        let body: ConversationEntryBody
        switch row.role {
        case .hint:
            body = .custom(customType: ConversationFileFormat.CustomType.hint, data: .object(["text": .string(row.document)]))
        case .system:
            body = .message(.system(PISystemMessage(content: .text(row.document), timestamp: ms)))
        case .user:
            let blocks = files.compactMap(attachmentBlock) + [.text(PITextContent(text: row.document))]
            body = .message(.user(PIUserMessage(content: .blocks(blocks), timestamp: ms)))
        case .assistant:
            var content: [PIContentBlock] = []
            if !row.reasoningContent.isEmpty { content.append(.thinking(PIThinkingContent(thinking: row.reasoningContent))) }
            if !row.document.isEmpty { content.append(.text(PITextContent(text: row.document))) }
            content += files.compactMap(attachmentBlock)
            let error = ReplyErrorDocument.description(in: row.document)
            body = .message(.assistant(PIAssistantMessage(
                content: content, api: "", provider: "", model: "", stopReason: error == nil ? "stop" : "error", errorMessage: error, timestamp: ms,
            )))
        default:
            return
        }
        append(FDConvStore.Record(id: row.objectId, parentId: nextParent, body: body), in: turn)
    }

    @MainActor
    private func storeLargeTextConversationFiles(
        in attachments: [RichEditorView.Object.Attachment],
        throwsOnError: Bool,
    ) async throws -> (attachments: [RichEditorView.Object.Attachment], wroteConversationFile: Bool, stagedFileNames: [String]) {
        if attachments.contains(where: \.hasReadableFullTextOriginal) {
            await FilesRequestRunner.shared.drainPendingRequests(waitingAtMost: 2)
        }
        var updatedAttachments: [RichEditorView.Object.Attachment] = []
        updatedAttachments.reserveCapacity(attachments.count)
        var wroteConversationFile = false
        var stagedFileNames: [String] = []
        for attachment in attachments {
            var updated = attachment
            if updated.type == .text, updated.isTruncated {
                if let stagedName = updated.stagedFileName, !stagedName.isEmpty {
                    stagedFileNames.append(stagedName)
                    if let stagedURL = LargeTextAttachmentStaging.existingFileURL(for: stagedName) {
                        let preferred = LargeTextAttachmentProcessor.preferredConversationFileName(for: updated)
                        do {
                            let storedName = try await store.storeConversationFileWaitingForFile(from: stagedURL, preferredName: preferred)
                            updated.conversationFile = storedName
                            updated.stagedFileName = nil
                            wroteConversationFile = true
                        } catch {
                            if throwsOnError { throw error }
                            Logger.app.errorFile("[KWWK] cannot store large text attachment into files/: \(error.logCode)")
                            updated.conversationFile = nil
                            updated.stagedFileName = nil
                        }
                    } else if let existing = updated.conversationFile, !existing.isEmpty {
                        let packageURL = store.packageURL
                        let resolution = await Task.detached(priority: .userInitiated) {
                            let status = Self.inspectConversationFile(package: packageURL, relativePath: existing)
                            if case let .notDownloaded(evictedURL) = status {
                                Self.triggerConversationFileDownload(for: evictedURL)
                            }
                            return status
                        }.value
                        updated.stagedFileName = nil
                        if case .missing = resolution { updated.conversationFile = nil }
                    } else {
                        updated.stagedFileName = nil
                        updated.conversationFile = nil
                    }
                } else if let existing = updated.conversationFile, !existing.isEmpty {
                    let packageURL = store.packageURL
                    let resolution = await Task.detached(priority: .userInitiated) {
                        let status = Self.inspectConversationFile(package: packageURL, relativePath: existing)
                        if case let .notDownloaded(evictedURL) = status {
                            Self.triggerConversationFileDownload(for: evictedURL)
                        }
                        return status
                    }.value
                    if case .missing = resolution {
                        updated.conversationFile = nil
                    }
                }
            }
            updatedAttachments.append(updated)
        }
        return (updatedAttachments, wroteConversationFile, stagedFileNames)
    }

    // MARK: Writing

    private var nextParent: String? { turn.map(\.parentId) ?? store.activeLeafId }

    /// Appends a record of a send (`turn`) under the send's last record (and makes it the last), keeping the select rule
    /// for the end of the send; outside a send (nil) under the given parent with the rule applied.
    @discardableResult
    private func append(_ record: FDConvStore.Record, in turn: Turn?) -> Bool {
        // Closed: the conversation is being deleted (a send still ending writes nothing into it), or its file cannot be
        // opened.
        guard !store.isClosed else { return false }
        do {
            try appendOrThrow(record, in: turn)
            return true
        } catch {
            Logger.app.errorFile("[KWWK] cannot write record \(record.id) of conversation \(conversationId): \(error.logCode)")
            return false
        }
    }

    private func appendOrThrow(_ record: FDConvStore.Record, in turn: Turn?) throws {
        try store.append(record, keepingLastLineOnActiveBranch: turn == nil)
        turn?.parentId = record.id
        turn?.written.append(record.id)
    }

    private static func now() -> Int64 { ConversationTimestamp.milliseconds(of: Date()) }

    /// An editor attachment as the user record's block, its bytes in the package, as the converter writes a row's. Nil
    /// (logged) when the bytes cannot be stored.
    private func attachmentBlock(_ attachment: RichEditorView.Object.Attachment) -> PIContentBlock? {
        do {
            return try storedAttachmentBlock(attachment)
        } catch {
            Logger.app.errorFile("[KWWK] cannot store an attachment: \(error.logCode)")
            return nil
        }
    }

    /// The block of an attachment whose files are stored now: handed to the conversation's queue from here (the main
    /// thread goes on, `FDConvStore.handsFileWorkOver`), before the record that names them.
    private func storedAttachmentBlock(_ attachment: RichEditorView.Object.Attachment) throws -> PIContentBlock {
        for file in Self.files(of: attachment) {
            try store.storeAttachment(file.data, type: file.type)
            cache(file.data, type: file.type)
        }
        return Self.block(of: attachment)
    }

    /// `storedAttachmentBlock` for the user's message (step 3, commit 3.5): the files are written while the send awaits
    /// them, so one that cannot be stored stops the send before its record is written, as before.
    private func storedAttachmentBlockWaitingForFile(_ attachment: RichEditorView.Object.Attachment) async throws -> PIContentBlock {
        for file in Self.files(of: attachment) {
            _ = try await store.storeAttachmentWaitingForFile(file.data, type: file.type)
            cache(file.data, type: file.type)
        }
        return Self.block(of: attachment)
    }

    /// Stores a file a tool wrote for the user while the tool waits, so that the model is not told it is in the chat when it
    /// could not be stored. The call's result, written later, names it (`endToolResult`) and finds it stored.
    @MainActor
    private func storeWrittenFile(_ file: ModelToolOutput.TextFile) async throws {
        for attachment in ConversationSession.fileAttachments([file]) { _ = try await storedAttachmentBlockWaitingForFile(attachment) }
    }

    /// The bytes just stored, in the cache the rows read: they show without being read back.
    private func cache(_ data: Data, type: ConversationAttachmentFile.FileType) {
        guard !data.isEmpty else { return }
        attachmentCache[ConversationAttachmentFile.fileName(for: data, type: type)] = data
    }

    /// The files of an attachment that go into the package, with their types, in the order they are stored: its preview,
    /// then its bytes (the image, the audio, the document's text).
    private static func files(of attachment: RichEditorView.Object.Attachment) -> [(data: Data, type: ConversationAttachmentFile.FileType)] {
        let preview = (attachment.previewImage, ConversationAttachmentFile.detectType(attachment.previewImage))
        switch attachment.type {
        case .image: return [preview, (attachment.imageRepresentation, ConversationAttachmentFile.detectType(attachment.imageRepresentation))]
        case .audio: return [preview, (attachment.imageRepresentation, ConversationAttachmentFile.detectType(attachment.imageRepresentation, preferAudio: true))]
        case .text: return [preview, (Data(attachment.textRepresentation.utf8), ConversationAttachmentFile.text)]
        }
    }

    /// The name a file gets in the package (`FDConvStore.storeAttachment`): none for empty bytes.
    private static func fileName(_ data: Data, _ type: ConversationAttachmentFile.FileType) -> String? {
        data.isEmpty ? nil : ConversationAttachmentFile.fileName(for: data, type: type)
    }

    /// An attachment as the user record's block, naming its files in the package, as the converter writes a row's.
    private static func block(of attachment: RichEditorView.Object.Attachment) -> PIContentBlock {
        let preview = fileName(attachment.previewImage, ConversationAttachmentFile.detectType(attachment.previewImage))
        let suffix = attachment.storageSuffix.nilIfEmpty
        let description = attachment.textRepresentation.nilIfEmpty
        let id = attachment.id.uuidString
        switch attachment.type {
        case .image:
            let type = ConversationAttachmentFile.detectType(attachment.imageRepresentation)
            let fd = BlockFD(
                file: fileName(attachment.imageRepresentation, type), preview: preview, name: attachment.name,
                bytes: Int64(attachment.imageRepresentation.count), description: description, id: id, storageSuffix: suffix,
            )
            return .image(PIImageContent(data: "", mimeType: type.mimeType, fd: fd))
        case .audio:
            let type = ConversationAttachmentFile.detectType(attachment.imageRepresentation, preferAudio: true)
            let fd = BlockFD(
                kind: "audio", file: fileName(attachment.imageRepresentation, type), preview: preview, name: attachment.name,
                bytes: Int64(attachment.imageRepresentation.count), description: description, id: id, storageSuffix: suffix,
            )
            return .text(PITextContent(text: "", fd: fd))
        case .text:
            let textBytes = Data(attachment.textRepresentation.utf8)
            let fd = BlockFD(
                kind: "document", file: fileName(textBytes, ConversationAttachmentFile.text),
                preview: preview, name: attachment.name,
                bytes: attachment.isTruncated ? (attachment.originalByteCount ?? Int64(textBytes.count)) : nil,
                id: id, storageSuffix: suffix,
                conversationFile: attachment.conversationFile,
                truncated: attachment.isTruncated ? true : nil,
                totalLines: attachment.isTruncated ? attachment.totalLines : nil,
                totalCharacters: attachment.isTruncated ? attachment.totalCharacters : nil,
            )
            return .text(PITextContent(text: "", fd: fd))
        }
    }

    /// Editor attachments as the rows the view shows, as `addAttachments` makes them today.
    private func displayAttachments(_ objects: [RichEditorView.Object.Attachment], rowId: String, creation: Date) -> [Attachment] {
        objects.map { object in
            FDConvDisplayRows.makeAttachment(
                id: object.id.uuidString, messageId: rowId, type: object.type.rawValue, name: object.name, previewImageData: object.previewImage,
                imageRepresentation: object.imageRepresentation, representedDocument: object.textRepresentation, storageSuffix: object.storageSuffix,
                creation: creation,
                conversationFile: object.conversationFile, isTruncated: object.isTruncated,
                totalLines: object.totalLines, totalCharacters: object.totalCharacters, originalByteCount: object.originalByteCount,
            )
        }
    }

    // MARK: Sending

    /// `doInfere` on this path: stops a send in progress, then sends `object` to `modelID` in the session's task
    /// (`currentTask`, which Stop and the background expiry cancel; cancelling it aborts the agent). Sends never overlap:
    /// the new send's task is the session's `currentTask` at once (so Stop, and a send right after it, see it before it
    /// starts), it stops the send before it and starts when that one has ended, as a send that came after the earlier
    /// one had started always did. With `retrying`, the send is a new reply to that user message (Retry, see `retry`); otherwise
    /// it writes `object` as a new message, beside the one Redo (Edit) took back when there is one (`noteResending`).
    ///
    /// While the package is being opened (step 3, commit 3.5) the send waits for it in its task, without the main thread
    /// waiting; when the session went on today's path meanwhile (no file could be made), the send goes there.
    ///
    /// `message`: kept already (`keepUntilWritten`), by a send that waited for a switch of the data area.
    func send(
        modelID: ModelManager.ModelIdentifier, object: RichEditorView.Object, message: UUID? = nil, retrying: String? = nil, completion: @escaping () -> Void,
    ) {
        assert(Thread.isMainThread)
        guard let session else { return }
        if DataAreaSwitchCoordinator.shared.isHoldingChats, !waitsForSwitch {
            // This session is closed by the switch: the send goes to the one after it.
            let resending = resending, message = message ?? keepUntilWritten(object, retrying: retrying)
            return DataAreaSwitchCoordinator.shared.whenChatsGoOn { [self] in
                sendAfterSwitch(modelID: modelID, object: object, message: message, retrying: retrying, resending: resending, completion: completion)
            }
        }
        if let openError { return refuseSend(openError, object: object, message: message, retrying: retrying, completion: completion) }
        session.resendsLastMessageOnNextSend = false
        let previous = session.currentTask
        previous?.cancel()
        let sendId = UUID()
        latestSendId = sendId
        let message = message ?? keepUntilWritten(object, retrying: retrying)
        if let message { waitingMessages.append(message) }
        session.currentTask = Task { @MainActor [weak self, weak session] in
            defer {
                if self?.leavesDraft == true { ConversationManager.shared.putBackUnwrittenMessage(message) }
                ConversationManager.shared.forgetUnwrittenMessage(message)
            }
            if let previous {
                Logger.app.infoFile("[KWWK] a send in \(SyncLog.id(session?.id ?? "-")) waits for the one before it to stop")
                await previous.value
            }
            guard let self, let session else { return }
            if isOpening {
                Logger.app.infoFile("[KWWK] a send in \(SyncLog.id(conversationId)) waits for its file to open")
                await waitUntilOpen()
            }
            waitingMessages.removeAll { $0 == message }
            var backgroundTask: UIBackgroundTaskIdentifier = .invalid
            if Task.isCancelled || isDeleted {
                // Stopped (or followed by another send, or conversation deleted) before it started: nothing was written
                // or sent; the message goes back to the composer, as one that could not be written does.
                Logger.app.infoFile("[KWWK] a send in \(SyncLog.id(conversationId)) was stopped before it started; nothing was written")
                if retrying == nil, !isDeleted { restoreComposer(with: object, message: message) }
            } else if session.engine !== self {
                // No file could be made: the session went on today's path, and so does the send.
                if latestSendId == sendId {
                    latestSendId = nil
                    session.currentTask = nil
                }
                return session.doInfere(modelID: modelID, inputObject: object, completion: completion)
            } else if let openError {
                if latestSendId == sendId { endQueue(session) }
                return refuseSend(openError, object: object, message: message, retrying: retrying, completion: completion)
            } else {
                Logger.app.infoFile("[KWWK] send in \(conversationId) to \(modelID)")
                backgroundTask = UIApplication.shared.beginBackgroundTask { [weak session] in
                    Logger.app.errorFile("background task expired for conversation: \(session?.id.description ?? "unknown")")
                    session?.currentTask?.cancel()
                    UIApplication.shared.endBackgroundTask(backgroundTask)
                    backgroundTask = .invalid
                }
                ConversationSessionManager.shared.markSessionExecuting(conversationId)
                session.showActivity()
                notify()
                await perform(modelID: modelID, object: object, message: message, retrying: retrying)
            }
            // Only the last of the queue ends the session's task: a send followed by another, or by an action, leaves the
            // state to it, so Stop and "in progress" do not flicker in between (review item 10 of commit 7).
            if latestSendId == sendId { endQueue(session) }
            completion()
            if backgroundTask != .invalid {
                UIApplication.shared.endBackgroundTask(backgroundTask)
                backgroundTask = .invalid
            }
        }
    }

    /// A message leaves its draft only once it is in the file. A retry sends nothing from the composer.
    private func keepUntilWritten(_ object: RichEditorView.Object, retrying: String?) -> UUID? {
        retrying == nil ? ConversationManager.shared.keepUntilWritten(object, to: conversationId) : nil
    }

    private func sendAfterSwitch(
        modelID: ModelManager.ModelIdentifier, object: RichEditorView.Object, message: UUID?, retrying: String?, resending: String?,
        completion: @escaping () -> Void,
    ) {
        let manager = ConversationManager.shared
        guard manager.conversationExists(conversationId), let engine = ConversationSessionManager.shared.session(for: conversationId).engine else {
            Logger.app.infoFile("[KWWK] conversation \(conversationId) is not in the data area switched to; the message is not sent")
            manager.putBackUnwrittenMessage(message)
            return completion()
        }
        engine.resending = resending
        engine.send(modelID: modelID, object: object, message: message, retrying: retrying, completion: completion)
    }

    /// A send the conversation's file cannot take (it cannot be opened, or is not downloaded yet): refused, the message
    /// back in the composer.
    private func refuseSend(_ openError: Error, object: RichEditorView.Object, message: UUID?, retrying: String?, completion: @escaping () -> Void) {
        Logger.app.errorFile("[KWWK] refused a send in \(SyncLog.id(conversationId)), its file cannot be opened")
        Indicator.present(title: "Unable to Send", message: "This conversation's file cannot be opened: \(String(describing: openError))", preset: .error)
        if retrying == nil { restoreComposer(with: object, message: message) }
        completion()
    }

    /// Actions on what was written (delete, delete and after, edit, rewrite, the switcher, Redo (Edit)) go in the same
    /// queue as sends (review item 4 of commit 7): the send in progress is stopped, the action runs once it has ended and
    /// before any send that comes after it, which waits for the action. With nothing running it runs at once.
    func afterStopping(_ action: @escaping () -> Void) {
        assert(Thread.isMainThread)
        if treeWhileWaiting != nil { return actionsAfterOpening.append(action) }
        guard let session, let previous = session.currentTask else { return action() }
        previous.cancel()
        let id = UUID()
        latestSendId = id
        Logger.app.infoFile("[KWWK] an action in \(SyncLog.id(conversationId)) waits for the send before it to stop")
        session.currentTask = Task { @MainActor [weak self, weak session] in
            await previous.value
            action()
            guard let self, let session, latestSendId == id else { return }
            endQueue(session)
        }
    }

    /// The last task of the queue ended: the session is idle.
    @MainActor
    private func endQueue(_ session: ConversationSession) {
        session.currentTask = nil
        latestSendId = nil
        ConversationSessionManager.shared.markSessionCompleted(conversationId)
        ConversationSessionManager.shared.resolvePendingRefresh(for: conversationId)
    }

    /// The rewrite of a message (the message menu's Rewrite): written as an edit once the send in progress has stopped,
    /// so it never goes on the branch of a send still running (review item 3 of commit 7).
    func applyRewrite(_ messageIdentifier: Row.ID, text: String) {
        afterStopping { [self] in edit(messageIdentifier, text: text) }
    }

    @MainActor
    private func perform(modelID: ModelManager.ModelIdentifier, object: RichEditorView.Object, message: UUID?, retrying: String?) async {
        await waitForPendingRowWrites()
        guard let session else { return }
        let turn = Turn(modelID: modelID)
        turn.unwrittenMessage = message
        turn.parentId = store.activeLeafId
        turn.retrying = retrying
        let tree = store.tree
        let lastMessage = activeLastUserMessage
        if let retrying, tree.entry(id: retrying) != nil {
            // Retry: the new reply goes on a new branch below the message (Ato 5291); what follows the message on the
            // branch shown now is left out until the turn ends.
            turn.parentId = carryEdits(toBranchAt: retrying, turn: turn)
            turn.resendsLastMessage = retrying == lastMessage
            shownUpTo = (retrying, true)
        } else if let resent = resending.flatMap({ tree.entry(id: $0) }), tree.activePath.contains(where: { $0.id == resent.id }) {
            // Redo (Edit): the edited message goes beside the one taken back, as a new branch.
            turn.parentId = carryEdits(toBranchAt: resent.parentId, turn: turn)
            turn.resent = resent.id
            turn.resendsLastMessage = resent.id == lastMessage
            shownUpTo = (resent.id, false)
        }
        resending = nil
        self.turn = turn
        show()
        var ran = false
        var unsaved: UnsavedMessage?
        do {
            ran = try await run(turn, object: object, session: session)
        } catch is InferenceUserCancellationError {
            turn.cancelled = true
        } catch is CancellationError {
            turn.cancelled = true
        } catch let error as UnsavedMessage {
            Logger.app.errorFile("[KWWK] the message was not sent, it could not be written: \(error.underlying.logCode)")
            unsaved = error
        } catch {
            Logger.app.errorFile("[KWWK] send failed: \(error.logCode)")
            turn.failed = true
            // What arrived of the reply first, then the error, as for an error the model sends (`endReply`).
            if let live = turn.live {
                interrupt(live, turn: turn)
                turn.live = nil
            }
            let rawDescription = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? String(localized: "Unknown Error")
            let description = KWWKContextPolicy.isRemoteContextOverflow(error: error)
                ? KWWKContextPolicy.formattedOverflowError(rawDetail: rawDescription)
                : rawDescription
            writeError(description, code: SubscriptionRequestFailure.code(of: error), turn: turn, reply: nil)
        }
        if let live = turn.live {
            // The run ended without the reply's end (it should not): what arrived is kept.
            interrupt(live, turn: turn)
            turn.live = nil
        }
        if let summary = turn.summary, KWWKToolBridge.reachedRoundLimit(summary) { appendHint(KWWKToolBridge.roundLimitHint) }
        if turn.reachedLengthLimit, !turn.cancelled, !turn.failed { appendHint(String(localized: "The reply reached the length limit and stopped here.")) }
        if turn.cancelled, turn.retrying != nil, !turn.wroteReply(in: store.tree), !turn.wroteImages {
            // A retry stopped before any of its reply arrived: undone (what it wrote is erased), so the reply it was for
            // stays shown, as nothing replaced it.
            if !turn.written.isEmpty, !store.isClosed {
                do { try store.erase(Set(turn.written)) } catch {
                    Logger.app.errorFile("[KWWK] cannot undo the stopped retry: \(error.logCode)")
                }
            }
        } else if turn.cancelled {
            appendHint(InferenceUserCancellationError().localizedDescription)
        }
        if !store.isClosed {
            do { try store.keepLastLineOnActiveBranch() } catch {
                Logger.app.errorFile("[KWWK] cannot keep the last line on the active branch: \(error.logCode)")
            }
        }
        turn.ended = true
        removeReplyDraft()
        if self.turn === turn { self.turn = nil }
        shownUpTo = nil
        if unsaved != nil, let resent = turn.resent {
            // The edited message could not be written: back in the composer, still to go beside the one taken back.
            resending = resent
            shownUpTo = (resent, false)
        }
        session.stopThinkingForAll()
        rebuild()
        if !isDeleted, let unsaved {
            showUnsaved(unsaved, object: object, message: message)
        } else if !isDeleted, isPackageMissing, turn.written.isEmpty, retrying == nil {
            restoreComposer(with: object, message: message)
        }
        Logger.app.infoFile("[KWWK] send done in \(conversationId)\(turn.cancelled ? " (stopped)" : "")\(turn.failed ? " (failed)" : "")")
        if ran, !turn.cancelled, !turn.failed, !Task.isCancelled, session.shouldAutoRename { await session.updateTitleAndIcon() }
        session.endActivity()
        // Once the last writes of the run are done.
        let id = conversationId, mark = turn.written.isEmpty || isDeleted ? nil : store.logMark()
        DataAreaQueue.conversation(conversationId).enqueue { [weak self] in
            if let mark { SyncLog.info("wrote \(id) \(mark())") }
            DispatchQueue.main.async { self?.runEnded() }
        }
    }

    /// The index takes what the run wrote last, and the look left out while it ran is taken.
    private func runEnded() {
        ConversationManager.shared.files.activeReconciler?.refreshWaitingOwnWrites()
        if owesLook, turn == nil { rowDidChange(isOwnWrite: false) }
    }

    /// The list took a change of this conversation's file (main thread): it may be another device's. Not what this app
    /// writes while a reply runs, which would read the whole file at every step.
    func rowDidChange(isOwnWrite: Bool) {
        owesLook = isOwnWrite && turn.map { !$0.ended } ?? false
        if !owesLook { watcher?.check() }
    }

    private func appendHint(_ text: String) {
        _ = session?.appendNewMessage(role: .hint) { $0.update(\.document, to: text) }
    }

    /// The latest context edits of what a new branch below `parentId` keeps (`FDConvStore.carryEdits`), written under it;
    /// the record the branch goes on under.
    private func carryEdits(toBranchAt parentId: String?, turn: Turn) -> String? {
        do {
            let parent = try store.carryEdits(toBranchAt: parentId)
            var id = parent
            while let current = id, current != parentId, let entry = store.tree.entry(id: current) {
                turn.written.append(current)
                id = entry.parentId
            }
            return parent
        } catch {
            Logger.app.errorFile("[KWWK] cannot carry the edits to the new branch: \(error.logCode)")
            return parentId
        }
    }

    /// The user's message or one of its files could not be written (the disk is full, say): nothing was sent.
    struct UnsavedMessage: LocalizedError {
        let underlying: Error
        var errorDescription: String? { underlying.localizedDescription }
    }

    /// A message that could not be written, as today shows a send that failed: a red error row (in memory only: the file
    /// cannot take it), and the message back in the composer (`restoreComposer`).
    private func showUnsaved(_ error: UnsavedMessage, object: RichEditorView.Object, message: UUID?) {
        // The whole conversation says why already.
        guard openError == nil else { return restoreComposer(with: object, message: message) }
        let row = newRow(.assistant)
        row.update(\.document, to: ReplyErrorDocument.document(for: error.localizedDescription))
        tail.append(row)
        show()
        restoreComposer(with: object, message: message)
    }

    /// Puts a message that was not sent back in the composer when it is empty (it was cleared as the message went) or
    /// still holds this message, through the composer's own restore (`RefreshRichEditor`, as Shortcuts fill it). A new
    /// message there stays, also one of attachments alone.
    ///
    /// One that was not sent because the data area was switched goes in front of a new message.
    private func restoreComposer(with object: RichEditorView.Object, message: UUID?) {
        if ConversationManager.shared.metDataAreaSwitch(message) { return ConversationManager.shared.putBackUnwrittenMessage(message) }
        let id = conversationId
        DispatchQueue.main.async { [weak self] in
            // A deleted conversation (its file closed, its row gone) gets nothing back (review item 10 of commit 7).
            // One whose file is gone may be off the list too, and was not deleted here: its message is not lost.
            guard let self, !isDeleted, ConversationManager.shared.conversation(identifier: id) != nil || isPackageMissing else {
                return Logger.app.infoFile("[KWWK] the conversation was deleted; the message not sent is not put back")
            }
            let current = ConversationManager.shared.getRichEditorObject(identifier: id) ?? .init()
            let sentAttachments = Set(object.attachments.map(\.id))
            guard current.text.isEmpty || current.text == object.text,
                  current.attachments.allSatisfy({ sentAttachments.contains($0.id) })
            else {
                return Logger.app.infoFile("[KWWK] the composer holds a new message; the one not sent stays out of it")
            }
            ConversationManager.shared.setRichEditorObject(identifier: id, object)
            NotificationCenter.default.post(name: NSNotification.Name("RefreshRichEditor"), object: id)
        }
    }

    private func checkCancelled() throws {
        if Task.isCancelled { throw InferenceUserCancellationError() }
    }

    /// The send itself; true when the agent ran.
    @MainActor
    private func run(_ turn: Turn, object: RichEditorView.Object, session: ConversationSession) async throws -> Bool {
        let modelID = turn.modelID
        let manager = ModelManager.shared
        let capabilities = manager.modelCapabilities(identifier: modelID)
        let modelWillExecuteTools = capabilities.contains(.tool) && {
            if case let .bool(value) = object.options[.tools] { value } else { false }
        }()
        let placement = ConversationSystemPromptBuilder.contextPlacement(for: modelID)
        let dependencies = ConversationSystemPromptBuilder.Dependencies.live()

        try checkCancelled()
        session.showActivity()
        let attachments: [RichEditorView.Object.Attachment]
        let sentTimestamp: String
        if let retrying = turn.retrying {
            // Retry: the message is in the file already; the request is the one it was sent with, its time included.
            let message = store.tree.entry(id: retrying).flatMap { entry -> PIUserMessage? in
                if case let .message(.user(user)) = entry.body { user } else { nil }
            }
            sentTimestamp = message?.fd?.promptTimestamp ?? ""
            attachments = session.attachments(for: retrying).compactMap(\.editorAttachment)
        } else {
            sentTimestamp = Date().promptDateTime()
            attachments = object.attachments.map(ConversationSession.withSendableImage)
            try await writeUserMessage(object.text, attachments: attachments, timestamp: sentTimestamp, placement: placement, dependencies: dependencies, turn: turn)
            session.applyFallbackTitleIfNeeded()
        }

        try checkCancelled()
        await session.noteImagesRequiringVisualInput(attachments, modelCapabilities: capabilities)
        if !attachments.isEmpty { session.showActivity(String(localized: "Processing Attachments")) }
        try await session.prepareMCPServersBeforeRun(checkingCancellation: { [self] in try checkCancelled() })

        guard let model = KWWKModelRegistry.model(for: modelID) else { throw NSError.localized(String(localized: "Model not found.")) }
        try manager.ensureCloudModelSecretAvailable(for: modelID)

        let toolSet: ModelToolSet = modelWillExecuteTools ? await ModelToolsManager.shared.makeToolSet() : .empty
        let bridge = KWWKToolBridge(
            toolSet: toolSet, context: ModelToolContext(session: session, row: nil, storeFile: { [weak self] in try await self?.storeWrittenFile($0) }),
            capabilities: capabilities, gate: session.toolApprovalGate,
            progress: { [weak session] in session?.showActivity($0) },
        )
        turn.bridge = bridge
        var sections: [String: String] = [:]
        if let runtime = dependencies.runtimeSystemInfoProvider?(manager.modelName(identifier: modelID)), runtime.nilIfEmpty != nil {
            sections[KWWKProjectionBridge.SystemSection.runtimeInfo] = runtime
        }
        if modelWillExecuteTools { sections[KWWKProjectionBridge.SystemSection.toolGuidance] = ConversationSystemPromptBuilder.toolGuidance }
        if placement == .systemMessages, let stamp = sentTimestamp.nilIfEmpty.flatMap({ dependencies.messageTimestampProvider?($0).nilIfEmpty }) {
            sections[KWWKProjectionBridge.SystemSection.timestamp] = stamp
        }
        let tools = KWWKToolConversion.tools(from: bridge.definitions ?? [])
        writeSystemRecordIfChanged(sections: sections, tools: tools, turn: turn)
        try checkCancelled()

        let projection = KWWKProjectionBridge(
            target: model, capabilities: capabilities, placement: placement, includeDynamicSystemInfo: manager.includeDynamicSystemInfo,
            tools: bridge.definitions, attachmentData: { [store] in store.attachmentData($0) }, modelID: modelID,
        )
        // The branch the send goes on: what it wrote, and above it (a retry's or a message written again's new branch is
        // not the one shown until its reply is written).
        let tree = store.tree
        let leaf = turn.parentId
        let initialOutput = await Task.detached { await projection.convert(tree, leafId: leaf) }.value
        let cloudModels = manager.cloudModel(identifier: modelID).map { [$0] } ?? []
        let registry = await KWWKModelRegistry.registry(
            cloudModels: cloudModels, tools: bridge.definitions, client: httpClient, manager: manager, sessionID: conversationId,
        )
        let compactor = makeContextCompactor(
            model: model, modelID: modelID, capabilities: capabilities, placement: placement,
            tools: bridge.definitions ?? [], registry: registry, projection: projection,
            initialOutput: initialOutput, turn: turn, session: session,
        )
        let output = try await compactor.prepareBeforeFirstRequest(initialOutput: initialOutput)
        var options = KWWKModelFactory.agentOptions(
            model: model, capabilities: capabilities, registry: registry, systemPrompt: output.systemPrompt, messages: output.messages, tools: [],
            keepsSealedReasoning: SubscriptionModels.isSubscriptionModel(modelID),
        )
        bridge.install(into: &options)
        installContextCompactor(
            compactor, into: &options, modelID: modelID, capabilities: capabilities,
            turnUserMessages: KWWKPromptCache.turnUserMessages(output.messages, historyCount: output.historyCount),
            tools: bridge.definitions, turn: turn,
        )
        let agent = Agent(options: options)
        let unsubscribe = agent.subscribe { [weak self] event, _ in await self?.receive(event, turn: turn) }
        defer { unsubscribe() }
        try checkCancelled()
        session.showActivity()
        try await withTaskCancellationHandler {
            try await Self.runAgent(agent)
        } onCancel: {
            agent.abort()
        }
        return true
    }

    @MainActor
    private func makeContextCompactor(
        model: KWWKAI.Model,
        modelID: ModelManager.ModelIdentifier,
        capabilities: Set<ModelCapabilities>,
        placement: ConversationSystemPromptBuilder.ContextPlacement,
        tools: [ChatRequestBody.Tool],
        registry: APIRegistry,
        projection: KWWKProjectionBridge,
        initialOutput: KWWKProjectionBridge.Output,
        turn: Turn,
        session: ConversationSession,
    ) -> KWWKContextCompactor {
        let manager = ModelManager.shared
        let contextLimit = manager.modelContextLength(identifier: modelID)
        // Inherit the live agent's reasoning setting (`AgentInitialState(thinkingLevel: .off)` -> `nil`).
        let summaryReasoning: ReasoningLevel? = nil
        let compactionStreamFn = KWWKModelFactory.streamFn(registry: registry)
        return KWWKContextCompactor(
            model: model,
            modelID: modelID,
            contextLimit: contextLimit,
            capabilities: capabilities,
            placement: placement,
            tools: tools,
            summaryReasoning: summaryReasoning,
            compactionStreamFn: compactionStreamFn,
            initialOutput: initialOutput,
            setCompactingActivity: { [weak session, weak turn] isCompacting in
                guard let session, let turn, !turn.ended else { return }
                if isCompacting {
                    session.showActivity(KWWKContextPolicy.compactingActivityText)
                } else {
                    session.showActivity()
                }
            },
            currentProjection: { [weak self, weak turn] in
                let (tree, leaf): (ConversationTree, String?) = await MainActor.run {
                    guard let self, let turn else {
                        return (ConversationTree(contents: ConversationFileContents(header: nil, lines: [])), nil)
                    }
                    return (self.store.tree, turn.parentId)
                }
                return await Task.detached {
                    let path = tree.path(to: leaf)
                    let rawProjection = tree.projection(leafId: leaf)
                    let output = await projection.convert(rawProjection)
                    return KWWKContextCompactor.ProjectionSnapshot(output: output, path: path, rawProjection: rawProjection)
                }.value
            },
            persistCompaction: { [weak self, weak turn] baseRecord in
                guard !Task.isCancelled, let self, let turn, !turn.ended, !store.isClosed else {
                    throw InferenceUserCancellationError()
                }
                let record = FDConvStore.Record(id: baseRecord.id, parentId: turn.parentId, body: baseRecord.body)
                try await store.appendWaitingForFile([record], keepingLastLineOnActiveBranch: false)
                turn.parentId = record.id
                turn.written.append(record.id)
                turn.suppressNextCacheResetHint = true
                let row = newRow(.compaction, id: record.id)
                row.update(\.document, to: KWWKContextPolicy.compactedHintText)
                tail.append(row)
                show()
            },
        )
    }

    /// Installs Node 2 auto-compaction, 100% hard overflow guard, and cloud prompt-cache tracking onto `AgentOptions`.
    @MainActor
    private func installContextCompactor(
        _ compactor: KWWKContextCompactor,
        into options: inout AgentOptions,
        modelID: ModelManager.ModelIdentifier,
        capabilities: Set<ModelCapabilities>,
        turnUserMessages: Int,
        tools: [ChatRequestBody.Tool]?,
        turn: Turn,
    ) {
        let manager = ModelManager.shared
        let preservesReasoning = capabilities.contains(.preservedThinking)
        // Today's `prepareRequestForSending`: only the requests of a cloud model are compared.
        let cacheModel = manager.cloudModel(identifier: modelID) == nil ? nil : manager.promptCacheModelKey(for: modelID)
        let resendsLastMessage = turn.resendsLastMessage
        options.transformContext = { messages, cancellation in
            await compactor.transformContext(messages, cancellation: cancellation)
        }
        guard let stream = options.streamFn else { return }
        let noteRequest: @MainActor (PromptCacheSnapshot?, Bool) -> Void = { [weak self, weak turn] snapshot, resending in
            guard let turn, !turn.ended else { return }
            self?.noteRequest(snapshot, resendingTurn: resending, turn: turn)
        }
        options.streamFn = { model, context, streamOptions in
            let request = compactor.takeRequest()
            if request.cancelled {
                return Self.abortedStream(for: model)
            }
            if request.overflow {
                return Self.failedStream(for: model, failure: KWWKContextPolicy.overflowProviderFailure)
            }
            let snapshot = cacheModel.map { key in
                KWWKPromptCache.snapshot(
                    context, turnUserMessages: turnUserMessages, model: key, tools: tools, preservesReasoning: preservesReasoning,
                )
            }
            await noteRequest(snapshot, resendsLastMessage && !request.followsToolCalls)
            return try await stream(model, context, streamOptions)
        }
    }

    private static func abortedStream(for model: KWWKAI.Model) -> AssistantMessageStream {
        let (stream, continuation) = AssistantMessageStream.makeStream()
        let aborted = KWWKAI.AssistantMessage(
            content: [], api: model.api, provider: model.provider, model: model.id,
            stopReason: .aborted, errorMessage: InferenceUserCancellationError().errorDescription,
            timestamp: Timestamp.now(),
        )
        continuation.push(.error(reason: .aborted, error: aborted))
        continuation.end(aborted)
        return stream
    }

    private static func failedStream(for model: KWWKAI.Model, failure: ProviderFailure) -> AssistantMessageStream {
        let (stream, continuation) = AssistantMessageStream.makeStream()
        let failed = KWWKAI.AssistantMessage(
            content: [], api: model.api, provider: model.provider, model: model.id,
            stopReason: .error, errorMessage: failure.message, failure: failure,
            timestamp: Timestamp.now(),
        )
        continuation.push(.error(reason: .error, error: failed))
        continuation.end(failed)
        return stream
    }

    /// Cloud prompt-cache reset hint before a request: suppressed once immediately after auto-compaction so the new
    /// compacted prefix becomes the clean cache baseline without emitting a redundant reset hint.
    @MainActor
    private func noteRequest(_ snapshot: PromptCacheSnapshot?, resendingTurn: Bool, turn: Turn) {
        guard let session else { return }
        if turn.suppressNextCacheResetHint {
            turn.suppressNextCacheResetHint = false
            if let snapshot { session.lastSentRequest = snapshot }
            return
        }
        var reset: PromptCacheResetReason?
        if let snapshot {
            reset = session.lastSentRequest.flatMap { snapshot.resetReason(since: $0, resendingTurn: resendingTurn) }
            session.lastSentRequest = snapshot
        }
        if let reset {
            Logger.model.infoFile("[KWWK] prompt cache reset for conversation \(conversationId): \(reset)")
            appendHint(reset.hintText)
        }
    }

    /// The user's message: its files in the package, the context block holding the timestamp prefix it is sent with (when
    /// the context goes in the user message), its text, and the timestamp in `fd.promptTimestamp` as today's row keeps it.
    /// Throws `UnsavedMessage`, before the record is written, when a file cannot be stored, and when the record cannot be
    /// written: the send then stops (`showUnsaved`). The files and the record are written on the conversation's queue
    /// while the send awaits them (step 3, commit 3.5): the main thread is free meanwhile. A stop meanwhile takes effect
    /// after the record is written: the composer is empty by now, so the message would be nowhere.
    @MainActor
    private func writeUserMessage(
        _ text: String, attachments: [RichEditorView.Object.Attachment], timestamp: String, placement: ConversationSystemPromptBuilder.ContextPlacement,
        dependencies: ConversationSystemPromptBuilder.Dependencies, turn: Turn,
    ) async throws {
        let prepared: (attachments: [RichEditorView.Object.Attachment], wroteConversationFile: Bool, stagedFileNames: [String])
        var blocks: [PIContentBlock] = []
        do {
            prepared = try await storeLargeTextConversationFiles(in: attachments, throwsOnError: true)
            for attachment in prepared.attachments {
                blocks.append(try await storedAttachmentBlockWaitingForFile(attachment))
            }
        } catch { throw UnsavedMessage(underlying: error) }
        if placement == .finalUserMessage, let stamp = timestamp.nilIfEmpty.flatMap({ dependencies.messageTimestampProvider?($0).nilIfEmpty }) {
            let context = ConversationSystemPromptBuilder.contextSection([stamp])
            blocks.append(.text(PITextContent(text: context, fd: BlockFD(kind: KWWKProjectionBridge.contextBlockKind))))
        }
        blocks.append(.text(PITextContent(text: text)))
        let row = newRow(.user)
        row.update(\.document, to: text)
        session?.recordPromptTimestamp(timestamp, on: row)
        let message = PIUserMessage(content: .blocks(blocks), timestamp: Self.now(), fd: MessageFD(promptTimestamp: timestamp.nilIfEmpty))
        let record = FDConvStore.Record(id: row.objectId, parentId: turn.parentId, body: .message(.user(message)))
        do { try await store.appendWaitingForFile([record], keepingLastLineOnActiveBranch: false) } catch {
            throw UnsavedMessage(underlying: error)
        }
        if prepared.wroteConversationFile { notifyConversationFilesChanged() }
        ConversationManager.shared.forgetUnwrittenMessage(turn.unwrittenMessage)
        LargeTextAttachmentStaging.removeIfUnreferenced(prepared.stagedFileNames)
        turn.parentId = record.id
        turn.written.append(record.id)
        tail.append(row)
        if !prepared.attachments.isEmpty { tailAttachments[row.objectId] = displayAttachments(prepared.attachments, rowId: row.objectId, creation: row.creation) }
        show(sent: row)
    }

    /// One system record when the sections or the tools of this request differ from what the file holds on the branch
    /// (mapping v6): the sections that changed (null for one no longer sent) and the tools added and removed.
    private func writeSystemRecordIfChanged(sections: [String: String], tools: [KWWKAI.Tool], turn: Turn) {
        var recorded: [String: String] = [:]
        var declarations: [KWWKAI.Message] = []
        for message in store.tree.projection(leafId: turn.parentId).messages where message["role"]?.stringValue == "system" {
            for (key, value) in message["sections"]?.objectValue ?? [:] {
                if let text = value.stringValue { recorded[key] = text } else if value.isNull { recorded.removeValue(forKey: key) }
            }
            let added = (message["toolsAdded"]?.arrayValue ?? []).compactMap(KWWKToolConversion.tool(fromRecord:))
            let removed = (message["toolsRemoved"]?.arrayValue ?? []).compactMap { $0.stringValue ?? $0["name"]?.stringValue }
            if !added.isEmpty || !removed.isEmpty { declarations.append(.system(KWWKAI.SystemMessage(toolsAdded: added, toolsRemoved: removed, timestamp: 0))) }
        }
        let toolChanges = TranscriptTools.changes(from: TranscriptTools.currentTools(in: declarations), to: tools)
        var changed: [String: ConversationJSON] = [:]
        for key in Set(recorded.keys).union(sections.keys) where recorded[key] != sections[key] {
            changed[key] = sections[key].map(ConversationJSON.string) ?? .null
        }
        guard !changed.isEmpty || !toolChanges.isEmpty else { return }
        let system = PISystemMessage(
            content: .text(""), sections: changed.isEmpty ? nil : changed,
            toolsAdded: toolChanges.toolsAdded.isEmpty ? nil : toolChanges.toolsAdded.map(KWWKToolConversion.record(of:)),
            toolsRemoved: toolChanges.toolsRemoved.isEmpty ? nil : toolChanges.toolsRemoved.map(ConversationJSON.string),
            timestamp: Self.now(),
        )
        append(FDConvStore.Record(parentId: turn.parentId, body: .message(.system(system))), in: turn)
    }

    // MARK: Events

    /// An event of the agent run for `turn` (the turn the run was started for, never whatever send is current).
    @MainActor
    private func receive(_ event: AgentEvent, turn: Turn) {
        guard !turn.ended, let session else { return }
        switch event {
        case .turnStart:
            session.showActivity()
        case let .messageStart(.assistant(message)):
            startReply(message, turn: turn)
        case let .messageUpdate(message, _):
            if turn.live == nil { startReply(message, turn: turn) }
            if let live = turn.live {
                live.partial = message
                showReceived(live, turn: turn)
            }
        case let .messageEnd(message):
            switch message {
            case let .assistant(reply): endReply(reply, turn: turn)
            case let .toolResult(result): endToolResult(result, turn: turn)
            case let .system(system): endToolDeclaration(system, turn: turn)
            case .user: break
            }
        case .streamRewind:
            guard let live = turn.live else { return }
            // kwwk retries the request: the half received is dropped from the screen and never written. The reply goes on
            // in the same row when kwwk asks again (`startReply`), and a record written for it as the app went to the
            // background stays with it, to be replaced in place when the reply ends (or erased, see `interrupt`).
            session.stopThinking(for: live.row.objectId)
            dropGeneratedImages(live)
            live.row.update(\.document, to: "")
            live.row.update(\.reasoningContent, to: "")
            live.row.update(\.thinkingDuration, to: 0)
            live.partial = nil
            live.nextShow?.cancel()
            live.nextShow = nil
            live.shownAt = nil
            live.shownParts = 0
            live.shownCount = 0
            live.draftWrittenAt = nil
            removeReplyDraft()
            show()
        case let .toolExecutionStart(id, name, args):
            startTool(id: id, name: name, args: args, turn: turn)
        case let .toolExecutionEnd(id, _, _, _):
            guard let row = turn.toolRows[id], let outcome = turn.bridge?.outcome(for: id) else { return }
            var status = row.toolStatus
            status.state = outcome.state
            status.message = outcome.message
            row.update(\.toolStatus, to: status)
            notify()
        case let .agentEnd(_, summary):
            turn.summary = summary
        default:
            break
        }
    }

    private func startReply(_ message: KWWKAI.AssistantMessage, turn: Turn) {
        if let live = turn.live {
            guard let partial = live.partial, Self.hasReceived(partial) || !live.images.isEmpty else {
                // kwwk asks again after `streamRewind`: the same reply, in the same row, with the record written for it as
                // the app went to the background (`interruptedId`), which its end replaces in place.
                update(live, with: message)
                return
            }
            // A reply that never ended (a run that failed mid-stream): what arrived is kept.
            interrupt(live, turn: turn)
        }
        let row = newRow(.assistant)
        session?.encodeAdditionalInfoAndAttachToMessage(row, dic: [FDConvDisplayRows.Key.modelId: turn.modelID])
        let live = Live(row: row)
        turn.live = live
        tail.append(row)
        show()
        update(live, with: message)
    }

    /// The least time between two updates of a reply being received; nil: by its length (`showInterval(for:)`).
    static var showInterval: TimeInterval?

    /// The longer the reply, the longer the list takes to lay it out again.
    private static func showInterval(for count: Int) -> TimeInterval {
        if let showInterval { return showInterval }
        return count > 5000 ? 0.33 : count > 2000 ? 0.11 : 0.033
    }

    /// Shows what arrived of a reply and keeps it beside the file: at once when it is the first of it or brings a tool call
    /// or an image, otherwise at most once per `showInterval`. The last piece shows then without another one after it.
    private func showReceived(_ live: Live, turn: Turn) {
        guard let message = live.partial else { return }
        let parts = message.content.count { block in
            switch block {
            case .toolCall, .image: true
            default: false
            }
        }
        let isFirst = live.shownCount == 0 && Self.hasReceived(message)
        if let shownAt = live.shownAt, !isFirst, parts == live.shownParts {
            let wait = shownAt + Self.showInterval(for: live.shownCount) - ProcessInfo.processInfo.systemUptime
            if wait > 0 {
                guard live.nextShow == nil else { return }
                let next = DispatchWorkItem { [weak self, weak live, weak turn] in
                    guard let self, let live, let turn, !turn.ended, turn.live === live, !store.isClosed else { return }
                    live.nextShow = nil
                    live.shownAt = nil
                    showReceived(live, turn: turn)
                }
                live.nextShow = next
                DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: next)
                return
            }
        }
        live.nextShow?.cancel()
        live.nextShow = nil
        live.shownAt = ProcessInfo.processInfo.systemUptime
        live.shownParts = parts
        update(live, with: message)
        writeDraft(live, turn: turn)
    }

    private func update(_ live: Live, with message: KWWKAI.AssistantMessage) {
        live.partial = message
        let text = Self.text(of: message.content)
        let thinking = Self.thinking(of: message.content)
        let row = live.row
        if row.document != text { row.update(\.document, to: text) }
        if row.reasoningContent != thinking { row.update(\.reasoningContent, to: thinking) }
        let count = text.count + thinking.count
        let delta = count - live.shownCount
        live.shownCount = count
        if delta > 0 {
            session?.recordVisibleProgress()
            ConversationSessionManager.shared.countIncomingTokensFromAnyThread(delta)
        }
        if message.content.contains(where: { if case .toolCall = $0 { true } else { false } }) { session?.showActivity() }
        if !text.isEmpty || !live.images.isEmpty { session?.stopThinking(for: row.objectId) } else if !thinking.isEmpty { session?.startThinking(for: row.objectId) }
        let images = KWWKGeneratedImages.images(of: message.content)
        for image in images.dropFirst(live.seenImages) {
            showGeneratedImage(image, live: live)
        }
        live.seenImages = max(live.seenImages, images.count)
        notify()
    }

    /// An image the model generated: validated, stored into the package's `attachments/`, and appended live onto the
    /// assistant row itself (never creating a right-side user holder row or placeholder text).
    private func showGeneratedImage(_ image: KWWKAI.ImageContent, live: Live) {
        guard let stored = KWWKGeneratedImages.stored(image) else { return }
        let attachment = KWWKGeneratedImages.attachment(stored, sequence: live.images.count + 1)
        guard let block = attachmentBlock(attachment) else { return }
        live.images.append((attachment, block))
        // Kept beside the file at once (`writeDraft`) so a crash mid-reply preserves generated images.
        live.draftWrittenAt = nil
        tailAttachments[live.row.objectId, default: []] += displayAttachments([attachment], rowId: live.row.objectId, creation: live.row.creation)
        session?.stopThinking(for: live.row.objectId)
        session?.recordVisibleProgress()
        show()
    }

    /// Generated images of a rewound attempt (`streamRewind`): removed from the live assistant row and never written.
    private func dropGeneratedImages(_ live: Live) {
        live.images = []
        live.seenImages = 0
        live.publishedImages = 0
        tailAttachments.removeValue(forKey: live.row.objectId)
    }

    /// A reply ended: written as it is (a reply that finished), as received (stopped or failed), or not at all (nothing
    /// received; kwwk's own round-limit reply).
    private func endReply(_ reply: KWWKAI.AssistantMessage, turn: Turn) {
        // A reply whose images came only at its end gets its row first so they attach directly to it.
        if turn.live == nil, !KWWKGeneratedImages.images(of: reply.content).isEmpty, !KWWKToolBridge.isRoundLimitReply(.assistant(reply)) {
            startReply(reply, turn: turn)
        }
        let live = turn.live
        turn.live = nil
        // Written (or dropped) below: the draft has done its work.
        defer { removeReplyDraft() }
        let earlier = live?.partial
        if let live {
            live.nextShow?.cancel()
            live.nextShow = nil
            update(live, with: reply)
            session?.stopThinking(for: live.row.objectId)
        }
        if KWWKToolBridge.isRoundLimitReply(.assistant(reply)) {
            dropRow(live?.row)
            return
        }
        switch reply.stopReason {
        case .aborted:
            turn.cancelled = true
            if let live { interrupt(live, turn: turn, final: Self.hasReceived(reply) ? reply : earlier) }
        case .error:
            turn.failed = true
            if let live { interrupt(live, turn: turn, final: Self.hasReceived(reply) ? reply : earlier) }
            let rawDescription = (reply.errorMessage ?? "").trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? String(localized: "Unknown Error")
            if ChatServiceBridgeProvider.isPrivateCloudComputeFailureText(reply) {
                appendHint(rawDescription)
            } else {
                let description = KWWKContextPolicy.isRemoteContextOverflow(failure: reply.failure, message: rawDescription)
                    ? KWWKContextPolicy.formattedOverflowError(rawDetail: rawDescription)
                    : rawDescription
                writeError(description, code: reply.failure?.providerCode, turn: turn, reply: reply)
            }
        case .stop, .toolUse, .length:
            let hasCalls = reply.content.contains { if case .toolCall = $0 { true } else { false } }
            let imageBlocks = live?.images.map(\.block) ?? []
            guard Self.hasReceived(reply) || hasCalls || !imageBlocks.isEmpty else {
                if let live { interrupt(live, turn: turn, final: reply) }
                // Today: an empty reply right after tool results ends the turn; any other is an error.
                if !turn.followsToolResults {
                    turn.failed = true
                    writeError(String(localized: "No response from model."), turn: turn, reply: reply)
                }
                return
            }
            let row = live?.row ?? newRow(.assistant)
            if live == nil { tail.append(row) }
            if writeReply(reply, row: row, interruptedId: live?.interruptedId, hasCalls: hasCalls, imageBlocks: imageBlocks, turn: turn), let live {
                publishGeneratedImages(live)
            }
            turn.followsToolResults = false
            turn.reachedLengthLimit = reply.stopReason == .length
        }
        show()
    }

    /// A reply that finished: its thinking, its text with references resolved, its generated image blocks, and its tool
    /// calls. An image-only reply keeps an empty text document (no `"Received an image"` or `"Empty message."`
    /// placeholder). A thinking-only reply with no text and no images gets `"Thinking finished without output any
    /// content."` (as a placeholder when calls follow). Replaces any interrupted record written on backgrounding.
    @discardableResult
    private func writeReply(
        _ reply: KWWKAI.AssistantMessage, row: Row, interruptedId: String?, hasCalls: Bool,
        imageBlocks: [PIContentBlock], turn: Turn,
    ) -> Bool {
        let links = session?.linkedContents.mapValues(\.absoluteString) ?? [:]
        var content: [PIContentBlock] = []
        var callIndex = 0
        let group = hasCalls ? UUID().uuidString : nil
        for block in reply.content {
            switch block {
            case let .thinking(thinking):
                content.append(.thinking(Self.stored(thinking, modelID: turn.modelID)))
            case let .text(text):
                content.append(.text(PITextContent(text: ConversationSession.resolveReferences(in: text.text, with: links), textSignature: text.textSignature)))
            case let .toolCall(call):
                let arguments = call.unparsedArguments ?? KWWKToolBridge.text(of: call.arguments)
                var extraFields: ConversationJSON?
                if let signature = call.thoughtSignature, let parsed = try? ConversationJSON.parse(signature) { extraFields = .object(["extra_content": parsed]) }
                content.append(.toolCall(PIToolCallContent(
                    id: call.id, name: call.name, arguments: KWWKToolConversion.conversationJSON(call.arguments),
                    argumentsError: call.unparsedArguments, fd: BlockFD(argumentsText: arguments, extraFields: extraFields),
                )))
                turn.calls[call.id] = (group, callIndex, arguments)
                callIndex += 1
            case .fallback, .image:
                // Validated generated images are inserted from `imageBlocks` below.
                continue
            }
        }
        if !imageBlocks.isEmpty {
            let insertAt = content.firstIndex { if case .toolCall = $0 { true } else { false } } ?? content.endIndex
            content.insert(contentsOf: imageBlocks, at: insertAt)
        }
        let text = Self.text(of: content)
        let thinking = Self.thinking(of: content)
        var placeholder: String?
        if !thinking.isEmpty, text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, imageBlocks.isEmpty {
            let finished = String(localized: "Thinking finished without output any content.")
            if hasCalls { placeholder = finished } else { content.append(.text(PITextContent(text: finished))) }
        }
        let thinkingMs = row.thinkingDuration > 0 ? Int64((row.thinkingDuration * 1000).rounded()) : nil
        let fd = MessageFD(modelId: turn.modelID, thinkingMs: thinkingMs, placeholder: placeholder, toolCallGroup: group)
        let message = PIAssistantMessage(
            content: content, api: reply.api, provider: reply.provider, model: reply.model, usage: Self.usage(reply.usage),
            stopReason: reply.stopReason.rawValue, timestamp: Self.now(), fd: fd,
        )
        var wrote = false
        if let interruptedId {
            do {
                try store.replaceInterruptedReply(interruptedId, with: message, id: row.objectId)
                turn.parentId = row.objectId
                turn.written.append(row.objectId)
                wrote = true
            } catch {
                Logger.app.errorFile("[KWWK] cannot replace the interrupted reply \(interruptedId): \(error.logCode)")
                wrote = append(FDConvStore.Record(id: row.objectId, parentId: turn.parentId, body: .message(.assistant(message))), in: turn)
            }
        } else {
            wrote = append(FDConvStore.Record(id: row.objectId, parentId: turn.parentId, body: .message(.assistant(message))), in: turn)
        }
        if wrote, !imageBlocks.isEmpty { turn.wroteImages = true }
        // The row as the file shows it: a reply that only called tools shows nothing; image-only stays visible.
        let shownText = Self.text(of: content)
        if let placeholder {
            row.update(\.document, to: placeholder)
            session?.markDocumentAsPlaceholder(row)
        } else if shownText.isEmpty, thinking.isEmpty, imageBlocks.isEmpty {
            dropRow(row)
        } else {
            row.update(\.document, to: shownText)
        }
        if let group { session?.markToolCallGroup(group, on: row) }
        return wrote
    }

    /// The generated images of a reply written into the conversation, each copied once (one way) into Generated Images
    /// (`PublicFolder`: the Files app on iPhone and iPad, iCloud Drive on a Mac). Nothing there is ever read back.
    private func publishGeneratedImages(_ live: Live) {
        guard live.publishedImages < live.images.count else { return }
        for image in live.images.dropFirst(live.publishedImages) {
            PublicFolder.saveGeneratedImage(image.attachment.imageRepresentation)
        }
        live.publishedImages = live.images.count
    }

    /// What arrived of a reply that stopped early, as one record with stop reason "aborted" (its text, thinking, and
    /// generated image blocks exactly as received; calls that had not finished are left out). Replaces any record
    /// written when the app went to the background, so there is one.
    private func interrupt(_ live: Live, turn: Turn, final: KWWKAI.AssistantMessage? = nil) {
        defer { removeReplyDraft() }
        if live.nextShow != nil, let partial = live.partial {
            live.nextShow?.cancel()
            live.nextShow = nil
            update(live, with: partial)
        }
        let imageBlocks = live.images.map(\.block)
        let received = final ?? live.partial
        let hasAny = (received.map(Self.hasReceived) ?? false) || !imageBlocks.isEmpty
        guard let received, hasAny else {
            dropRow(live.row)
            if let stale = live.interruptedId {
                // What was written as the app went to the background was dropped when kwwk asked again (`streamRewind`),
                // and nothing came after: that half is not kept either. The send goes on below the turn's last record.
                do { try store.erase([stale]) } catch {
                    Logger.app.errorFile("[KWWK] cannot erase the reply written before kwwk asked again: \(error.logCode)")
                }
                live.interruptedId = nil
            }
            return
        }
        let message = Self.interrupted(received, modelID: turn.modelID, thinkingDuration: live.row.thinkingDuration, imageBlocks: imageBlocks)
        guard !store.isClosed else { return }
        do {
            if let interruptedId = live.interruptedId {
                try store.replaceInterruptedReply(interruptedId, with: message, id: live.row.objectId)
            } else {
                try store.appendInterruptedReply(message, parentId: turn.parentId, id: live.row.objectId)
            }
            live.interruptedId = nil
            turn.parentId = live.row.objectId
            turn.written.append(live.row.objectId)
            if !imageBlocks.isEmpty { turn.wroteImages = true }
            publishGeneratedImages(live)
        } catch {
            Logger.app.errorFile("[KWWK] cannot write the interrupted reply: \(error.logCode)")
        }
    }

    private func removeReplyDraft() {
        if !leavesDraft { store.removeReplyDraft() }
    }

    /// Before the file is closed for a switch of the data area: what arrived of a reply that did not stop in time, and what
    /// the file did not take before. Throws when it still does not take something the person would miss.
    @MainActor
    func storeBeforeClosing() async throws {
        // What was added while the file opens is written once it is open.
        if !afterOpening.isEmpty, !waitsForSwitch { await waitUntilOpen() }
        if let turn, !turn.ended, let live = turn.live {
            interrupt(live, turn: turn)
            turn.live = nil
            turn.ended = true
        }
        await waitForPendingRowWrites()
        try await store.writeUnwritten()
    }

    /// The app went to the background mid-reply: what arrived so far, written now as one interrupted record (the app may
    /// not come back). Written again in its place if it goes to the background again; replaced when the reply ends.
    ///
    /// The draft names the record first, then the record is written (review of commit 8, L2): a crash in between leaves a
    /// draft that replaces the record before it (`previousInterruptedId`) or, the first time, goes under the turn as the
    /// record would have; a crash after leaves one that replaces the record written. Either way the reply is kept once.
    private func writeReplyReceivedSoFar() {
        guard !store.isClosed, let turn, let live = turn.live, let partial = live.partial else { return }
        // The writes go to the conversation's queue (step 3, commit 3.5): the app runs on in the background until they are
        // in the file.
        defer { keepRunningUntilWritten() }
        let imageBlocks = live.images.map(\.block)
        guard Self.hasReceived(partial) || !imageBlocks.isEmpty else { return }
        let message = Self.interrupted(partial, modelID: turn.modelID, thinkingDuration: live.row.thinkingDuration, imageBlocks: imageBlocks)
        let id = FDConvStore.newId()
        let previous = live.interruptedId
        writeDraft(live, turn: turn, now: true, interruptedId: id, previousInterruptedId: previous)
        if let hook = Self.afterBackgroundDraft { DataAreaQueue.conversation(conversationId).enqueue { hook() } }
        do {
            if let previous {
                try store.replaceInterruptedReply(previous, with: message, id: id)
            } else {
                try store.appendInterruptedReply(message, parentId: turn.parentId, id: id)
            }
            live.interruptedId = id
            turn.written.append(id)
            if !imageBlocks.isEmpty { turn.wroteImages = true }
            publishGeneratedImages(live)
            Logger.app.infoFile("[KWWK] wrote the reply received so far as the app went to the background")
        } catch {
            Logger.app.errorFile("[KWWK] cannot write the reply received so far: \(error.logCode)")
            // The draft goes back to what is in the file.
            writeDraft(live, turn: turn, now: true)
        }
    }

    /// Tests copy the package between the draft and the record `writeReplyReceivedSoFar` writes, as a crash there leaves
    /// it (review of commit 8, L2): on the conversation's queue, where the draft is written by then and the record not yet.
    static var afterBackgroundDraft: (() -> Void)?

    /// Keeps the app running in the background until the file work handed to the conversation's queue so far is done (the
    /// reply received so far, written as the app goes to the background).
    private func keepRunningUntilWritten() {
        let task = BackgroundTask()
        task.id = UIApplication.shared.beginBackgroundTask(withName: "wiki.qaq.flowdown.conversation-file") { task.end() }
        DataAreaQueue.conversation(conversationId).enqueue { DispatchQueue.main.async { task.end() } }
    }

    /// A background task, ended once (main thread).
    private final class BackgroundTask: @unchecked Sendable {
        var id: UIBackgroundTaskIdentifier = .invalid
        func end() {
            guard id != .invalid else { return }
            UIApplication.shared.endBackgroundTask(id)
            id = .invalid
        }
    }

    /// How often at most the reply received so far is kept beside the file while it streams.
    static var draftInterval: TimeInterval = 2

    /// Keeps the reply received so far beside the file (`FDConvStore.ReplyDraft`), at most every `draftInterval` seconds
    /// unless `now`, so a crash mid-reply keeps it: the next open writes it as the record a stopped reply gets (commit 7
    /// retest, A2). Removed once the reply is written (`endReply`, `interrupt`) or dropped (`streamRewind`).
    /// The draft names the reply's interrupted record (`live.interruptedId`), or the one about to be written and the one
    /// it replaces when they are given (`writeReplyReceivedSoFar`).
    private func writeDraft(_ live: Live, turn: Turn, now: Bool = false, interruptedId: String? = nil, previousInterruptedId: String? = nil, launchId: String = FDConvStore.launchId) {
        let imageBlocks = live.images.map(\.block)
        guard !store.isClosed, let partial = live.partial, Self.hasReceived(partial) || !imageBlocks.isEmpty else { return }
        let date = Date()
        if !now, let last = live.draftWrittenAt, date.timeIntervalSince(last) < Self.draftInterval { return }
        live.draftWrittenAt = date
        let message = Self.interrupted(partial, modelID: turn.modelID, thinkingDuration: live.row.thinkingDuration, imageBlocks: imageBlocks)
        do {
            try store.writeReplyDraft(.init(
                parentId: turn.parentId, id: live.row.objectId, interruptedId: interruptedId ?? live.interruptedId,
                previousInterruptedId: interruptedId == nil ? nil : previousInterruptedId, reply: message,
                holders: nil, launchId: launchId,
            ))
        } catch {
            Logger.app.errorFile("[KWWK] cannot keep the reply received so far beside the file: \(error.logCode)")
        }
    }

    /// A reply's thinking as the file keeps it. The sealed reasoning of a subscription's model stays out: it is large, only
    /// the provider can read it, and a later turn does not send it (`KWWKRequestPasses.isSealedReasoning`).
    private static func stored(_ thinking: KWWKAI.ThinkingContent, modelID: ModelManager.ModelIdentifier) -> PIThinkingContent {
        let isLeftOut = SubscriptionModels.isSubscriptionModel(modelID) && KWWKRequestPasses.isSealedReasoning(thinking)
        return PIThinkingContent(thinking: thinking.thinking, thinkingSignature: isLeftOut ? nil : thinking.thinkingSignature, redacted: thinking.redacted)
    }

    private static func interrupted(
        _ reply: KWWKAI.AssistantMessage, modelID: ModelManager.ModelIdentifier,
        thinkingDuration: TimeInterval, imageBlocks: [PIContentBlock] = [],
    ) -> PIAssistantMessage {
        var content: [PIContentBlock] = []
        for block in reply.content {
            switch block {
            case let .thinking(thinking) where !thinking.thinking.isEmpty:
                content.append(.thinking(stored(thinking, modelID: modelID)))
            case let .text(text) where !text.text.isEmpty:
                content.append(.text(PITextContent(text: text.text, textSignature: text.textSignature)))
            default:
                continue
            }
        }
        content += imageBlocks
        let thinkingMs = thinkingDuration > 0 ? Int64((thinkingDuration * 1000).rounded()) : nil
        // Only thinking arrived (no text, no images): the row shows today's text for it (`finalizeInterruptedReasoning`),
        // while the content stays as received.
        let onlyThinking = !thinking(of: content).isEmpty && text(of: content).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && imageBlocks.isEmpty
        let placeholder = onlyThinking ? String(localized: "Thinking finished without output any content.") : nil
        return PIAssistantMessage(
            content: content, api: reply.api, provider: reply.provider, model: reply.model, usage: usage(reply.usage),
            stopReason: FDConvStore.interruptedStopReason, timestamp: now(), fd: MessageFD(modelId: modelID, thinkingMs: thinkingMs, placeholder: placeholder),
        )
    }

    /// Today's error reply (`ReplyErrorDocument`): stop reason "error", the description in `errorMessage`. The code is kept
    /// in `rawStopReason` when it makes a `SubscriptionNotice`; everybody else reads an ordinary error.
    private func writeError(_ description: String, code: String? = nil, turn: Turn, reply: KWWKAI.AssistantMessage?) {
        let document = ReplyErrorDocument.document(for: description)
        let row = newRow(.assistant)
        row.update(\.document, to: document)
        var message = PIAssistantMessage(
            content: [.text(PITextContent(text: document))], api: reply?.api ?? "", provider: reply?.provider ?? "", model: reply?.model ?? "",
            stopReason: "error", errorMessage: description, timestamp: Self.now(), fd: MessageFD(modelId: turn.modelID),
        )
        var info: [String: Any] = [FDConvDisplayRows.Key.modelId: turn.modelID]
        if let code, SubscriptionNotice(code: code, modelID: turn.modelID) != nil {
            message.rawStopReason = code
            info[FDConvDisplayRows.Key.errorCode] = code
        }
        session?.encodeAdditionalInfoAndAttachToMessage(row, dic: info)
        append(FDConvStore.Record(id: row.objectId, parentId: turn.parentId, body: .message(.assistant(message))), in: turn)
        tail.append(row)
        show()
    }

    private func dropRow(_ row: Row?) {
        guard let row else { return }
        session?.stopThinking(for: row.objectId)
        tailAttachments.removeValue(forKey: row.objectId)
        tail.removeAll { $0 === row }
    }

    // MARK: Tools

    private func startTool(id: String, name: String, args: JSONValue, turn: Turn) {
        let interfaceName = turn.bridge?.tool(named: name)?.interfaceName ?? name
        session?.showActivity(String(localized: "Utilizing tool: \(interfaceName)"))
        let row = turn.toolRows[id] ?? newRow(.toolHint)
        if turn.toolRows[id] == nil {
            turn.toolRows[id] = row
            tail.append(row)
        }
        let call = turn.calls[id]
        if let session {
            let request = ToolRequest(id: id, name: name, args: call?.arguments ?? KWWKToolBridge.text(of: args))
            if let group = call?.group {
                session.recordToolCall(request, group: group, index: call?.index ?? 0, on: row)
            } else {
                session.encodeToolRequestAndAttachToToolMessage(request, message: row)
            }
        }
        row.update(\.toolStatus, to: .init(name: interfaceName, state: ToolCallState.running, message: ""))
        show()
        session?.hideActivity()
    }

    /// A call's result, written with its output text and any returned attachments natively inside
    /// `PIToolResultMessage.content` (no fake right-side user holder row). A call kwwk never ran after a stop
    /// (`notRun`) gets no record, as it gets no row today.
    private func endToolResult(_ result: KWWKAI.ToolResultMessage, turn: Turn) {
        let outcome = turn.bridge?.outcome(for: result.toolCallId)
        if outcome?.kind == .notRun {
            dropRow(turn.toolRows.removeValue(forKey: result.toolCallId))
            show()
            return
        }
        if turn.toolRows[result.toolCallId] == nil { startTool(id: result.toolCallId, name: result.toolName, args: .object([:]), turn: turn) }
        guard let row = turn.toolRows[result.toolCallId] else { return }
        let interfaceName = outcome?.interfaceName ?? turn.bridge?.tool(named: result.toolName)?.interfaceName
        let shownName = interfaceName ?? result.toolName
        let modelText = outcome?.modelText ?? Self.text(of: result.content)
        let message = outcome?.message ?? modelText
        let state = outcome?.state ?? (result.isError ? ToolCallState.failed : ToolCallState.succeeded)
        let details: ConversationJSON = .object(["fd": .object(["displayText": .string(message), "state": .int(Int64(state))])])
        let attachmentBlocks = outcome?.attachments.compactMap(attachmentBlock) ?? []
        let content: [PIContentBlock] = [.text(PITextContent(text: modelText))] + attachmentBlocks
        let record = PIToolResultMessage(
            toolCallId: result.toolCallId, toolName: shownName, content: content, details: details,
            isError: outcome?.isError ?? result.isError, timestamp: Self.now(),
        )
        append(FDConvStore.Record(id: row.objectId, parentId: turn.parentId, body: .message(.toolResult(record))), in: turn)
        row.update(\.toolStatus, to: .init(name: shownName, state: state, message: message))
        if modelText != message { session?.recordModelOutput(modelText, on: row) }
        if let outcome, !outcome.attachments.isEmpty {
            tailAttachments[row.objectId] = displayAttachments(outcome.attachments, rowId: row.objectId, creation: row.creation)
        }
        turn.followsToolResults = true
        // The model may give a later call the same id: that one gets a row, and a record, of its own.
        turn.toolRows[result.toolCallId] = nil
        show()
    }

    /// A tool declaration kwwk made itself (the file's tools did not match the request's): kept as a system record.
    private func endToolDeclaration(_ system: KWWKAI.SystemMessage, turn: Turn) {
        let added = (system.toolsAdded ?? []).map(KWWKToolConversion.record(of:))
        let removed = (system.toolsRemoved ?? []).map(ConversationJSON.string)
        guard !added.isEmpty || !removed.isEmpty else { return }
        Logger.app.infoFile("[KWWK] kwwk declared \(added.count) tools added and \(removed.count) removed")
        let record = PISystemMessage(content: .text(""), toolsAdded: added.isEmpty ? nil : added, toolsRemoved: removed.isEmpty ? nil : removed, timestamp: Self.now())
        append(FDConvStore.Record(parentId: turn.parentId, body: .message(.system(record))), in: turn)
    }

    // MARK: Helpers

    private static func hasReceived(_ reply: KWWKAI.AssistantMessage) -> Bool {
        text(of: reply.content).nilIfEmpty != nil || thinking(of: reply.content).nilIfEmpty != nil
    }

    static func text(of content: [KWWKAI.AssistantBlock]) -> String {
        content.compactMap { block -> String? in
            guard case let .text(text) = block else { return nil }
            return text.text
        }.joined()
    }

    static func thinking(of content: [KWWKAI.AssistantBlock]) -> String {
        content.compactMap { block -> String? in
            guard case let .thinking(thinking) = block else { return nil }
            return thinking.thinking
        }.joined()
    }

    static func text(of content: [PIContentBlock]) -> String {
        content.compactMap { block -> String? in
            guard case let .text(text) = block, text.fd?.kind == nil else { return nil }
            return text.text
        }.joined()
    }

    static func thinking(of content: [PIContentBlock]) -> String {
        content.compactMap { block -> String? in
            guard case let .thinking(thinking) = block else { return nil }
            return thinking.thinking
        }.joined()
    }

    static func text(of content: [KWWKAI.ToolResultBlock]) -> String {
        content.compactMap { block -> String? in
            guard case let .text(text) = block else { return nil }
            return text.text
        }.joined(separator: "\n")
    }

    static func usage(_ usage: KWWKAI.Usage) -> PIUsage {
        var result = PIUsage()
        result.input = Int64(usage.input)
        result.output = Int64(usage.output)
        result.cacheRead = Int64(usage.cacheRead)
        result.cacheWrite = Int64(usage.cacheWrite)
        result.totalTokens = Int64(usage.totalTokens)
        if usage.reasoning > 0 { result.reasoning = Int64(usage.reasoning) }
        return result
    }
}

extension ConversationSessionManager {
    /// `countIncomingTokens` from a caller that may not be on the main actor.
    func countIncomingTokensFromAnyThread(_ count: Int) {
        Task { @MainActor in countIncomingTokens(count) }
    }
}
