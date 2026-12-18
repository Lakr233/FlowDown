import Foundation
@testable import Storage
import Testing

/// Step 3, commit 2: the file coordination layer (`DataAreaFiles`, `DataAreaQueue`) and listing a data area
/// (`DataAreaItems`). iOS 17's placeholders are files not downloaded yet, never stray files (Ato's review of mapping v1,
/// 二.中.1); appends from two queues are serialized; a torn last line is handled as in step 2; whole-file rewrites go
/// through a temporary file and a rename; nothing runs on the main thread; conflict versions through a fake provider.
/// Every test ends with its temporary data area scanned (`DataAreaSandbox.finish`).
@Suite(.serialized, .globalAppState)
struct DataAreaFilesTests {
    typealias F = DataAreaFixtures
    typealias Sandbox = DataAreaSandbox
    typealias M = ConversationMergeTests
    typealias T = ConversationTreeTests
    typealias S = FDConvStoreTests

    /// A local data area at a folder of the sandbox, registered as the app's.
    static func area(_ sandbox: Sandbox, versions: any DataAreaVersionProvider = FakeVersionProvider()) throws -> LocalDataArea {
        let area = LocalDataArea(rootURL: sandbox.directories.localData, versions: versions)
        try FileManager.default.createDirectory(at: area.conversationsURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: area.deletedURL, withIntermediateDirectories: true)
        sandbox.register(area)
        return area
    }

    // MARK: Placeholders

