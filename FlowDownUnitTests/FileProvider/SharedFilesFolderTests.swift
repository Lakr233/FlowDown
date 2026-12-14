#if !targetEnvironment(macCatalyst)

    import FileProvider
    @preconcurrency @testable import FlowDown
    import Foundation
    import Testing

    @Suite(.serialized)
    struct SharedFilesFolderTests {
        private func makeFolder() throws -> (folder: SharedFilesFolder, container: URL) {
            let container = FileManager.default.temporaryDirectory.appendingPathComponent("SharedFilesFolderTests-\(UUID().uuidString)", isDirectory: true)
            let root = try SharedFiles.prepareFolder(at: SharedFiles.folderURL(containerURL: container))
            return (SharedFilesFolder(root: root), container)
        }

        private func makeSourceFile(named name: String, contents: String = "hello") throws -> URL {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("SharedFilesSource-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let url = directory.appendingPathComponent(name)
            try Data(contents.utf8).write(to: url)
            return url
        }

        private func expectError<T>(_ expected: SharedFilesError, _ body: () throws -> T) {
            do {
                _ = try body()
                Issue.record("Expected \(expected)")
            } catch let error as SharedFilesError {
                #expect(error == expected)
            } catch {
                Issue.record("Unexpected error \(error)")
            }
        }

        // MARK: Location

        @Test
        func `shared folder lives in the File Provider document storage of the app group`() throws {
            let container = URL(fileURLWithPath: "/tmp/group-container", isDirectory: true)
            #expect(SharedFiles.documentStorageURL(containerURL: container).path == "/tmp/group-container/File Provider Storage")
            #expect(SharedFiles.folderURL(containerURL: container).path == "/tmp/group-container/File Provider Storage/FlowDown")
            #expect(SharedFiles.appGroupIdentifier == "group.wiki.qaq")
            #expect(SharedFiles.domainIdentifier == "FlowDown" && SharedFiles.domainPath == "FlowDown")
            if let live = SharedFiles.folderURL() {
                #expect(live.path.hasSuffix("/File Provider Storage/FlowDown"))
            }
        }

        @Test
        func `prepareFolder creates the folder once and keeps existing files`() throws {
            let (folder, container) = try makeFolder()
            defer { try? FileManager.default.removeItem(at: container) }
            var isDirectory: ObjCBool = false
            #expect(FileManager.default.fileExists(atPath: folder.root.path, isDirectory: &isDirectory) && isDirectory.boolValue)
            try Data("keep".utf8).write(to: folder.root.appendingPathComponent("keep.txt"))
            try SharedFiles.prepareFolder(at: folder.root)
            #expect(try String(contentsOf: folder.root.appendingPathComponent("keep.txt"), encoding: .utf8) == "keep")
        }

        // MARK: Identifiers

        @Test
        func `identifiers map to paths inside the folder and back`() throws {
            let folder = SharedFilesFolder(root: URL(fileURLWithPath: "/var/mobile/group/File Provider Storage/FlowDown", isDirectory: true))
            #expect(folder.url(for: "/")?.path == folder.root.path)
            #expect(folder.url(for: "/Notes/a b.txt")?.path == folder.root.path + "/Notes/a b.txt")
            #expect(folder.url(for: "/文件夹/图片.png")?.lastPathComponent == "图片.png")
            #expect(folder.url(for: "Notes") == nil)
            #expect(folder.url(for: "/../escape") == nil)
            #expect(folder.url(for: "/Notes/./a") == nil)

            #expect(folder.identifier(for: folder.root) == "/")
            #expect(folder.identifier(for: folder.root.appendingPathComponent("Notes/a b.txt")) == "/Notes/a b.txt")
            #expect(folder.identifier(for: URL(fileURLWithPath: "/private/var/mobile/group/File Provider Storage/FlowDown/x.txt")) == "/x.txt")
            #expect(folder.identifier(for: URL(fileURLWithPath: "/var/mobile/group/File Provider Storage/Other/x.txt")) == nil)
            #expect(folder.identifier(for: URL(fileURLWithPath: "/var/mobile/group/File Provider Storage")) == nil)

            #expect(SharedFilesFolder.parentIdentifier(of: "/") == "/")
            #expect(SharedFilesFolder.parentIdentifier(of: "/a.txt") == "/")
            #expect(SharedFilesFolder.parentIdentifier(of: "/Notes/a.txt") == "/Notes")
            #expect(SharedFilesFolder.childIdentifier(named: "a.txt", in: "/") == "/a.txt")
            #expect(SharedFilesFolder.childIdentifier(named: "a.txt", in: "/Notes") == "/Notes/a.txt")
        }

        @Test
        func `file provider item identifiers use the root container for the folder itself`() {
            #expect(SharedFilesIdentifiers.itemIdentifier(for: "/") == .rootContainer)
            #expect(SharedFilesIdentifiers.itemIdentifier(for: "/a.txt").rawValue == "/a.txt")
            #expect(SharedFilesIdentifiers.path(for: .rootContainer) == "/")
            #expect(SharedFilesIdentifiers.path(for: NSFileProviderItemIdentifier("/Notes")) == "/Notes")
            #expect(SharedFilesIdentifiers.path(for: .workingSet) == nil)
            #expect(SharedFilesIdentifiers.path(for: NSFileProviderItemIdentifier("relative")) == nil)
        }

        // MARK: Operations

        @Test
        func `create import rename move and delete work on a real folder`() throws {
            let (folder, container) = try makeFolder()
            defer { try? FileManager.default.removeItem(at: container) }
            #expect(try folder.children(of: "/").isEmpty)

            let notes = try folder.createDirectory(named: "Notes", in: "/")
            #expect(notes.identifier == "/Notes" && notes.isDirectory && notes.parentIdentifier == "/")
            #expect(notes.typeIdentifier == "public.folder")

            let source = try makeSourceFile(named: "报告.txt", contents: "第一版")
            defer { try? FileManager.default.removeItem(at: source.deletingLastPathComponent()) }
            let imported = try folder.importItem(at: source, into: "/Notes")
            #expect(imported.identifier == "/Notes/报告.txt" && !imported.isDirectory && imported.size == Int64("第一版".utf8.count))
            #expect(FileManager.default.fileExists(atPath: source.path), "Importing copies, the source stays")
            #expect(try String(contentsOf: folder.root.appendingPathComponent("Notes/报告.txt"), encoding: .utf8) == "第一版")
            #expect(try folder.entry(for: "/Notes").childCount == 1)

            let renamed = try folder.rename("/Notes/报告.txt", to: "summary.txt")
            #expect(renamed.identifier == "/Notes/summary.txt")
            #expect(!FileManager.default.fileExists(atPath: folder.root.appendingPathComponent("Notes/报告.txt").path))

            let caseOnly = try folder.rename("/Notes/summary.txt", to: "Summary.txt")
            #expect(caseOnly.identifier == "/Notes/Summary.txt")
            #expect(try folder.children(of: "/Notes").map(\.name) == ["Summary.txt"])

            let moved = try folder.move("/Notes/Summary.txt", to: "/", newName: nil)
            #expect(moved.identifier == "/Summary.txt" && moved.parentIdentifier == "/")
            #expect(try folder.children(of: "/Notes").isEmpty)

            let movedFolder = try folder.move("/Notes", to: "/", newName: "Archive")
            #expect(movedFolder.identifier == "/Archive")

            try folder.delete("/Summary.txt")
            try folder.delete("/Archive")
            #expect(try folder.children(of: "/").isEmpty)
            #expect(FileManager.default.fileExists(atPath: folder.root.path), "The folder itself stays")
        }

        @Test
        func `collisions are reported case insensitively with the existing item`() throws {
            let (folder, container) = try makeFolder()
            defer { try? FileManager.default.removeItem(at: container) }
            _ = try folder.createDirectory(named: "Photos", in: "/")
            let source = try makeSourceFile(named: "photos")
            defer { try? FileManager.default.removeItem(at: source.deletingLastPathComponent()) }
            let other = try makeSourceFile(named: "note.txt")
            defer { try? FileManager.default.removeItem(at: other.deletingLastPathComponent()) }

            expectError(.collision(existing: "/Photos")) { try folder.createDirectory(named: "photos", in: "/") }
            expectError(.collision(existing: "/Photos")) { try folder.importItem(at: source, into: "/") }
            _ = try folder.importItem(at: other, into: "/")
            expectError(.collision(existing: "/Photos")) { try folder.rename("/note.txt", to: "PHOTOS") }
            #expect(try folder.children(of: "/").map(\.name) == ["Photos", "note.txt"])
        }

        @Test
        func `invalid names missing items and moves into itself are rejected`() throws {
            let (folder, container) = try makeFolder()
            defer { try? FileManager.default.removeItem(at: container) }
            _ = try folder.createDirectory(named: "A", in: "/")
            _ = try folder.createDirectory(named: "B", in: "/A")

            for name in ["", ".", "..", "a/b", String(repeating: "x", count: 256)] {
                expectError(.invalidName(name)) { try folder.createDirectory(named: name, in: "/") }
            }
            expectError(.noSuchItem("/missing")) { try folder.entry(for: "/missing") }
            expectError(.noSuchItem("/missing")) { try folder.delete("/missing") }
            expectError(.noSuchItem("/")) { try folder.delete("/") }
            expectError(.noSuchItem("/missing")) { try folder.createDirectory(named: "C", in: "/missing") }
            expectError(.invalidDestination("/A/B")) { try folder.move("/A", to: "/A/B", newName: nil) }
            expectError(.invalidDestination("/A")) { try folder.move("/A", to: "/A", newName: nil) }
        }

        @Test
        func `listings hide dot files and list every item for the working set`() throws {
            let (folder, container) = try makeFolder()
            defer { try? FileManager.default.removeItem(at: container) }
            _ = try folder.createDirectory(named: "Docs", in: "/")
            try Data().write(to: folder.root.appendingPathComponent(".hidden"))
            try Data("a".utf8).write(to: folder.root.appendingPathComponent("a.txt"))
            try Data("b".utf8).write(to: folder.root.appendingPathComponent("Docs/b.md"))

            #expect(try folder.children(of: "/").map(\.identifier) == ["/Docs", "/a.txt"])
            #expect(folder.allEntries().map(\.identifier) == ["/Docs", "/a.txt", "/Docs/b.md"])
            #expect(try folder.entry(for: "/").isRoot)
            #expect(try folder.entry(for: "/").name == "FlowDown")
            expectError(.notADirectory("/a.txt")) { try folder.children(of: "/a.txt") }
        }

        // MARK: Change tracking

        @Test
        func `snapshots report updated and deleted items and anchors stay small`() throws {
            let (folder, container) = try makeFolder()
            defer { try? FileManager.default.removeItem(at: container) }
            try Data("1".utf8).write(to: folder.root.appendingPathComponent("a.txt"))
            try Data("2".utf8).write(to: folder.root.appendingPathComponent("b.txt"))
            let before = SharedFilesSnapshot(entries: folder.allEntries())
            #expect(before.anchor.count <= 500)
            #expect(before.anchor == SharedFilesSnapshot(entries: folder.allEntries()).anchor)

            try Data("changed".utf8).write(to: folder.root.appendingPathComponent("a.txt"))
            try FileManager.default.removeItem(at: folder.root.appendingPathComponent("b.txt"))
            _ = try folder.createDirectory(named: "New", in: "/")
            let after = SharedFilesSnapshot(entries: folder.allEntries())
            #expect(after.anchor != before.anchor)
            let changes = after.changes(since: before)
            #expect(changes.updated == ["/New", "/a.txt"])
            #expect(changes.deleted == ["/b.txt"])

            let entry = try folder.entry(for: "/a.txt")
            #expect(entry.contentVersion.count == 32 && entry.metadataVersion.count == 32)
        }

        @Test
        func `snapshot store forgets the oldest anchors`() {
            let store = SharedFilesSnapshotStore(capacity: 2)
            let snapshots = (0 ..< 3).map { index in
                SharedFilesSnapshot(entries: [SharedFilesEntry(identifier: "/\(index)", parentIdentifier: "/", name: "\(index)", isDirectory: false, typeIdentifier: "public.data", size: 0, creationDate: nil, modificationDate: nil, childCount: nil)])
            }
            let anchors = snapshots.map { store.remember($0) }
            #expect(store.snapshot(for: anchors[0]) == nil)
            #expect(store.snapshot(for: anchors[1]) == snapshots[1])
            #expect(store.snapshot(for: anchors[2]) == snapshots[2])
        }

        @Test
        func `paging splits listings and round trips its page data`() {
            let now = Date()
            let entries = (0 ..< 5).map { index in
                SharedFilesEntry(identifier: "/f\(index)", parentIdentifier: "/", name: "f\(index)", isDirectory: false, typeIdentifier: "public.data", size: 0, creationDate: nil, modificationDate: now.addingTimeInterval(Double(index)), childCount: nil)
            }
            let first = SharedFilesPaging.page(entries, order: .name, offset: 0, size: 2)
            #expect(first.items.map(\.name) == ["f0", "f1"])
            let decoded = first.next.flatMap { SharedFilesPaging.decode($0) }
            #expect(decoded?.order == .name && decoded?.offset == 2)
            let last = SharedFilesPaging.page(entries, order: .name, offset: 4, size: 2)
            #expect(last.items.map(\.name) == ["f4"] && last.next == nil)
            #expect(SharedFilesPaging.page(entries, order: .date, offset: 0, size: 10).items.map(\.name) == ["f4", "f3", "f2", "f1", "f0"])
            #expect(SharedFilesPaging.decode(Data([1, 2, 3])) == nil)
            #expect(SharedFilesPaging.encode(order: .date, offset: 7).count == 11)
        }

        // MARK: Location name and registration

        @Test
        func `display name follows the app localization`() {
            for language in ["zh-Hans", "zh-Hant"] {
                #expect(SharedFiles.displayName(bundle: .main, localization: language) == "浮望")
            }
            for language in ["en", "de", "es", "fr", "ja", "ko"] {
                #expect(SharedFiles.displayName(bundle: .main, localization: language) == "FlowDown")
            }
            #expect(["FlowDown", "浮望"].contains(SharedFiles.displayName()))
        }

        @Test
        func `domain registration uses the shared folder path`() {
            let domain = SharedFilesDomain.domain
            #expect(domain.identifier.rawValue == "FlowDown")
            #expect(domain.pathRelativeToDocumentStorage == "FlowDown")
            #expect(domain.displayName == SharedFiles.displayName())
        }

        @Test
        func `app no longer shares Documents and embeds the File Provider extension`() throws {
            #expect(Bundle.main.object(forInfoDictionaryKey: "UIFileSharingEnabled") as? Bool == false)
            let pluginURL = try #require(Bundle.main.builtInPlugInsURL?.appendingPathComponent("FlowDownFileProvider.appex"))
            let plugin = try #require(Bundle(url: pluginURL))
            #expect(plugin.bundleIdentifier == "wiki.qaq.flow.FlowDownFileProvider")
            let info = try #require(plugin.object(forInfoDictionaryKey: "NSExtension") as? [String: Any])
            #expect(info["NSExtensionPointIdentifier"] as? String == "com.apple.fileprovider-nonui")
            #expect(info["NSExtensionFileProviderDocumentGroup"] as? String == SharedFiles.appGroupIdentifier)
            #expect(info["NSExtensionPrincipalClass"] as? String == "FlowDownFileProvider.FileProviderExtension")
            // The files are the user's only copy: Files must not offer to remove or download them.
            #expect(info["NSExtensionFileProviderAllowsUserControlledEviction"] as? Bool == false)
            #expect(info["NSExtensionFileProviderAllowsContextualMenuDownloadEntry"] as? Bool == false)
            #expect(SharedFiles.displayName(bundle: plugin, localization: "zh-Hans") == "浮望")
            #expect(SharedFiles.displayName(bundle: plugin, localization: "zh-Hant") == "浮望")
            #expect(SharedFiles.displayName(bundle: plugin, localization: "en") == "FlowDown")
            #expect(SharedFiles.displayName(bundle: plugin, localization: "ja") == "FlowDown")
        }
    }

#endif
