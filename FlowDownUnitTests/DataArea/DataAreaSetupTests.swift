import Foundation
@preconcurrency @testable import FlowDown
@testable import Storage
import Testing

/// Step 3, commit 2: the data area and the local folders. Which data area a device uses (mapping, question 3) and what it
/// keeps in `Local/state.json`; `format.json` and a newer format; what step 2 left in `Application Support/Conversations/`
/// (reply drafts and the list of deletions to `Local/`, packages into the data area); backups (Ato, question 3). Every
/// test ends with its temporary data areas scanned (`DataAreaSandbox.finish`).
@Suite(.serialized, .globalAppState)
struct DataAreaSetupTests {
    typealias F = DataAreaFixtures
    typealias Sandbox = DataAreaSandbox

    struct Choice: CustomTestStringConvertible, Sendable {
        let iCloud: Bool
        let syncEnabled: Bool
        let isDebug: Bool

        var testDescription: String {
            "iCloud \(iCloud ? "available" : "not available"), sync \(syncEnabled ? "on" : "off"), \(isDebug ? "Debug" : "Release")"
        }
    }

    static let matrix: [Choice] = [true, false].flatMap { iCloud in
        [true, false].flatMap { sync in [true, false].map { Choice(iCloud: iCloud, syncEnabled: sync, isDebug: $0) } }
    }

    static func state(_ sandbox: Sandbox) throws -> DataAreaState {
        try JSONDecoder().decode(DataAreaState.self, from: Data(contentsOf: sandbox.directories.state))
    }

    // MARK: Choosing The Data Area