    /// A folder of the data area is listed by resource values: a placeholder (`.<name>.icloud`) is the item it stands
    /// for, not downloaded; another hidden file is no item. Nothing listed is removed. A package not downloaded counts as
    /// there (`hasPackage`), is not opened (its download is asked for, nothing is made in its place), and is left out of
    /// what is read (`packages`); a package whose jsonl is a placeholder is not downloaded either. Deletion markers not
    /// downloaded are listed too (what a switch between data areas carries both ways, 二.中.2).
    @Test
    func `a placeholder is an item not downloaded: listed so, never removed, never a stray file`() throws {
        try Sandbox.with("placeholder") { sandbox in
            let downloads = DataAreaNotes<String>()
            let area = ICloudDataArea(
                rootURL: sandbox.container.appendingPathComponent("FlowDown", isDirectory: true), identity: DataAreaChooser.identity(token: Sandbox.tokenA),
                versions: FakeVersionProvider(), download: { downloads.add($0.lastPathComponent) },
            )
            try FileManager.default.createDirectory(at: area.conversationsURL, withIntermediateDirectories: true)
            sandbox.register(area)
            let root = area.conversationsURL
            let here = try F.package(id: F.newId(), entries: ["a"], root: root)
            let awayId = F.newId()
            let away = ConversationPackage.packageURL(root: root, conversationId: awayId, creationMilliseconds: F.creationMs + 1000)
            let awayPlaceholder = try F.placeholder(for: away)
            let halfId = F.newId()
            let half = try F.package(id: halfId, root: root, creationMs: F.creationMs + 2000)
            try FileManager.default.removeItem(at: ConversationPackage.jsonlURL(package: half))
            let jsonlPlaceholder = try F.placeholder(for: ConversationPackage.jsonlURL(package: half))
            let day = here.deletingLastPathComponent()
            let hidden = day.appendingPathComponent(".DS_Store")
            try Data("finder".utf8).write(to: hidden)

            let items = DataAreaItems.list(in: day)
            #expect(items.map(\.name) == [here.lastPathComponent, away.lastPathComponent, half.lastPathComponent].sorted())
            let byName = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0) })
            #expect(byName[here.lastPathComponent]?.status == .downloaded && byName[here.lastPathComponent]?.isPlaceholder == false)
            #expect(byName[away.lastPathComponent]?.status == .notDownloaded && byName[away.lastPathComponent]?.isPlaceholder == true)
            #expect(byName[away.lastPathComponent]?.url.path == away.path)
            #expect(DataAreaItems.status(of: away) == .notDownloaded && DataAreaItems.status(of: day.appendingPathComponent("none.fdconv")) == .missing)

            #expect(FDConvStore.packageStatus(of: here) == .downloaded)
            #expect(FDConvStore.packageStatus(of: away) == .notDownloaded)
            #expect(FDConvStore.packageStatus(of: half) == .notDownloaded, "a package whose jsonl is not downloaded")
            #expect(FDConvStore.packages(root: root).map(\.lastPathComponent) == [here.lastPathComponent])
            #expect(FDConvStore.packageItems(root: root).filter { $0.status == .notDownloaded }.map(\.name).sorted() == [away.lastPathComponent, half.lastPathComponent].sorted())
            #expect(FDConvStore.hasPackage(conversationId: awayId, creation: Date(timeIntervalSince1970: Double(F.creationMs + 1000) / 1000), root: root))

            do {
                _ = try FDConvStore.open(conversationId: awayId, creation: Date(timeIntervalSince1970: Double(F.creationMs + 1000) / 1000), root: root)
                Issue.record("a package not downloaded was opened")
            } catch let error as DataAreaError {
                #expect(error == .notDownloaded(path: try #require(FDConvStore.relativePath(ofPackage: away, root: root))))
            }
            #expect(downloads.all == [away.lastPathComponent], "its download is asked for")
            #expect(!F.exists(away), "nothing is made in its place")
            #expect(throws: DataAreaError.self) { _ = try FDConvStore.open(conversationId: halfId, creation: Date(timeIntervalSince1970: Double(F.creationMs + 2000) / 1000), root: root) }
            #expect(F.exists(awayPlaceholder) && F.exists(jsonlPlaceholder) && F.exists(hidden), "nothing listed is removed")

            let marker = area.deletedURL.appendingPathComponent("gone-here")
            try FileManager.default.createDirectory(at: area.deletedURL, withIntermediateDirectories: true)
            try Data().write(to: marker)
            let markerPlaceholder = try F.placeholder(for: area.deletedURL.appendingPathComponent("gone-elsewhere"))
            let markers = area.deletionMarkers()
            #expect(markers.map(\.name) == ["gone-elsewhere", "gone-here"])
            #expect(markers.map(\.status) == [.notDownloaded, .downloaded])
            #expect(F.exists(markerPlaceholder))

            // The scan leaves placeholders alone and finds the stray hidden file; it goes before the sandbox ends.
            #expect(DataAreaScan.strays(in: area.rootURL) == [DataAreaScan.relativePath(of: hidden, in: area.rootURL)])
            try FileManager.default.removeItem(at: hidden)
        }
    }

    // MARK: Appends

    /// Coordinated appends from two queues at once are serialized: every line whole, once, each on its own line.
    @Test
    func `appends from two queues at once are serialized`() async throws {
        try await Sandbox.withAsync("appends") { sandbox in
            let area = try Self.area(sandbox)
            let url = area.conversationsURL.appendingPathComponent("log.jsonl")
            try DataAreaFiles.writeSmallFile(try ConversationFileWriter.newFile(header: PISessionHeader(id: "s", timestamp: ConversationTimestamp.string(milliseconds: F.creationMs))), to: url)
            let errors = DataAreaNotes<String>()
            let count = 150
            await withTaskGroup(of: Void.self) { group in
                for writer in ["left", "right"] {
                    group.addTask {
                        let queue = DispatchQueue(label: "fd-test-\(writer)")
                        await withCheckedContinuation { continuation in
                            queue.async {
                                for index in 0 ..< count {
                                    do { try DataAreaFiles.append(F.entry("\(writer)-\(index)"), to: url) } catch { errors.add("\(error)") }
                                }
                                continuation.resume()
                            }
                        }
                    }
                }
            }
            try DataAreaFiles.synchronize(url)
            #expect(errors.all.isEmpty, "\(errors.all)")
            let data = try DataAreaFiles.read(url)
            let contents = ConversationFileContents.parse(data)
            #expect(contents.skippedLineNumbers.isEmpty, "no line is torn or mixed with another")
            #expect(contents.header?.id == "s")
            let ids = contents.lines.compactMap(\.id)
            #expect(ids.count == 2 * count && Set(ids).count == 2 * count)
            #expect(ids.filter { $0.hasPrefix("left-") } == (0 ..< count).map { "left-\($0)" }, "each queue's appends in its order")
            #expect(data.last == 0x0A && data.split(separator: 0x0A).count == 2 * count + 1)
        }
    }

    /// A conversation's stores share its queue (its id, any case); two conversations have two.
    @Test
    func `a conversation has one queue`() throws {
        let id = F.newId()
        #expect(DataAreaQueue.conversation(id) === DataAreaQueue.conversation(id.uppercased()))
        #expect(DataAreaQueue.conversation(id) !== DataAreaQueue.conversation(F.newId()))
        try Sandbox.with("queue") { sandbox in
            let area = try Self.area(sandbox)
            let creation = Date(timeIntervalSince1970: Double(F.creationMs) / 1000)
            let first = try FDConvStore.open(conversationId: id, creation: creation, root: area.conversationsURL)
            let second = try FDConvStore.open(conversationId: id.uppercased(), creation: creation, root: area.conversationsURL)
            #expect(first.queue === second.queue && first.queue === DataAreaQueue.conversation(id))
            #expect(try first.queue.run { first.queue.isCurrent } && !first.queue.isCurrent)
        }
    }

    /// Step 2's torn last line, through the coordinated append: the reader skips it, the next append adds the missing
    /// newline first, and the line after it is whole.
    @Test
    func `a torn last line is skipped and the next append starts a line of its own`() throws {
        try Sandbox.with("torn") { sandbox in
            let area = try Self.area(sandbox)
            let url = area.conversationsURL.appendingPathComponent("torn.jsonl")
            let whole = try F.jsonl(id: "s", entries: ["a"])
            let torn = Data(#"{"type":"message","id":"torn0001","parentId":"#.utf8)
            try DataAreaFiles.writeSmallFile(whole + torn, to: url)
            #expect(ConversationFileContents.parse(try DataAreaFiles.read(url)).lines.compactMap(\.id) == ["a"])
            try DataAreaFiles.append(F.entry("b", parent: "a", ms: F.creationMs + 9), to: url)
            try DataAreaFiles.synchronize(url)
            let data = try DataAreaFiles.read(url)
            #expect(data.starts(with: whole + torn + Data([0x0A])), "the bytes before stay, the torn line ended")
            let contents = ConversationFileContents.parse(data)
            #expect(contents.lines.compactMap(\.id) == ["a", "b"])
            #expect(contents.skippedLineNumbers.count == 1)
        }
    }

    // MARK: Rewrites And Small Files

    /// A whole-file rewrite is a temporary file renamed over the file: a reader that had it open still reads the bytes
    /// before, and nothing half written or temporary is ever in the data area. The small-file helper makes its folder.
    @Test
    func `a whole-file rewrite and a small file are a temporary file renamed over it`() throws {
        try Sandbox.with("rewrite") { sandbox in
            let area = try Self.area(sandbox)
            let url = area.conversationsURL.appendingPathComponent("file.jsonl")
            try DataAreaFiles.writeSmallFile(Data("before\n".utf8), to: url)
            let reader = try FileHandle(forReadingFrom: url)
            defer { try? reader.close() }
            try DataAreaFiles.replace(url, with: Data("after\n".utf8))
            #expect(try reader.readToEnd() == Data("before\n".utf8), "renamed over, not written in place")
            #expect(try DataAreaFiles.read(url) == Data("after\n".utf8))

            let small = area.rootURL.appendingPathComponent("Settings/one.json")
            try DataAreaFiles.writeSmallFile(Data("{\"a\":1}".utf8), to: small)
            try DataAreaFiles.writeSmallFile(Data("{\"a\":2}".utf8), to: small)
            #expect(try DataAreaFiles.readIfPresent(small) == Data("{\"a\":2}".utf8))
            #expect(try DataAreaFiles.readIfPresent(area.rootURL.appendingPathComponent("Settings/none.json")) == nil)
            #expect(try FileManager.default.contentsOfDirectory(atPath: small.deletingLastPathComponent().path) == ["one.json"])
            try DataAreaFiles.remove(small)
            try DataAreaFiles.remove(small)
            #expect(!F.exists(small))
        }
    }

    // MARK: The Main Thread

    /// Called from the main thread, every file access of the data area and of a conversation's store runs off it (the
    /// probe sees each coordinated access; a DEBUG build asserts it too).
    @Test @MainActor
    func `nothing touches the files on the main thread`() throws {
        try Sandbox.with("main-thread") { sandbox in
            let probe = DataAreaNotes<Bool>()
            let original = DataAreaFiles.threadProbe
            DataAreaFiles.threadProbe = { probe.add($0) }
            defer { DataAreaFiles.threadProbe = original }
            #expect(Thread.isMainThread)

            let result = try sandbox.setup(sandbox.environment(iCloud: false, syncEnabled: false))
            let root = result.area.conversationsURL
            let id = F.newId()
            let store = try FDConvStore.open(conversationId: id, creation: Date(timeIntervalSince1970: Double(F.creationMs) / 1000), root: root)
            try store.append(S.record(M.message("u1", parent: nil, ms: 0, text: "q")))
            try store.append(S.record(T.assistant("a1", parent: "u1", ms: 0, text: "first")), keepingLastLineOnActiveBranch: false)
            try store.keepLastLineOnActiveBranch()
            let name = try #require(try store.storeAttachment(Data("hello".utf8), type: ConversationAttachmentFile.text))
            #expect(store.attachmentData(name) == Data("hello".utf8))
            try store.erase(["a1"])
            let copy = try store.duplicate(as: F.newId(), creation: Date(timeIntervalSince1970: Double(F.creationMs + 5000) / 1000), root: root)
            #expect(FDConvStore.conversationId(ofPackage: copy) != nil)
            #expect(FDConvStore.packages(root: root).count == 2)
            try DataAreaFiles.writeSmallFile(Data("{}".utf8), to: result.area.rootURL.appendingPathComponent("Small/x.json"))
            #expect(try DataAreaFiles.read(result.area.rootURL.appendingPathComponent("Small/x.json")) == Data("{}".utf8))
            try DataAreaFiles.move(result.area.rootURL.appendingPathComponent("Small/x.json"), to: result.area.rootURL.appendingPathComponent("Small/y.json"))
            try DataAreaFiles.remove(copy)
            try store.deletePackage()
            // From the main thread the store's writes are handed to the conversation's queue (step 3, commit 3.5).
            try DataAreaQueue.conversation(id).run {}

            #expect(probe.all.count >= 15, "\(probe.all.count)")
            #expect(!probe.all.contains(true), "a coordinated access ran on the main thread")
        }
    }

    // MARK: Read Only And Conflict Versions

    /// A data area marked read only refuses every write before anything changes; reads work.
    @Test
    func `a read-only data area refuses every write`() throws {
        try Sandbox.with("read-only") { sandbox in
            let area = try Self.area(sandbox)
            let file = area.conversationsURL.appendingPathComponent("file.jsonl")
            try DataAreaFiles.writeSmallFile(try F.jsonl(id: "s", entries: ["a"]), to: file)
            let before = Sandbox.snapshot(of: area.rootURL)
            area.access = .readOnly(formatVersion: 2)
            F.expectReadOnly("small file") { try DataAreaFiles.writeSmallFile(Data(), to: area.rootURL.appendingPathComponent("new.json")) }
            F.expectReadOnly("append") { try DataAreaFiles.append(F.entry("b", parent: "a"), to: file) }
            F.expectReadOnly("synchronize") { try DataAreaFiles.synchronize(file) }
            F.expectReadOnly("replace") { try DataAreaFiles.replace(file, with: Data()) }
            F.expectReadOnly("remove") { try DataAreaFiles.remove(file) }
            F.expectReadOnly("move in") { try DataAreaFiles.move(sandbox.folder.appendingPathComponent("x"), to: area.conversationsURL.appendingPathComponent("x")) }
            F.expectReadOnly("folder") { try DataAreaFiles.writing(area.rootURL.appendingPathComponent("Made")) { try FileManager.default.createDirectory(at: $0, withIntermediateDirectories: true) } }
            #expect(try DataAreaFiles.read(file) == F.jsonl(id: "s", entries: ["a"]))
            #expect(Sandbox.snapshot(of: area.rootURL) == before)
            #expect(!F.exists(area.rootURL.appendingPathComponent("Made")))
            area.access = .readWrite
            try DataAreaFiles.append(F.entry("b", parent: "a", ms: F.creationMs + 9), to: file)
            #expect(ConversationFileContents.parse(try DataAreaFiles.read(file)).lines.compactMap(\.id) == ["a", "b"])
        }
    }

    /// The conflict versions of a file come from the data area's provider (a fake here); removing them, once merged, runs
    /// inside a coordinated write of the file, and a read-only data area keeps them.
    @Test
    func `conflict versions are read and removed through the data area`() throws {
        try Sandbox.with("versions") { sandbox in
            let versions = FakeVersionProvider()
            let area = try Self.area(sandbox, versions: versions)
            let file = area.conversationsURL.appendingPathComponent("file.jsonl")
            try DataAreaFiles.writeSmallFile(Data("mine\n".utf8), to: file)
            let theirs = DataAreaConflictVersion(id: "v1", url: sandbox.folder.appendingPathComponent("theirs.jsonl"), modificationDate: Date(timeIntervalSince1970: 1), savingComputer: "iPad")
            versions.add(theirs, of: file)
            #expect(area.conflictVersions(of: file) == [theirs])

            area.access = .readOnly(formatVersion: 2)
            F.expectReadOnly("remove versions") { try area.removeConflictVersions(of: file) }
            #expect(area.conflictVersions(of: file) == [theirs])
            area.access = .readWrite
            try area.removeConflictVersions(of: file)
            #expect(area.conflictVersions(of: file).isEmpty)
            #expect(versions.removedInsideCoordinatedWrites == [true])
            #expect(FileVersionProvider().conflictVersions(of: file).isEmpty, "a local file has none")
        }
    }
}
