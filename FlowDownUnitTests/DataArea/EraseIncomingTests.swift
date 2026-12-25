#if !targetEnvironment(macCatalyst)
    @preconcurrency @testable import FlowDown
    import Foundation
    @testable import Storage
    import Testing

    /// "Erase All Data" and what the app takes in by itself at a launch: files left in the inbox, and changes made in Files.
    @Suite(.serialized, .globalAppState)
    struct EraseIncomingTests {
        typealias F = DataAreaFixtures
        typealias E = EraseInBackgroundTests

        @Test(arguments: [true, false]) @MainActor
        func `what is in the inbox is erased with the rest, and what comes there meanwhile stays`(isSynced: Bool) async throws {
            try await Self.withInbox("inbox", isSynced: isSynced) { device, _, old, inbox in
                let before = try inbox.share("Shared")
                let model = inbox.url.appendingPathComponent("Old.\(LocalModel.packageExtension)", isDirectory: true)
                try FileManager.default.createDirectory(at: model, withIntermediateDirectories: true)
                let hold = E.Hold(at: old, after: 1)
                defer { hold.end() }
                let erase = Task { try await DataMaintenance.eraseAllData() }
                try await hold.reached()
                #expect(inbox.names.isEmpty)
                // iOS gives it the same name, and the dates it had where it comes from.
                let since = try inbox.share("Shared")
                hold.end()
                try await erase.value
                #expect(inbox.names == ["Shared.fdconv"])

                let ids = try await Self.start(device)
                #expect(ids.contains(since) && !ids.contains(before))
                #expect(inbox.names.isEmpty)
            }
        }

        @Test(arguments: [false, true]) @MainActor
        func `closed right after the tap, what was in the inbox does not come back, and what came since is taken in`(isOtherAccount: Bool) async throws {
            try await Self.withInbox("inbox-closed") { device, _, _, inbox in
                let one = try inbox.share("One"), two = try inbox.share("Two")
                let disk = try await E.closedAfterTheTap(device) { _ in inbox.setAside() }
                var since: String?
                let ids = try await Self.start(device) {
                    disk.putBack()
                    inbox.putBack()
                    try? FileManager.default.removeItem(at: inbox.url.appendingPathComponent("Two.fdconv"))
                    since = try? inbox.share("Two")
                    if isOtherAccount { device.account.withLock { $0 = .init(container: device.containerB, token: DataAreaSandbox.tokenB) } }
                }
                try disk.check()
                #expect(try ids.contains(#require(since)) && ids.isDisjoint(with: [one, two]))
                #expect(inbox.names.isEmpty)
            }
        }

        @Test @MainActor
        func `while the list of what is erased cannot be read, nothing in the inbox is taken in`() async throws {
            try await Self.withInbox("inbox-unreadable") { device, area, _, inbox in
                let one = try inbox.share("One")
                let disk = try await E.closedAfterTheTap(device) { _ in inbox.setAside() }
                let list = EraseRecordStore.fileURL(for: area)
                func setReadable(_ isReadable: Bool) {
                    try? FileManager.default.setAttributes([.posixPermissions: isReadable ? 0o644 : 0], ofItemAtPath: list.path)
                }
                defer { setReadable(true) }
                var ids = try await Self.start(device) {
                    disk.putBack()
                    inbox.putBack()
                    setReadable(false)
                }
                try disk.check()
                #expect(!ids.contains(one) && inbox.names == ["One.fdconv"])

                setReadable(true)
                ids = try await Self.start(device)
                #expect(!ids.contains(one) && inbox.names.isEmpty)
            }
        }

        @Test(arguments: [true, false]) @MainActor
        func `a conversation file that was being opened at the tap is not taken in after the erase`(isLeftInInbox: Bool) async throws {
            try await Self.withInbox("being-opened") { device, area, _, inbox in
                let id = try inbox.share("First")
                _ = try inbox.share("Second")
                let manager = ConversationManager.shared
                let file = device.sandbox.folder.appendingPathComponent("Own.fdconv", isDirectory: true)
                if !isLeftInInbox { try FileManager.default.copyItem(at: inbox.url.appendingPathComponent("First.fdconv"), to: file) }
                let folder = (isLeftInInbox ? inbox.url : file).standardizedFileURL.path
                let hold = E.Hold { $0.standardizedFileURL.path.hasPrefix(folder) }
                defer { hold.end() }
                let opening = Task {
                    if isLeftInInbox { await manager.importConversationFilesLeftInInbox() } else { _ = try await manager.importConversationFile(at: file) }
                }
                try await hold.reached()
                try await DataMaintenance.eraseAllData()
                hold.end()
                if isLeftInInbox { try await opening.value } else {
                    await #expect(throws: CancellationError.self) { try await opening.value }
                    #expect(F.exists(file))
                    #expect(try await manager.importConversationFile(at: file) == id, "opened again, it is taken in")
                }
                await device.settle()
                #expect(device.conversationIds(in: area).count == (isLeftInInbox ? 0 : 1))
            }
        }

        @Test @MainActor
        func `closed right after the tap, a change made in Files before it is not carried out, and one made since is`() async throws {
            try await Self.withInbox("files-closed") { device, _, _, _ in
                let group = device.sandbox.folder.appendingPathComponent("group", isDirectory: true)
                FDConvDataArea.fileProviderContainerURLProvider = { group }
                ConversationManager.fileProviderContainerURLProvider = { group }
                defer {
                    FilesRequestRunner.shared.setStepHookForTesting(nil)
                    FilesCopyKeeper.shared.closeForTesting()
                    ConversationManager.resetFileProviderBridgeForTesting()
                }
                await device.startAgain()
                let store = FilesRequestStore(containerURL: group), aside = device.sandbox.folder.appendingPathComponent("requests-aside", isDirectory: true)
                let areaId = try #require(FilesCopyKeeper.shared.target).areaId
                @MainActor func paste() throws -> String {
                    let id = F.newId()
                    let package = try F.package(id: id, entries: ["Pasted"], root: device.sandbox.folder.appendingPathComponent("sent", isDirectory: true))
                    let now = ConversationTimestamp.milliseconds(of: Date())
                    try store.add(FilesRequest(areaId: areaId, createdMs: now, action: .importConversation, path: "\(id).fdconv")) {
                        try FileManager.default.copyItem(at: package, to: $0)
                    }
                    return id
                }
                FilesRequestRunner.shared.setStepHookForTesting { _, _ in throw CancellationError() }
                let before = try paste()
                // The erase that goes on in the test removes it.
                try FileManager.default.copyItem(at: store.folderURL, to: aside)
                let disk = try await E.closedAfterTheTap(device)
                FilesRequestRunner.shared.setStepHookForTesting(nil)
                var since: String?
                await device.startAgain {
                    disk.putBack()
                    try? FileManager.default.removeItem(at: store.folderURL)
                    try? FileManager.default.moveItem(at: aside, to: store.folderURL)
                    since = try? paste()
                }
                try disk.check()
                await FilesRequestRunner.shared.run()
                await device.settle()
                let ids = try device.conversationIds(in: #require(FDConvDataArea.activeArea))
                #expect(try ids.contains(#require(since)) && !ids.contains(before))
                #expect(store.all().isEmpty)
            }
        }

        // MARK: Helpers

        /// The folder iOS puts shared files in.
        @MainActor
        struct Inbox {
            let url: URL
            private let aside: URL
            private let sent: URL

            init(in folder: URL) throws {
                url = folder.appendingPathComponent("Inbox", isDirectory: true)
                aside = folder.appendingPathComponent("Inbox-aside", isDirectory: true)
                sent = folder.appendingPathComponent("sent", isDirectory: true)
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            }

            var names: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []).sorted() }

            /// Returns the id of the conversation.
            func share(_ name: String) throws -> String {
                let id = F.newId()
                let package = try F.package(id: id, entries: [name], root: sent)
                try FileManager.default.setAttributes([.creationDate: Date.distantPast, .modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: package.path)
                try FileManager.default.copyItem(at: package, to: url.appendingPathComponent("\(name).fdconv", isDirectory: true))
                return id
            }

            /// For when the app is closed: the erase that goes on in the test does not see them.
            func setAside() -> Bool { (try? FileManager.default.moveItem(at: url, to: aside)) != nil }

            func putBack() {
                try? FileManager.default.removeItem(at: url)
                try? FileManager.default.moveItem(at: aside, to: url)
            }
        }

        @MainActor
        private static func withInbox(
            _ label: String, isSynced: Bool = true, _ body: @MainActor (SyncedDevice, any DataArea, E.Old, Inbox) async throws -> Void,
        ) async throws {
            let saved = ConversationManager.inboxURL
            defer { ConversationManager.inboxURL = saved }
            try await E.withChats(4, label, isSynced: isSynced) { device, area, old in
                let inbox = try Inbox(in: device.sandbox.folder)
                ConversationManager.inboxURL = inbox.url
                try await body(device, area, old, inbox)
            }
        }

        /// The next launch, up to where the app has looked into the inbox. Returns the conversations in the data area.
        @MainActor
        private static func start(_ device: SyncedDevice, beforeOpening: () -> Void = {}) async throws -> Set<String> {
            await device.startAgain(beforeOpening: beforeOpening)
            await ConversationManager.shared.importConversationFilesLeftInInbox()
            await device.settle()
            return try Set(device.conversationIds(in: #require(FDConvDataArea.activeArea)))
        }
    }
#endif