    /// iCloud when it is available and the user's sync setting is on (`<container>/FlowDown/`, `FlowDown-Debug/` in Debug
    /// builds, never under `Documents`); `Application Support/FlowDown/LocalData/` otherwise. Its identity, kind and
    /// format go to `Local/state.json`; `format.json`, `Conversations/` and `Deleted/` are made; the store keeps the local
    /// state of its conversations in `Local/`.
    @Test(arguments: matrix)
    func `the data area is iCloud when it is available and sync is on, this device otherwise`(choice: Choice) throws {
        try Sandbox.with("choice") { sandbox in
            let result = try sandbox.setup(sandbox.environment(iCloud: choice.iCloud, syncEnabled: choice.syncEnabled, isDebug: choice.isDebug))
            let area = result.area
            if choice.iCloud, choice.syncEnabled {
                #expect(area.kind == .iCloud)
                #expect(area.rootURL.path == sandbox.container.appendingPathComponent(choice.isDebug ? "FlowDown-Debug" : "FlowDown").path)
                #expect(area.identity == DataAreaChooser.identity(token: Sandbox.tokenA))
                #expect(area.identity.hasPrefix("icloud-") && area.identity.count == "icloud-".count + 32)
                #expect(!area.rootURL.pathComponents.contains("Documents"), "never in the container's Documents")
                #expect(!F.exists(sandbox.directories.localData), "no local data area is made")
            } else {
                #expect(area.kind == .local)
                #expect(area.rootURL.path == sandbox.directories.localData.path)
                #expect(area.identity == LocalDataArea.identity && area.identity == "local")
                #expect(!F.exists(sandbox.container.appendingPathComponent("FlowDown")) && !F.exists(sandbox.container.appendingPathComponent("FlowDown-Debug")))
            }
            #expect(area.access == .readWrite)
            #expect(try Data(contentsOf: area.formatURL) == Data(#"{"version":1}"#.utf8))
            #expect(F.exists(area.conversationsURL) && F.exists(area.deletedURL))
            #expect(area.conversationsURL.lastPathComponent == "Conversations" && area.deletedURL.lastPathComponent == "Deleted")
            #expect(try Self.state(sandbox) == DataAreaState(
                kind: area.kind,
                identity: area.identity,
                formatVersion: 1,
                ubiquityIdentityToken: choice.iCloud && choice.syncEnabled ? Sandbox.tokenA : nil,
            ))
            #expect(result.state == (try Self.state(sandbox)) && result.rootChange == nil, "the first launch has nothing to compare with")
            #expect(DataAreaRegistry.area(containing: area.conversationsURL.appendingPathComponent("x.fdconv")) === area)
            #expect(FDConvStore.localStateFolder(forRoot: area.conversationsURL).path == sandbox.directories.local.path)
            #expect(FDConvStore.pendingDeletionsURL(root: area.conversationsURL).path == sandbox.directories.pendingDeletions.path)
        }
    }

    /// Signed in, but the app has no iCloud container (iCloud Drive off for it): this device. The container is looked up
    /// off the main thread, and not at all when signed out.
    @Test @MainActor
    func `the iCloud container is looked up off the main thread, and only when signed in`() throws {
        let lookups = DataAreaNotes<Bool>()
        let container = URL(fileURLWithPath: "/tmp/fd-container", isDirectory: true)
        let environment = DataAreaEnvironment.current(
            containerIdentifier: "iCloud.wiki.qaq.flow.sync", syncEnabled: true, isDebug: true, identityToken: { Sandbox.tokenA },
            containerURL: { identifier in
                lookups.add(Thread.isMainThread)
                return identifier == "iCloud.wiki.qaq.flow.sync" ? container : nil
            },
        )
        #expect(lookups.all == [false], "the container URL is never computed on the main thread")
        #expect(environment == DataAreaEnvironment(ubiquityContainer: container, ubiquityIdentityToken: Sandbox.tokenA, syncEnabled: true, isDebug: true))

        let signedOut = DataAreaEnvironment.current(
            containerIdentifier: "iCloud.wiki.qaq.flow.sync", syncEnabled: true, identityToken: { nil },
            containerURL: { _ in
                lookups.add(Thread.isMainThread)
                return container
            },
        )
        #expect(signedOut.ubiquityContainer == nil && signedOut.ubiquityIdentityToken == nil && lookups.all.count == 1)

        try Sandbox.with("no-container") { sandbox in
            let noContainer = DataAreaEnvironment(ubiquityContainer: nil, ubiquityIdentityToken: Sandbox.tokenA, syncEnabled: true, isDebug: false)
            let result = try sandbox.setup(noContainer)
            #expect(result.area.kind == .local && result.area.rootURL.path == sandbox.directories.localData.path)
        }
    }

    /// The identity is a hash of the account's token, never the token; another account, a sign-out or sync switched off
    /// is a change of data area: reported (with the notification), and `state.json` follows. The same data area again is
    /// no change.
    @Test
    func `a change of iCloud account or of the sync setting is reported, and state.json follows`() throws {
        try Sandbox.with("identity") { sandbox in
            let accountA = sandbox.environment(iCloud: true, token: Sandbox.tokenA, syncEnabled: true)
            let first = try sandbox.setup(accountA)
            #expect(first.rootChange == nil)
            #expect(try sandbox.setup(accountA).rootChange == nil, "the same data area: no change")

            let accountB = try sandbox.setup(sandbox.environment(iCloud: true, token: Sandbox.tokenB, syncEnabled: true))
            #expect(accountB.state.identity == DataAreaChooser.identity(token: Sandbox.tokenB) && accountB.state.identity != first.state.identity)
            #expect(accountB.rootChange == DataAreaRootChange(previous: first.state, current: accountB.state))
            #expect(try Self.state(sandbox) == accountB.state)

            let signedOut = try sandbox.setup(sandbox.environment(iCloud: false, syncEnabled: true))
            #expect(signedOut.rootChange == DataAreaRootChange(previous: accountB.state, current: DataAreaState(kind: .local, identity: "local", formatVersion: 1)))
            #expect(try sandbox.setup(sandbox.environment(iCloud: false, syncEnabled: false)).rootChange == nil, "still this device")

            // Sync on again, with account A: reported, and posted from a queue (an observer on the main queue never waits
            // for a main thread that waits for the setup).
            let posted = DataAreaNotes<DataAreaRootChange>()
            let received = DispatchSemaphore(value: 0)
            let observer = NotificationCenter.default.addObserver(forName: DataAreaSetup.rootDidChange, object: nil, queue: nil) { note in
                if let change = note.object as? DataAreaRootChange, change.previous.identity == "local" {
                    posted.add(change)
                    received.signal()
                }
            }
            defer { NotificationCenter.default.removeObserver(observer) }
            let back = try DataAreaSetup.run(environment: accountA, directories: sandbox.directories, versions: FakeVersionProvider())
            sandbox.track(back.area)
            #expect(back.rootChange?.current == first.state)
            _ = received.wait(timeout: .now() + .seconds(10))
            #expect(posted.all == [try #require(back.rootChange)])
        }
    }

    /// Ato's question 3: the data area on this device (`LocalData/`) and `Local/` stay in the device's backups, as
    /// `Objects.db` does today; only `Index/` (a cache, commit 4) is kept out.
    @Test(arguments: [false, true])
    func `LocalData and Local stay in the device's backups, only Index is kept out`(iCloud: Bool) throws {
        try Sandbox.with("backup") { sandbox in
            try sandbox.setup(sandbox.environment(iCloud: iCloud, syncEnabled: true))
            try sandbox.setup(sandbox.environment(iCloud: false, syncEnabled: false))
            let directories = sandbox.directories
            #expect(F.exists(directories.localData) && F.exists(directories.local) && F.exists(directories.index))
            #expect(try F.isExcludedFromBackup(directories.localData) == false)
            #expect(try F.isExcludedFromBackup(directories.local) == false)
            #expect(try F.isExcludedFromBackup(directories.base) == false)
            #expect(try F.isExcludedFromBackup(directories.index) == true)
        }
    }

    /// Where the app's folders are: `Application Support/FlowDown/{Local, LocalData, Index}`, the local state in `Local/`,
    /// step 2's folder of conversations beside them. A folder of conversations the app does not register (a test's) keeps
    /// its local state beside it, never in it. With the switch off the folder of conversations is step 2's, as before.
    @Test
    func `the app's folders, and the local state kept beside the conversations, never in them`() throws {
        let directories = try LocalDirectories.standard()
        #expect(directories.base.lastPathComponent == "FlowDown" && directories.base.deletingLastPathComponent().lastPathComponent == "Application Support")
        #expect(directories.local.path == directories.base.path + "/Local")
        #expect(directories.localData.path == directories.base.path + "/LocalData")
        #expect(directories.index.path == directories.base.path + "/Index")
        #expect(directories.state.path == directories.base.path + "/Local/state.json")
        #expect(directories.pendingDeletions.path == directories.base.path + "/Local/pending-deletions.json")
        #expect(directories.replyDrafts.path == directories.base.path + "/Local/ReplyDrafts")
        #expect(directories.legacyConversationsRoot.path == (try FDConvStore.defaultRoot()).path)
        #expect(DataAreaLayout.iCloudFolderName(isDebug: false) == "FlowDown" && DataAreaLayout.iCloudFolderName(isDebug: true) == "FlowDown-Debug")
        #expect((try FDConvDataArea.conversationsRoot(switchOn: false)).path == (try FDConvStore.defaultRoot()).path)

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("fd-unregistered-\(UUID().uuidString)", isDirectory: true)
        #expect(FDConvStore.localStateFolder(forRoot: root).path == root.path + ".local")
        #expect(!FDConvStore.pendingDeletionsURL(root: root).path.hasPrefix(root.path + "/"))
    }

    // MARK: format.json

    /// Written the first time, `{"version":1}`, and never again: the next launch reads it (same file, not rewritten).
    @Test
    func `format.json is written once, the first time`() throws {
        try Sandbox.with("format") { sandbox in
            let first = try sandbox.setup(sandbox.environment(iCloud: false, syncEnabled: false))
            let url = first.area.formatURL
            #expect(try Data(contentsOf: url) == Data(#"{"version":1}"#.utf8))
            let before = try FileManager.default.attributesOfItem(atPath: url.path)
            let again = try sandbox.setup(sandbox.environment(iCloud: false, syncEnabled: false))
            let after = try FileManager.default.attributesOfItem(atPath: url.path)
            #expect(again.area.access == .readWrite && again.state.formatVersion == 1)
            #expect((before[.systemFileNumber] as? NSNumber) == (after[.systemFileNumber] as? NSNumber), "not written again")
            #expect((before[.modificationDate] as? Date) == (after[.modificationDate] as? Date))
            #expect(try Data(contentsOf: url) == Data(#"{"version":1}"#.utf8))
        }
    }

    /// A data area a newer FlowDown wrote (or whose `format.json` cannot be read) is opened read only: reported, nothing
    /// written in it (no folder made, step 2's packages left where they are), every write refused; reading works.
    @Test(arguments: [#"{"version":2}"#, "not a format"])
    func `a newer or unreadable format makes the data area read only, and nothing is written`(format: String) throws {
        try Sandbox.with("newer") { sandbox in
            let directories = sandbox.directories
            let conversations = directories.localData.appendingPathComponent("Conversations", isDirectory: true)
            try FileManager.default.createDirectory(at: directories.localData, withIntermediateDirectories: true)
            try Data(format.utf8).write(to: directories.localData.appendingPathComponent("format.json"))
            let existingId = F.newId()
            let existing = try F.package(id: existingId, entries: ["a"], root: conversations)
            let legacy = try F.package(id: F.newId(), entries: ["x"], root: directories.legacyConversationsRoot)
            let before = Sandbox.snapshot(of: directories.localData)

            let result = try sandbox.setup(sandbox.environment(iCloud: false, syncEnabled: false))
            let version: Int? = format.contains("2") ? 2 : nil
            #expect(result.area.access == .readOnly(formatVersion: version))
            #expect(result.state.formatVersion == version ?? DataAreaFormat.currentVersion)
            #expect(!F.exists(result.area.deletedURL), "no folder is made in it")
            let legacyPath = try #require(FDConvStore.relativePath(ofPackage: legacy, root: directories.legacyConversationsRoot))
            #expect(F.exists(legacy) && result.moved.packagesLeft == [legacyPath])

            let jsonl = ConversationPackage.jsonlURL(package: existing)
            F.expectReadOnly("format.json") { try DataAreaFiles.writeSmallFile(Data(#"{"version":1}"#.utf8), to: result.area.formatURL) }
            F.expectReadOnly("an append") { try DataAreaFiles.append(F.entry("b", parent: "a"), to: jsonl) }
            F.expectReadOnly("a rewrite") { try DataAreaFiles.replace(jsonl, with: Data()) }
            F.expectReadOnly("a removal") { try DataAreaFiles.remove(existing) }
            F.expectReadOnly("a move out") { try DataAreaFiles.move(existing, to: sandbox.folder.appendingPathComponent("out.fdconv")) }
            F.expectReadOnly("a new conversation") { _ = try FDConvStore.open(conversationId: F.newId(), creation: Date(), root: result.area.conversationsURL) }
            let creation = Date(timeIntervalSince1970: Double(F.creationMs) / 1000)
            let store = try FDConvStore.open(conversationId: existingId, creation: creation, root: result.area.conversationsURL)
            #expect(store.contents.lines.map(\.id) == ["a"], "read as it is")
            F.expectReadOnly("a record") { try store.append(FDConvStore.Record(parentId: "a", body: .sessionInfo(name: "b"))) }
            #expect(try DataAreaFiles.read(jsonl) == F.jsonl(id: existingId, entries: ["a"]))
            #expect(Sandbox.snapshot(of: directories.localData) == before, "nothing written in it")
        }
    }

    /// A `format.json` iCloud has not downloaded yet is asked for, and never written over: the data area is taken as
    /// this version meanwhile.
    @Test
    func `a format.json not downloaded yet is asked for and never written over`() throws {
        try Sandbox.with("format-placeholder") { sandbox in
            let downloads = DataAreaNotes<String>()
            let area = ICloudDataArea(
                rootURL: sandbox.container.appendingPathComponent("FlowDown", isDirectory: true), identity: DataAreaChooser.identity(token: Sandbox.tokenA),
                versions: FakeVersionProvider(), download: { downloads.add($0.lastPathComponent) },
            )
            sandbox.track(area)
            let placeholder = try F.placeholder(for: area.formatURL)
            let bytes = try Data(contentsOf: placeholder)
            #expect(area.status(of: area.formatURL) == .notDownloaded)
            let found = DataAreaFormat.prepare(area, downloadWait: 0.3)
            #expect(found.access == .readWrite && found.version == DataAreaFormat.currentVersion)
            #expect(downloads.all.contains("format.json"))
            #expect(!F.exists(area.formatURL), "not written over the one in iCloud")
            #expect(try Data(contentsOf: placeholder) == bytes, "the placeholder stays")
        }
    }

    // MARK: Step 2's Files

    /// The first launch moves what step 2 kept with the packages to `Local/` before any package is touched (each reply
    /// draft to `ReplyDrafts/<conversation id>.json`, the list of deletions and the damaged ones beside it), their bytes
    /// unchanged; then the packages into the data area, under the same path, their bytes unchanged. The old folder goes;
    /// the next launch has nothing more to move. The store then finds the draft in `Local/`.
    @Test
    func `step 2's reply drafts and list of deletions move to Local, and its packages into the data area`() throws {
        try Sandbox.with("step-two") { sandbox in
            let directories = sandbox.directories
            let legacyRoot = directories.legacyConversationsRoot
            let ids = (0 ..< 3).map { _ in F.newId() }
            let packages = try ids.enumerated().map { index, id in
                try F.package(id: id, entries: ["e\(index)"], attachments: index == 0 ? ["a.txt": Data("kept".utf8)] : [:], root: legacyRoot, creationMs: F.creationMs + Int64(index) * 86_400_000)
            }
            let paths = try packages.map { try #require(FDConvStore.relativePath(ofPackage: $0, root: legacyRoot)) }
            let jsonls = try packages.map { try Data(contentsOf: ConversationPackage.jsonlURL(package: $0)) }
            let drafts = [Data(#"{"draft":"zero"}"#.utf8), Data(#"{"draft":"one"}"#.utf8)]
            for (index, draft) in drafts.enumerated() {
                try draft.write(to: packages[index].appendingPathComponent(StepTwoFiles.legacyReplyDraftFileName))
            }
            let list = try JSONEncoder().encode([FDConvStore.PendingDeletion(conversationId: "gone", package: "2025-01/2025-01-01/00-00-00-gone.fdconv", marked: true)])
            try list.write(to: legacyRoot.appendingPathComponent(StepTwoFiles.legacyPendingDeletionsFileName))
            let damaged = Data("[{\"conversationId\":".utf8)
            try damaged.write(to: legacyRoot.appendingPathComponent(".pending-deletions.json.corrupt-1765785867123-abcd1234"))

            let result = try sandbox.setup(sandbox.environment(iCloud: false, syncEnabled: false))
            let area = result.area
            #expect(result.moved.drafts == 2 && result.moved.lists == 2)
            #expect(result.moved.packagesMoved == 3 && result.moved.packagesMerged == 0 && result.moved.packagesLeft.isEmpty)
            for (index, draft) in drafts.enumerated() {
                #expect(try Data(contentsOf: directories.replyDrafts.appendingPathComponent("\(ids[index]).json")) == draft)
            }
            #expect(!F.exists(directories.replyDrafts.appendingPathComponent("\(ids[2]).json")))
            #expect(try Data(contentsOf: directories.pendingDeletions) == list)
            #expect(try Data(contentsOf: directories.local.appendingPathComponent("pending-deletions.json.corrupt-1765785867123-abcd1234")) == damaged)
            for (index, path) in paths.enumerated() {
                let moved = area.conversationsURL.appendingPathComponent(path, isDirectory: true)
                #expect(try Data(contentsOf: ConversationPackage.jsonlURL(package: moved)) == jsonls[index])
                #expect(!F.exists(moved.appendingPathComponent(StepTwoFiles.legacyReplyDraftFileName)))
            }
            #expect(try Data(contentsOf: ConversationPackage.attachmentURL(package: area.conversationsURL.appendingPathComponent(paths[0]), fileName: "a.txt")) == Data("kept".utf8))
            #expect(!F.exists(legacyRoot), "step 2's folder goes once empty")
            #expect(FDConvStore.pendingDeletions(in: FDConvStore.pendingDeletionsURL(root: area.conversationsURL)).map(\.conversationId) == ["gone"])

            let creation = Date(timeIntervalSince1970: Double(F.creationMs) / 1000)
            let store = try FDConvStore.open(conversationId: ids[0], creation: creation, root: area.conversationsURL)
            #expect(store.packageURL.path == area.conversationsURL.appendingPathComponent(paths[0]).path)
            #expect(store.replyDraftURL.path == directories.replyDrafts.appendingPathComponent("\(ids[0]).json").path)

            let again = try sandbox.setup(sandbox.environment(iCloud: false, syncEnabled: false))
            #expect(again.moved == StepTwoFiles.Report(), "nothing left to move")
            #expect(try Data(contentsOf: directories.pendingDeletions) == list)
        }
    }

    /// A package step 2 left whose conversation the data area has already (written there since, or by another device):
    /// merged into it (step 1's union merge: the records and attachment files of both), then removed.
    @Test
    func `a step 2 package the data area has already is merged into it`() throws {
        try Sandbox.with("merge") { sandbox in
            let directories = sandbox.directories
            let id = F.newId()
            let areaPackage = try F.package(id: id, entries: ["a", "b"], attachments: ["one.txt": Data("one".utf8)], root: directories.localData.appendingPathComponent("Conversations"))
            let legacy = try F.package(id: id, entries: ["a"], attachments: ["two.txt": Data("two".utf8)], root: directories.legacyConversationsRoot)
            var withC = try Data(contentsOf: ConversationPackage.jsonlURL(package: legacy))
            withC = try ConversationFileWriter.appending(F.entry("c", parent: "a", ms: F.creationMs + 5), to: withC)
            try withC.write(to: ConversationPackage.jsonlURL(package: legacy))

            let result = try sandbox.setup(sandbox.environment(iCloud: false, syncEnabled: false))
            #expect(result.moved.packagesMerged == 1 && result.moved.packagesMoved == 0 && result.moved.packagesLeft.isEmpty)
            let merged = ConversationFileContents.parse(try Data(contentsOf: ConversationPackage.jsonlURL(package: areaPackage)))
            #expect(merged.header?.id == id && Set(merged.lines.compactMap(\.id)) == ["a", "b", "c"])
            #expect(try Data(contentsOf: ConversationPackage.attachmentURL(package: areaPackage, fileName: "one.txt")) == Data("one".utf8))
            #expect(try Data(contentsOf: ConversationPackage.attachmentURL(package: areaPackage, fileName: "two.txt")) == Data("two".utf8))
            #expect(!F.exists(directories.legacyConversationsRoot))
        }
    }

    /// In iCloud, the data area's copy of a step 2 package may not be downloaded yet: its download is asked for, and step
    /// 2's copy stays for the next launch; the placeholder is never removed.
    @Test
    func `a step 2 package whose copy in iCloud is not downloaded stays, and the download is asked for`() throws {
        try Sandbox.with("move-placeholder") { sandbox in
            let directories = sandbox.directories
            let downloads = DataAreaNotes<String>()
            let area = ICloudDataArea(
                rootURL: sandbox.container.appendingPathComponent("FlowDown", isDirectory: true), identity: DataAreaChooser.identity(token: Sandbox.tokenA),
                versions: FakeVersionProvider(), download: { downloads.add($0.lastPathComponent) },
            )
            sandbox.register(area)
            let waiting = try F.package(id: F.newId(), entries: ["w"], root: directories.legacyConversationsRoot)
            let free = try F.package(id: F.newId(), entries: ["f"], root: directories.legacyConversationsRoot, creationMs: F.creationMs + 1000)
            let waitingPath = try #require(FDConvStore.relativePath(ofPackage: waiting, root: directories.legacyConversationsRoot))
            let placeholder = try F.placeholder(for: area.conversationsURL.appendingPathComponent(waitingPath, isDirectory: true))

            let report = StepTwoFiles.movePackages(from: directories.legacyConversationsRoot, into: area)
            #expect(report.packagesMoved == 1 && report.packagesLeft == [waitingPath])
            #expect(downloads.all == [waiting.lastPathComponent])
            #expect(F.exists(waiting) && F.exists(placeholder), "step 2's copy and the placeholder stay")
            #expect(!F.exists(free))
            #expect(F.exists(area.conversationsURL.appendingPathComponent(try #require(FDConvStore.relativePath(ofPackage: free, root: directories.legacyConversationsRoot)))))
        }
    }

    /// A `state.json` or a list of deletions that cannot be decoded is moved aside (`<name>.corrupt-<ms>-<random>`, its
    /// bytes kept), never written over, and nothing else in `Local/` is lost: step 2's list is added to the one there,
    /// and a damaged one of step 2 is kept beside it.
    @Test
    func `a damaged state.json or list of deletions is moved aside, never written over, and nothing else is lost`() throws {
        try Sandbox.with("corrupt") { sandbox in
            let directories = sandbox.directories
            try FileManager.default.createDirectory(at: directories.replyDrafts, withIntermediateDirectories: true)
            let damagedState = Data("{\"kind\":\"icl".utf8)
            try damagedState.write(to: directories.state)
            let draft = Data(#"{"draft":"kept"}"#.utf8)
            try draft.write(to: directories.replyDrafts.appendingPathComponent("someone.json"))
            let here = FDConvStore.PendingDeletion(conversationId: "here", package: "2025-01/2025-01-01/00-00-00-here.fdconv", marked: true)
            try JSONEncoder().encode([here]).write(to: directories.pendingDeletions)
            let legacyRoot = directories.legacyConversationsRoot
            try FileManager.default.createDirectory(at: legacyRoot, withIntermediateDirectories: true)
            let stepTwo = FDConvStore.PendingDeletion(conversationId: "steptwo", package: "2025-01/2025-01-02/00-00-00-steptwo.fdconv", marked: false)
            try JSONEncoder().encode([stepTwo]).write(to: legacyRoot.appendingPathComponent(StepTwoFiles.legacyPendingDeletionsFileName))

            let result = try sandbox.setup(sandbox.environment(iCloud: false, syncEnabled: false))
            let aside = try FileManager.default.contentsOfDirectory(atPath: directories.local.path).filter { $0.hasPrefix("state.json.corrupt-") }
            #expect(aside.count == 1)
            #expect(try Data(contentsOf: directories.local.appendingPathComponent(try #require(aside.first))) == damagedState, "kept as it was")
            #expect(try Self.state(sandbox) == result.state && result.rootChange == nil)
            #expect(try Data(contentsOf: directories.replyDrafts.appendingPathComponent("someone.json")) == draft)
            #expect(FDConvStore.pendingDeletions(in: directories.pendingDeletions) == [here, stepTwo], "step 2's list added to the one there")

            // A damaged list of step 2 beside a good one here: kept beside it, the one here as it was.
            let damagedList = Data("[{\"conversationId\"".utf8)
            try FileManager.default.createDirectory(at: legacyRoot, withIntermediateDirectories: true)
            try damagedList.write(to: legacyRoot.appendingPathComponent(StepTwoFiles.legacyPendingDeletionsFileName))
            let listBefore = try Data(contentsOf: directories.pendingDeletions)
            let again = try sandbox.setup(sandbox.environment(iCloud: false, syncEnabled: false))
            #expect(again.moved.lists == 1)
            #expect(try Data(contentsOf: directories.pendingDeletions) == listBefore)
            let lists = try FileManager.default.contentsOfDirectory(atPath: directories.local.path).filter { $0.hasPrefix("pending-deletions.json.corrupt-") }
            #expect(lists.count == 1)
            #expect(try Data(contentsOf: directories.local.appendingPathComponent(try #require(lists.first))) == damagedList)
            #expect(!F.exists(legacyRoot))

            // A damaged list here: moved aside by the next change, never written over.
            let damagedHere = Data("not a list".utf8)
            try damagedHere.write(to: directories.pendingDeletions)
            try FDConvStore.addPendingDeletion(stepTwo, in: FDConvStore.pendingDeletionsURL(root: again.area.conversationsURL))
            #expect(FDConvStore.pendingDeletions(in: directories.pendingDeletions) == [stepTwo])
            let all = try FileManager.default.contentsOfDirectory(atPath: directories.local.path).filter { $0.hasPrefix("pending-deletions.json.corrupt-") }
            #expect(all.count == 2)
            #expect(try all.map { try Data(contentsOf: directories.local.appendingPathComponent($0)) }.contains(damagedHere))
        }
    }
}
