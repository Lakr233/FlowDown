import Combine
@testable import FlowDown
import Foundation
@testable import Storage
import Testing

/// Conversations whose package someone else renames, moves or deletes: found by its id, written where it is now, never
/// made again; and edits waiting for a package, which only a marker that was read throws away.
@Suite(.serialized, .globalAppState)
struct ConversationPackageSafetyTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    typealias F = DataAreaFixtures
    typealias S = FDConvSessionTests
    typealias Script = FDConvSessionTests.Script
    typealias Streaming = FDConvStreamingTests
    typealias A = ConversationDataAreaSessionTests

    // MARK: Someone Else (Files, another app), on a thread of their own

    /// Moves `url` in a coordinated access that tells its presenters, as Files does.
    static func moveCoordinated(_ url: URL, to target: URL) async throws {
        try await ConvTest.runOffMain {
            let coordinator = NSFileCoordinator(filePresenter: nil)
            var coordinationError: NSError?
            var moved: Result<Void, Error> = .success(())
            coordinator.coordinate(writingItemAt: url, options: .forMoving, writingItemAt: target, options: .forReplacing, error: &coordinationError) { from, to in
                moved = Result {
                    coordinator.item(at: from, willMoveTo: to)
                    try FileManager.default.moveItem(at: from, to: to)
                    coordinator.item(at: from, didMoveTo: to)
                }
            }
            if let coordinationError { throw coordinationError }
            try moved.get()
        }
    }

    static func deleteCoordinated(_ url: URL) async throws {
        try await ConvTest.runOffMain {
            var coordinationError: NSError?
            var removed: Result<Void, Error> = .success(())
            NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: url, options: .forDeleting, error: &coordinationError) { actual in
                removed = Result { try FileManager.default.removeItem(at: actual) }
            }
            if let coordinationError { throw coordinationError }
            try removed.get()
        }
    }

    static func packageCount(_ root: URL) -> Int { FDConvStore.packageItems(root: root).count }

    static func isMissing(_ engine: FDConvSession) -> Bool {
        if case .missingPackage? = engine.openError as? FDConvStore.StoreError { true } else { false }
    }

    static func renamed(_ package: URL, _ name: String = "My trip notes") -> URL {
        package.deletingLastPathComponent().appendingPathComponent(name + ".fdconv", isDirectory: true)
    }

    // MARK: Deleted While Open

    @Test(arguments: [true, false]) @MainActor
    func `an open conversation whose file is deleted outside is unavailable and its file is not made again`(coordinated: Bool) async throws {
        try await S.run(script: Script([.stream(Streaming.partial + Streaming.rest)])) { h in
            try await h.sendAndWait("Hello")
            let engine = h.engine
            let id = h.conversation.id
            let package = h.store.packageURL
            let root = try FDConvSession.packageRoot()
            ConversationManager.shared.setRichEditorObject(identifier: id, .init(text: "not sent yet"))
            // The conversation is on screen: without this its composer writes its own, empty text over the draft.
            NotificationCenter.default.post(name: NSNotification.Name("RefreshRichEditor"), object: id)
            defer { ConversationManager.shared.setRichEditorObject(identifier: id, nil) }
            try await A.settle(id)

            if coordinated {
                // The presenter hears of it: nothing has to be written first.
                try await Self.deleteCoordinated(package)
            } else {
                // Nobody is told: the next write finds out.
                try await ConvTest.runOffMain { try FileManager.default.removeItem(at: package) }
                engine.describe(ConversationInfo(title: "Too late"), iconPicture: nil)
            }
            try await ConvTest.waitUntil(timeout: .seconds(20)) { Self.isMissing(engine) }
            #expect(h.store.isClosed)
            #expect(h.session.messages.map(\.objectId) == ["\(id).unavailable"], "the existing unavailable row alone")
            #expect(engine.openFailureMessage != nil)
            #expect(ConversationManager.shared.getRichEditorObject(identifier: id)?.text == "not sent yet", "the composer keeps its text")

            // A send, an edit and a new session: refused, and no file is made.
            let finished = h.send("Another")
            try await ConvTest.waitUntil(timeout: .seconds(20)) { finished.value }
            engine.describe(ConversationInfo(title: "Still too late"), iconPicture: nil)
            try await Task.sleep(for: .milliseconds(1500))
            try await h.settle()
            #expect(!F.exists(package) && Self.packageCount(root) == 0)
            #expect(h.script.bodies.count == 1, "nothing was sent")
        }
    }

    @Test @MainActor
    func `a reply streaming into a file deleted outside stops, is kept, and is written when the file comes back`() async throws {
        try await Streaming.withDraftOnEveryUpdate {
            try await S.run(script: Script([.held(Streaming.partial, then: Streaming.rest)])) { h in
                let id = h.conversation.id
                let root = try FDConvSession.packageRoot()
                let finished = h.send("Tell me.")
                try await Streaming.waitForPartial(h)
                try await A.settle(id)
                let engine = h.engine
                let store = h.store
                let package = store.packageURL
                let replyId = try #require(h.session.messages.last { $0.role == .assistant }).objectId
                let aside = root.deletingLastPathComponent().appendingPathComponent("aside.fdconv", isDirectory: true)
                try await ConvTest.runOffMain { try FileManager.default.copyItem(at: package, to: aside) }

                try await Self.deleteCoordinated(package)
                try await ConvTest.waitUntil(timeout: .seconds(20)) { Self.isMissing(engine) }
                h.script.release()
                try await ConvTest.waitUntil(timeout: .seconds(30)) { finished.value }
                #expect(h.session.currentTask == nil, "the send ended")
                #expect(h.session.messages.map(\.objectId) == ["\(id).unavailable"])
                #expect(engine.openFailureMessage == FDConvSession.missingPackageStoppedReplyText)
                #expect(h.session.loadState.value == .failed(FDConvSession.missingPackageStoppedReplyText))
                #expect(!F.exists(package) && Self.packageCount(root) == 0, "not made again")
                let draft = try #require(store.readReplyDraft(), "what arrived is kept beside the folder")
                #expect(draft.id == replyId && draft.launchId == FDConvStore.orphanedLaunchId)
                #expect(FDConvDisplayRows.texts(draft.reply.content).hasPrefix("Partial"))

                // Put back from the trash.
                try await ConvTest.runOffMain { try FileManager.default.moveItem(at: aside, to: package) }
                try await ConvTest.waitUntil(timeout: .seconds(30)) { h.session.engine !== engine && h.session.engine?.isOpening == false }
                #expect(h.engine.openError == nil && !h.store.isClosed)
                #expect(h.store.tree.entry(id: replyId) != nil, "the reply is in the file again")
                #expect(h.session.messages.contains { $0.role == .assistant && $0.document.hasPrefix("Partial") })
                #expect(h.store.readReplyDraft() == nil)
                #expect(Self.packageCount(root) == 1)
            }
        }
    }

    // MARK: Moved While Open

    @Test(arguments: [true, false]) @MainActor
    func `an open conversation renamed outside is written at its new place and loses nothing`(coordinated: Bool) async throws {
        try await S.run(script: Script([.held(Streaming.partial, then: Streaming.rest), .stream(Streaming.partial + Streaming.rest)])) { h in
            let id = h.conversation.id
            let root = try FDConvSession.packageRoot()
            let finished = h.send("First")
            try await Streaming.waitForPartial(h)
            try await A.settle(id)
            let engine = h.engine
            let package = h.store.packageURL
            let target = Self.renamed(package)
            if coordinated {
                try await Self.moveCoordinated(package, to: target)
                try await ConvTest.waitUntil(timeout: .seconds(20)) { engine.store.packageURL.lastPathComponent == target.lastPathComponent }
            } else {
                try await ConvTest.runOffMain { try FileManager.default.moveItem(at: package, to: target) }
            }
            h.script.release()
            try await ConvTest.waitUntil(timeout: .seconds(30)) { finished.value }
            try await h.sendAndWait("Second")
            #expect(engine.describe(ConversationInfo(title: "After the move"), iconPicture: nil))
            try await h.settle()

            #expect(h.engine === engine && engine.openError == nil)
            #expect(engine.store.packageURL.lastPathComponent == target.lastPathComponent)
            #expect(!F.exists(package) && Self.packageCount(root) == 1, "no second file")
            let onDisk = ConversationTree(contents: try ConvArea.contents(target))
            #expect(S.records(onDisk) == h.records, "every record is in the file at its new place")
            #expect(try ConvArea.contents(target).lines.count == h.store.contents.lines.count)
            #expect(engine.store.info.title == "After the move")

            // The watcher followed: what is written there by another device is still seen.
            try await A.settle(id)
            #expect(engine.watcher?.package.lastPathComponent == target.lastPathComponent)
            #expect(engine.watcher?.filePresenter?.presentedItemURL?.lastPathComponent == target.lastPathComponent)
            #expect((engine.store.ownFilePresenter as AnyObject?) === (engine.watcher?.filePresenter as AnyObject?), "the store's own presenter followed the move")
        }
    }

    @Test @MainActor
    func `a conversation renamed on disk is opened where it is, with no second file`() async throws {
        try await S.run(script: Script([.stream(Streaming.partial + Streaming.rest)])) { h in
            try await h.sendAndWait("Hello")
            let root = try FDConvSession.packageRoot()
            let package = h.store.packageURL
            let records = h.records
            A.close(h.conversation.id)
            let target = Self.renamed(package)
            try await ConvTest.runOffMain { try FileManager.default.moveItem(at: package, to: target) }
            await h.reopen()
            #expect(h.store.packageURL.lastPathComponent == target.lastPathComponent)
            #expect(h.records == records)
            #expect(!F.exists(package) && Self.packageCount(root) == 1)
        }
    }

    // MARK: Lookup

    @Test
    func `a package is found by its id: at its path, renamed, or not where another conversation is`() throws {
        try DataAreaSandbox.with("safety-lookup") { sandbox in
            let area = try ConvArea.area(sandbox)
            let root = area.conversationsURL
            let id = F.newId()
            let creation = ConvArea.creation()
            func locate(_ indexed: String? = nil) -> URL { FDConvStore.locatePackage(conversationId: id, creation: creation, indexedPath: indexed, root: root) }
            let computed = FDConvStore.packageURL(conversationId: id, creation: creation, root: root)
            #expect(locate().path == computed.path && FDConvStore.existingPackage(conversationId: id, root: root) == nil)

            let package = try F.package(id: id, entries: ["a"], root: root)
            #expect(locate("2020-01/2020-01-01/gone.fdconv").lastPathComponent == package.lastPathComponent)
            let target = Self.renamed(package)
            try FileManager.default.moveItem(at: package, to: target)
            #expect(locate().lastPathComponent == target.lastPathComponent)
            #expect(FDConvStore.hasPackage(conversationId: id, creation: creation, root: root))

            // Another conversation's package at the indexed path is passed over, for reading and for a delete.
            let other = F.newId()
            let otherPackage = try F.package(id: other, entries: ["b"], root: root, creationMs: F.creationMs + 1000)
            let otherPath = try #require(FDConvStore.relativePath(ofPackage: otherPackage, root: root))
            #expect(locate(otherPath).lastPathComponent == target.lastPathComponent)
            let store = try FDConvStore.open(conversationId: id, creation: creation, root: root, packageOverride: otherPackage)
            #expect(store.packageURL.lastPathComponent == target.lastPathComponent)
            store.close()
            let file = PendingConversationEdits.fileURL(root: root)
            try PendingConversationEdits.record(
                PendingConversationEdit(conversationId: nil, packagePath: otherPath, creationMs: F.creationMs + 1000, info: ConversationInfo(title: "Other placeholder")),
                in: file,
            )
            try ConversationDeletion.delete(conversationId: id, package: otherPackage, root: root, deletedAt: F.creationMs + 5000)
            #expect(F.exists(otherPackage) && !F.exists(target))
            #expect(PendingConversationEdits.all(in: file).count == 1, "deleting id never drops a path-only edit for another conversation's package")

            // Deleting with package == nil still finds and removes the package by id.
            let third = F.newId()
            let thirdPackage = Self.renamed(try F.package(id: third, entries: ["c"], root: root, creationMs: F.creationMs + 2000), "Third renamed")
            try FileManager.default.moveItem(at: FDConvStore.packageURL(conversationId: third, creation: ConvArea.creation(F.creationMs + 2000), root: root), to: thirdPackage)
            try ConversationDeletion.delete(conversationId: third, package: nil, root: root, deletedAt: F.creationMs + 6000)
            #expect(!F.exists(thirdPackage))
        }
    }

    @Test
    func `opening an existing conversation whose file is gone makes none`() throws {
        try DataAreaSandbox.with("safety-gone") { sandbox in
            let area = try ConvArea.area(sandbox)
            let root = area.conversationsURL
            let id = F.newId()
            #expect(throws: FDConvStore.StoreError.missingPackage(id)) {
                try FDConvStore.open(conversationId: id, creation: ConvArea.creation(), root: root, createIfMissing: false)
            }
            #expect(FDConvStore.packages(root: root).isEmpty)

            // A store open as its file goes: every write fails, and none makes the folder again.
            let package = try F.package(id: id, entries: ["a"], root: root)
            let store = try FDConvStore.open(conversationId: id, creation: ConvArea.creation(), root: root)
            let changes = DataAreaNotes<ConversationPackageLocation.Change>()
            store.location.onChange = { changes.add($0) }
            try FileManager.default.removeItem(at: package)
            #expect(throws: (any Error).self) { try store.append(.init(parentId: "a", body: .sessionInfo(name: "late"))) }
            #expect(throws: (any Error).self) { try store.storeAttachment(Data("x".utf8), type: ConversationAttachmentFile.text) }
            #expect(!F.exists(package) && changes.all == [.missing])
            store.close()
        }
    }

    @Test @MainActor
    func `a conversation the index knows is not made again when its file is gone`() async throws {
        try await A.withArea("safety-indexed") { area in
            let id = F.newId()
            let package = try F.package(id: id, entries: ["a"], root: area.root)
            let relPath = try #require(FDConvStore.relativePath(ofPackage: package, root: area.root))
            let manager = ConversationManager.shared
            manager.applyIndexUpdate(
                entries: [ConversationIndexEntry(id: id, originalId: id, packagePath: relPath, createdMs: F.creationMs, jsonlSize: 10, isDownloaded: true)],
                pendingEdits: [],
            )
            #expect(manager.files.entry(for: id)?.isIndexed == true)
            #expect(!FDConvSession.mayCreatePackage(id) && FDConvSession.mayCreatePackage(F.newId()))
            try await ConvTest.runOffMain { try FileManager.default.removeItem(at: package) }
            let session = ConversationSessionManager.shared.session(for: id)
            await session.waitUntilOpen()
            let engine = try #require(session.engine)
            #expect(Self.isMissing(engine))
            manager.editConversation(identifier: id) { $0.update(\.title, to: "No file") }
            try await DataAreaQueue.conversation(id).perform {}
            #expect(!F.exists(package) && Self.packageCount(area.root) == 0)
            A.close(id)
        }
    }

    @Test @MainActor
    func `an evicted conversation in the index is never recreated when its file is gone`() async throws {
        try await A.withArea("safety-evicted-gone", iCloud: true) { area in
            let id = F.newId()
            let relPath = ConversationPackage.relativePath(conversationId: id, creationMilliseconds: F.creationMs)
            let manager = ConversationManager.shared
            manager.applyIndexUpdate(
                entries: [ConversationIndexEntry(id: id, originalId: id, packagePath: relPath, createdMs: F.creationMs, jsonlSize: -1, isDownloaded: false)],
                pendingEdits: [],
            )
            #expect(manager.files.entry(for: id)?.isIndexed == false)
            #expect(manager.files.entry(for: id)?.isDownloaded == false)
            #expect(!FDConvSession.mayCreatePackage(id))
            let session = ConversationSessionManager.shared.session(for: id)
            await session.waitUntilOpen()
            let engine = try #require(session.engine)
            #expect(Self.isMissing(engine))
            #expect(Self.packageCount(area.root) == 0)
            A.close(id)
        }
    }

    @Test
    func `flushing a pending edit finds a renamed package, never creates a missing one, and respects known ids`() throws {
        try DataAreaSandbox.with("safety-flush-renamed") { sandbox in
            let downloads = DataAreaNotes<String>()
            let area = try ConvArea.iCloudArea(sandbox, downloads: downloads)
            let root = area.conversationsURL
            let id = F.newId()
            let stalePath = ConversationPackage.relativePath(conversationId: id, creationMilliseconds: F.creationMs)
            let file = PendingConversationEdits.fileURL(root: root)

            // Missing package: flush returns false and creates no package.
            try PendingConversationEdits.record(
                PendingConversationEdit(conversationId: id, packagePath: stalePath, creationMs: F.creationMs, info: ConversationInfo(title: "Renamed flush")),
                in: file,
            )
            #expect(try !PendingConversationEdits.flushIfDownloaded(conversationId: id, packagePath: stalePath, root: root))
            #expect(Self.packageCount(root) == 0)
            #expect(PendingConversationEdits.matching(conversationId: id, packagePath: nil, in: file)?.title == "Renamed flush")

            // Renamed package: flush finds it by id and writes there without making a file at stalePath.
            let original = try F.package(id: id, entries: ["a"], root: root)
            let target = Self.renamed(original, "Renamed on disk")
            try FileManager.default.moveItem(at: original, to: target)
            #expect(try PendingConversationEdits.flushIfDownloaded(conversationId: id, packagePath: stalePath, root: root))
            #expect(!F.exists(original) && Self.packageCount(root) == 1)
            #expect(ConversationInfo(contents: try ConvArea.contents(target)).title == "Renamed flush")
            #expect(PendingConversationEdits.all(in: file).isEmpty)

            // Another conversation's package at packageOverride while ours is evicted throws notDownloaded (not sessionMismatch).
            let evictedId = F.newId()
            let evictedURL = FDConvStore.packageURL(conversationId: evictedId, creation: ConvArea.creation(F.creationMs + 2000), root: root)
            try F.placeholder(for: evictedURL)
            do {
                _ = try FDConvStore.open(
                    conversationId: evictedId, creation: ConvArea.creation(F.creationMs + 2000), root: root,
                    packageOverride: target, createIfMissing: false,
                )
                Issue.record("expected DataAreaError.notDownloaded")
            } catch let areaError as DataAreaError {
                guard case .notDownloaded = areaError else {
                    Issue.record("expected notDownloaded, got \(areaError)")
                    return
                }
            }

            // removeWritten with a path-only edit and a known conversationId preserves a different known conversation's edit at the same path.
            let other = F.newId()
            let pathOnly = PendingConversationEdit(conversationId: nil, packagePath: "shared/path.fdconv", creationMs: 1, info: ConversationInfo(title: "Placeholder"), updatedAtMs: 200)
            let otherKnown = PendingConversationEdit(conversationId: other, packagePath: "shared/path.fdconv", creationMs: 1, info: ConversationInfo(title: "Other"), updatedAtMs: 100)
            try PendingConversationEdits.record(otherKnown, in: file)
            try PendingConversationEdits.removeWritten(pathOnly, conversationId: id, in: file)
            #expect(PendingConversationEdits.all(in: file).map(\.conversationId) == [other])
        }
    }

    // MARK: Edits Waiting For A Package

    enum PackageState: CaseIterable { case present, renamed, evicted, missing, unreadable }
    enum MarkerState: CaseIterable { case none, readable, empty, notDownloaded, unreadable }

    @Test(arguments: PackageState.allCases, MarkerState.allCases)
    func `an edit waiting for its package is written, discarded or kept by what can be read`(package state: PackageState, marker: MarkerState) throws {
        try DataAreaSandbox.with("safety-table") { sandbox in
            let downloads = DataAreaNotes<String>()
            let area = try ConvArea.iCloudArea(sandbox, downloads: downloads)
            let root = area.conversationsURL
            let id = F.newId()
            let path = ConversationPackage.relativePath(conversationId: id, creationMilliseconds: F.creationMs)
            let expected = root.appendingPathComponent(path, isDirectory: true)
            var place: URL? = expected
            var locked: [URL] = []
            defer { for url in locked { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path) } }
            func lock(_ url: URL) throws {
                try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
                locked.append(url)
            }

            switch state {
            case .present: try F.package(id: id, entries: ["a"], root: root)
            case .renamed:
                try F.package(id: id, entries: ["a"], root: root)
                place = Self.renamed(expected)
                try FileManager.default.moveItem(at: expected, to: place!)
            case .evicted:
                try F.placeholder(for: expected)
                place = nil
            case .missing: place = nil
            case .unreadable:
                try F.package(id: id, entries: ["a"], root: root)
                try lock(ConversationPackage.jsonlURL(package: expected))
                place = nil
            }
            let markerURL = ConversationDeletion.markerURL(root: root, conversationId: id)
            switch marker {
            case .none: break
            case .readable: try ConversationDeletion.writeMarker(at: markerURL, deletedAt: F.creationMs + 60000)
            case .empty: try ConversationDeletion.writeMarker(at: markerURL, deletedAt: .max)
            case .notDownloaded: try F.placeholder(for: markerURL)
            case .unreadable:
                try ConversationDeletion.writeMarker(at: markerURL, deletedAt: F.creationMs + 60000)
                try lock(markerURL)
            }
            let file = PendingConversationEdits.fileURL(root: root)
            try PendingConversationEdits.record(
                PendingConversationEdit(conversationId: id, packagePath: path, creationMs: F.creationMs, info: ConversationInfo(title: "Mine")), in: file,
            )
            func isKept() -> Bool { PendingConversationEdits.matching(conversationId: id, packagePath: nil, in: file)?.title == "Mine" }

            // Opened (never made), as a tap does.
            let store = try? FDConvStore.open(conversationId: id, creation: ConvArea.creation(), root: root, createIfMissing: false)
            store?.close()
            #expect((store != nil) == (place != nil))
            let isDeleted = marker == .readable || marker == .empty
            if let place {
                let written = ConversationInfo(contents: try ConvArea.contents(place)).title == "Mine"
                #expect(written == (marker == .none), "written only when it is known not to be deleted")
                #expect(isKept() == (marker == .notDownloaded || marker == .unreadable), "kept while the marker cannot be read")
            } else {
                #expect(isKept(), "kept while the package cannot be read")
            }
            if state != .present { #expect(FDConvStore.packageStatus(of: expected) != .downloaded || state == .unreadable, "not made") }

            // Then what the index does for a conversation it takes for deleted: the marker alone decides.
            let before = isKept()
            #expect(PendingConversationEdits.discardIfDeleted(conversationId: id, packagePath: path, root: root) == isDeleted)
            #expect(isKept() == (before && !isDeleted))
        }
    }

    @Test
    func `a known id beats a path, and the path counts only while an id is not known`() throws {
        let one = F.newId(), two = F.newId()
        func edit(_ id: String?, _ path: String?) -> PendingConversationEdit {
            PendingConversationEdit(conversationId: id, packagePath: path, creationMs: 1, info: ConversationInfo(title: "t"))
        }
        #expect(edit(one, "p").matches(conversationId: one.uppercased(), packagePath: "q"))
        #expect(!edit(one, "p").matches(conversationId: two, packagePath: "p"), "another conversation at the same path")
        #expect(edit(nil, "p").matches(conversationId: two, packagePath: "p"))
        #expect(edit(one, "p").matches(conversationId: nil, packagePath: "p"))
        #expect(edit(one, "p").matches(conversationId: "\(ConversationIndex.placeholderIdPrefix)p", packagePath: "p"))
        #expect(!edit(nil, nil).matches(conversationId: one, packagePath: nil))

        // The delete of a conversation leaves the edit made to another one at its path.
        try DataAreaSandbox.with("safety-ids") { sandbox in
            let root = try ConvArea.area(sandbox).conversationsURL
            let package = try F.package(id: two, entries: ["a"], root: root)
            let path = try #require(FDConvStore.relativePath(ofPackage: package, root: root))
            let file = PendingConversationEdits.fileURL(root: root)
            try PendingConversationEdits.record(edit(one, path), in: file)
            try PendingConversationEdits.record(edit(two, path), in: file)
            #expect(PendingConversationEdits.all(in: file).count == 2)
            try ConversationDeletion.delete(conversationId: two, package: package, root: root, deletedAt: F.creationMs + 5000)
            #expect(PendingConversationEdits.all(in: file).map(\.conversationId) == [one])
        }
    }

    @Test
    func `a delete here drops the edit only once its marker is written, and a delete in progress writes nothing`() throws {
        try DataAreaSandbox.with("safety-delete") { sandbox in
            let area = try ConvArea.area(sandbox)
            let root = area.conversationsURL
            let id = F.newId()
            let package = try F.package(id: id, entries: ["a"], root: root)
            let path = try #require(FDConvStore.relativePath(ofPackage: package, root: root))
            let file = PendingConversationEdits.fileURL(root: root)
            let edit = PendingConversationEdit(conversationId: id, packagePath: path, creationMs: F.creationMs, info: ConversationInfo(title: "Mine"))
            try PendingConversationEdits.record(edit, in: file)
            let deletedAt = F.creationMs + 5000
            try FDConvStore.addPendingDeletion(
                .init(conversationId: id, package: path, marked: true, deletedAt: deletedAt), in: FDConvStore.pendingDeletionsURL(root: root),
            )

            // Listed, its marker not written: an edit written now would be newer than the delete.
            #expect(try !PendingConversationEdits.flushIfDownloaded(conversationId: id, packagePath: path, root: root))
            #expect(ConversationInfo(contents: try ConvArea.contents(package)).title != "Mine")

            // The marker cannot be written: nothing is lost.
            let deleted = ConversationDeletion.markersFolder(root: root)
            try? FileManager.default.removeItem(at: deleted)
            try Data("in the way".utf8).write(to: deleted)
            #expect(throws: (any Error).self) { try ConversationDeletion.delete(conversationId: id, package: package, root: root, deletedAt: deletedAt) }
            #expect(PendingConversationEdits.all(in: file).count == 1 && F.exists(package))

            // The next launch finishes the delete, the edit goes with it.
            try FileManager.default.removeItem(at: deleted)
            let cleaned = ConversationDeletion.cleanUp(root: root)
            #expect(cleaned.markersWritten == [id] && !F.exists(package))
            #expect(PendingConversationEdits.all(in: file).isEmpty)
        }
    }

    // MARK: Migration

    @Test
    func `a listing finds packages by id, renamed or named by the app`() throws {
        try DataAreaSandbox.with("safety-listing") { sandbox in
            let root = try ConvArea.area(sandbox).conversationsURL
            let one = F.newId(), two = F.newId()
            let first = try F.package(id: one, entries: ["a"], root: root)
            let second = try F.package(id: two, entries: ["b"], root: root, creationMs: F.creationMs + 1000)
            let target = Self.renamed(second)
            try FileManager.default.moveItem(at: second, to: target)
            let listing = FDConvStore.PackageListing(root: root)
            #expect(listing.package(of: one)?.lastPathComponent == first.lastPathComponent)
            #expect(listing.package(of: two.uppercased())?.lastPathComponent == target.lastPathComponent)
            #expect(listing.package(of: F.newId()) == nil)
        }
    }

    /// A 5.x database with one conversation of one message, both at `date`.
    private static func legacyReader(id: String, date: Date) throws -> (reader: LegacySQLiteReader, folder: URL) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("fd-safety-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let seeder = try SQLiteTestSeeder(databaseDir: folder)
        let conversation = Conversation(deviceId: "dev")
        conversation.update(\.objectId, to: id)
        conversation.update(\.title, to: "From 5.x")
        conversation.update(\.creation, to: date)
        conversation.markModified(date)
        try seeder.insert(conversation)
        let message = Message(deviceId: "dev")
        message.update(\.objectId, to: F.newId())
        message.update(\.conversationId, to: id)
        message.update(\.role, to: .user)
        message.update(\.document, to: "Hello from 5.x")
        message.update(\.creation, to: date)
        message.markModified(date)
        try seeder.insert(message)
        try seeder.checkpointAndClose()
        return (LegacySQLiteReader(databaseDir: folder), folder)
    }

    @Test(arguments: [true, false])
    func `a converted conversation renamed on disk is updated there, and one removed is not converted again`(convertedHere: Bool) async throws {
        let id = F.newId()
        let date = Date(timeIntervalSince1970: 1_765_001_200)
        let (reader, folder) = try Self.legacyReader(id: id, date: date)
        defer {
            reader.close()
            try? FileManager.default.removeItem(at: folder)
        }
        let sandbox = try DataAreaSandbox("safety-migration")
        defer { sandbox.finish() }
        let area = try sandbox.setup(sandbox.environment(iCloud: true, syncEnabled: true)).area
        let root = area.conversationsURL
        let stateURL = MigrationStateStore.fileURL(for: area)
        let orchestrator = DataAreaMigrationOrchestrator(
            legacyReader: reader, area: area, migrationStateURL: stateURL, secretStore: SecretStore(backend: FakeKeychainBackend()),
        )
        _ = try await orchestrator.run(configuration: .init(skipLegacyCloudPull: true))
        let package = FDConvStore.packageURL(conversationId: id, creation: date, root: root)
        #expect(F.exists(package))

        let target = Self.renamed(package)
        try FileManager.default.moveItem(at: package, to: target)
        if !convertedHere {
            // Another device converted it: nothing here says so.
            try MigrationStateStore.update(at: stateURL) { $0.completedConversations = [:] }
        }
        _ = try await orchestrator.run(configuration: .init(skipLegacyCloudPull: true))
        #expect(!F.exists(package) && Self.packageCount(root) == 1, "no second file by the run")
        let outcome = try await orchestrator.migrateSingleConversation(id: id)
        guard case let .migrated(place) = outcome else {
            Issue.record("not migrated: \(outcome)")
            return
        }
        #expect(place.lastPathComponent == target.lastPathComponent)
        #expect(!F.exists(package) && Self.packageCount(root) == 1, "no second file on demand")

        try FileManager.default.removeItem(at: target)
        _ = try await orchestrator.run(configuration: .init(skipLegacyCloudPull: true))
        await #expect(throws: FDConvStore.StoreError.missingPackage(id)) { try await orchestrator.migrateSingleConversation(id: id) }
        #expect(Self.packageCount(root) == 0, "removed outside, not converted again")
        #expect(MigrationStateStore.read(from: stateURL).failedItems.isEmpty)
    }
}
