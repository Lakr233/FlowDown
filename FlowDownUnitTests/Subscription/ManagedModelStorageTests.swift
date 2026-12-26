@preconcurrency @testable import FlowDown
import Foundation
import os
@testable import Storage
import Testing

/// `ManagedModels/<id>.fdmm` as a small file of the data area, like models, tool servers and templates.
@Suite(.serialized, .globalAppState)
struct ManagedModelStorageTests {
    typealias F = DataAreaFixtures
    typealias Sandbox = DataAreaSandbox
    typealias Accounts = SubscriptionAccounts

    private static func area(
        _ sandbox: Sandbox, iCloud: Bool = false, versions: FakeVersionProvider = FakeVersionProvider(), downloads: DataAreaNotes<String> = DataAreaNotes(),
    ) throws -> any DataArea {
        _ = try sandbox.setup(sandbox.environment(iCloud: iCloud, syncEnabled: iCloud))
        let area: any DataArea = iCloud
            ? ICloudDataArea(
                rootURL: sandbox.container.appendingPathComponent("FlowDown", isDirectory: true),
                identity: DataAreaChooser.identity(token: Sandbox.tokenA), versions: versions, download: { downloads.add($0.lastPathComponent) },
            )
            : LocalDataArea(rootURL: sandbox.directories.localData, versions: versions)
        sandbox.register(area)
        return area
    }

    // MARK: The File

    /// It goes to every device and into backups: nothing in it signs anyone in.
    @Test
    func `a file has these keys and no others`() throws {
        var file = Accounts.file()
        file.models.append(.init(identifier: "gpt-other", name: "", capabilities: [], contextLength: nil, isEnabled: false))
        let data = try file.encode()
        #expect(try ManagedModelFile.decode(from: data) == file)

        func keys(of value: Any) -> Set<String> {
            if let list = value as? [Any] { return list.reduce(into: []) { $0.formUnion(keys(of: $1)) } }
            guard let fields = value as? [String: Any] else { return [] }
            return fields.reduce(into: Set(fields.keys)) { $0.formUnion(keys(of: $1.value)) }
        }
        let all = try keys(of: PropertyListSerialization.propertyList(from: data, format: nil))
        #expect(all == [
            "formatVersion", "objectId", "provider", "account", "models", "creation", "modified", "modifiedMs",
            "subject", "email", "clientID", "identifier", "name", "capabilities", "contextLength", "isEnabled",
        ])
        #expect(!all.contains { key in ["token", "secret", "code", "verifier", "nonce"].contains { key.lowercased().contains($0) } })
    }

    @Test
    func `new optional account and model fields round-trip while formatVersion stays 1 and old files still decode`() throws {
        #expect(ManagedModelFile.currentFormatVersion == 1)
        let rich = ManagedModelFile(
            objectId: UUID().uuidString,
            provider: "openrouter",
            account: .init(subject: "hash-1", email: "key-label", clientID: "", region: "global", keyHash: "abcdef0123456789"),
            models: [
                .init(
                    identifier: "vendor/reasoning-model",
                    name: "Reasoning Model",
                    capabilities: [.visual, .tool],
                    contextLength: 262_144,
                    isEnabled: true,
                    wireFormat: "chatCompletions",
                    mandatoryReasoning: true,
                ),
            ],
            creation: Date(timeIntervalSince1970: 1_766_000_000),
        )
        let encoded = try rich.encode()
        let decoded = try ManagedModelFile.decode(from: encoded)
        #expect(decoded == rich)
        #expect(decoded.formatVersion == 1)
        #expect(decoded.account.region == "global" && decoded.account.keyHash == "abcdef0123456789")
        #expect(decoded.models[0].wireFormat == "chatCompletions" && decoded.models[0].mandatoryReasoning == true)

        // Legacy v1 plist written without region, keyHash, wireFormat, or mandatoryReasoning decodes with nil defaults.
        var plist = try #require(PropertyListSerialization.propertyList(from: encoded, format: nil) as? [String: Any])
        var accountDict = try #require(plist["account"] as? [String: Any])
        accountDict.removeValue(forKey: "region")
        accountDict.removeValue(forKey: "keyHash")
        plist["account"] = accountDict
        var modelsArr = try #require(plist["models"] as? [[String: Any]])
        modelsArr[0].removeValue(forKey: "wireFormat")
        modelsArr[0].removeValue(forKey: "mandatoryReasoning")
        plist["models"] = modelsArr
        let legacyData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        let legacyDecoded = try ManagedModelFile.decode(from: legacyData)
        #expect(legacyDecoded.account.region == nil && legacyDecoded.account.keyHash == nil)
        #expect(legacyDecoded.models[0].wireFormat == nil && legacyDecoded.models[0].mandatoryReasoning == nil)
    }

    @Test
    func `an account is saved, read and removed, and a removal is final`() throws {
        try Sandbox.with("fdmm-file") { sandbox in
            let area = try Self.area(sandbox)
            #expect(F.exists(area.managedModelsURL), "made with the other folders")
            let file = Accounts.file()
            let url = area.rootURL.appendingPathComponent("ManagedModels/\(file.objectId).fdmm")
            try SmallFileStore.save(file, in: area)
            #expect(F.exists(url))
            #expect(SmallFileStore.loadAll(ManagedModelFile.self, in: area) == .init(items: [file]))
            #expect(SmallFileStore.loadOne(ManagedModelFile.self, id: file.objectId, in: area) == file)

            let bytes = try Data(contentsOf: url)
            try SmallFileStore.delete(id: file.objectId, kind: .managedModel, in: area)
            #expect(!F.exists(url) && F.exists(Accounts.markerURL(file.objectId, in: area)))
            // A device that has not heard of it writes the file again.
            try bytes.write(to: url)
            #expect(SmallFileStore.loadAll(ManagedModelFile.self, in: area) == .init(deletedIds: [file.objectId.lowercased()]))
            #expect(throws: SmallFileStoreError.deleted(kind: .managedModel, id: file.objectId)) { try SmallFileStore.save(file, in: area) }

            // The marker is not one of a conversation.
            #expect(ConversationDeletion.markers(in: area.deletedURL).isEmpty)
            #expect(!ConversationDeletion.isValidMarkerConversationId("\(file.objectId).fdmm"))
            let found = LocalDirectoryPackageScanner.scanDirectories(conversationsURL: area.conversationsURL, deletedURL: area.deletedURL)
            #expect(found.deletedIds.isEmpty && found.undownloadedDeletedIds.isEmpty)
        }
    }

    @Test
    func `the log tells the file by its id, and an export of it is not put into the folder other apps see`() {
        let path = "ManagedModels/\(UUID().uuidString).fdmm"
        #expect(SyncLog.file(path) == path)
        #expect(PublicFolder.shouldExcludeFromPublicExports(URL(fileURLWithPath: "/tmp/account.FDMM")))
        #expect(!PublicFolder.shouldExcludeFromPublicExports(URL(fileURLWithPath: "/tmp/template.fdtemplate")))
    }

    // MARK: Two Versions

    @Test
    func `of two versions of an account the later one stays`() throws {
        try Sandbox.with("fdmm-conflict") { sandbox in
            let versions = FakeVersionProvider()
            let area = try Self.area(sandbox, iCloud: true, versions: versions)
            for isLaterHere in [true, false] {
                let here = Accounts.file(email: "here@example.invalid", modifiedMs: Accounts.creationMs + (isLaterHere ? 2000 : 1000))
                let there = Accounts.file(id: here.objectId, email: "there@example.invalid", modifiedMs: Accounts.creationMs + 1500)
                try SmallFileStore.save(here, in: area)
                try Self.add(there.encode(), to: versions, of: here.objectId, in: area, sandbox)
                #expect(SmallFileStore.loadOne(ManagedModelFile.self, id: here.objectId, in: area) == (isLaterHere ? here : there))
                let url = Accounts.url(here.objectId, in: area)
                #expect(area.conflictVersions(of: url).isEmpty)
                #expect(try ManagedModelFile.decode(from: Data(contentsOf: url)) == (isLaterHere ? here : there))
            }
        }
    }

    @Test
    func `an account a newer FlowDown wrote is not read, not overwritten, and keeps its versions`() throws {
        try Sandbox.with("fdmm-newer") { sandbox in
            let versions = FakeVersionProvider()
            let area = try Self.area(sandbox, iCloud: true, versions: versions)
            let file = Accounts.file(modifiedMs: Accounts.creationMs + 9_000_000)
            let url = Accounts.url(file.objectId, in: area)
            let newer = try Accounts.ofNewerVersion(file)
            try newer.write(to: url)
            func expectUntouched(sourceLocation: SourceLocation = #_sourceLocation) throws {
                let load = SmallFileStore.loadAll(ManagedModelFile.self, in: area)
                #expect(load == .init(unreadableFiles: ["\(file.objectId).fdmm"]), sourceLocation: sourceLocation)
                #expect(throws: SmallFileStoreError.newerVersion(kind: .managedModel, id: file.objectId), sourceLocation: sourceLocation) {
                    try SmallFileStore.save(file, in: area)
                }
                #expect(try Data(contentsOf: url) == newer, sourceLocation: sourceLocation)
            }
            try expectUntouched()
            // An older version beside it does not replace it, although this FlowDown can read that one.
            try Self.add(file.encode(), to: versions, of: file.objectId, in: area, sandbox)
            try expectUntouched()
            #expect(area.conflictVersions(of: url).count == 1)

            // The other way round: what can be read is read, and the version waits.
            let old = Accounts.file()
            try SmallFileStore.save(old, in: area)
            try Self.add(Accounts.ofNewerVersion(old), to: versions, of: old.objectId, in: area, sandbox)
            #expect(SmallFileStore.loadAll(ManagedModelFile.self, in: area).items == [old])
            #expect(area.conflictVersions(of: Accounts.url(old.objectId, in: area)).count == 1)
        }
    }

    private static func add(_ data: Data, to versions: FakeVersionProvider, of id: String, in area: any DataArea, _ sandbox: Sandbox) throws {
        let place = sandbox.folder.appendingPathComponent("version-\(UUID().uuidString)")
        try data.write(to: place)
        versions.add(.init(id: place.lastPathComponent, url: place, modificationDate: nil, savingComputer: "Mac"), of: Accounts.url(id, in: area))
    }

    // MARK: Sync On and Off

    @Test
    func `turning sync on and off keeps every account, also those this FlowDown does not know`() throws {
        try Sandbox.with("fdmm-switch") { sandbox in
            let local = try Self.area(sandbox), iCloud = try Self.area(sandbox, iCloud: true)
            let newer = Accounts.file()
            try SmallFileStore.save(Accounts.file(), in: local)
            try SmallFileStore.save(Accounts.file(provider: "of-a-later-version"), in: local)
            try Accounts.ofNewerVersion(newer).write(to: Accounts.url(newer.objectId, in: local))
            // Removed on another device, and here while the other device has it.
            let removedThere = Accounts.file(), removedHere = Accounts.file()
            let accounts = Sandbox.snapshot(of: local.managedModelsURL)
            try #require(accounts.count == 3)
            try SmallFileStore.save(removedThere, in: local)
            try SmallFileStore.save(removedHere, in: iCloud)
            try SmallFileStore.delete(id: removedThere.objectId, kind: .managedModel, in: iCloud)
            try SmallFileStore.delete(id: removedHere.objectId, kind: .managedModel, in: local)

            let on = try DataAreaMerger.mergeLocalIntoICloud(local: local, icloud: iCloud)
            #expect(on.smallFilesCopied == 3 && on.failedItems.isEmpty)
            #expect(Sandbox.snapshot(of: iCloud.managedModelsURL) == accounts)
            #expect(Accounts.names(in: local).isEmpty)
            for id in [removedThere.objectId, removedHere.objectId] {
                #expect(F.exists(Accounts.markerURL(id, in: iCloud)) && F.exists(Accounts.markerURL(id, in: local)))
            }

            let off = try DataAreaMerger.copyICloudToLocal(icloud: iCloud, local: local)
            #expect(off.smallFilesCopied == 3 && off.failedItems.isEmpty)
            #expect(Sandbox.snapshot(of: local.managedModelsURL) == accounts)
            #expect(Sandbox.snapshot(of: iCloud.managedModelsURL) == accounts)
        }
    }

    @Test
    func `the account that was changed last wins when sync is turned on`() throws {
        try Sandbox.with("fdmm-merge") { sandbox in
            let local = try Self.area(sandbox), iCloud = try Self.area(sandbox, iCloud: true)
            let old = Accounts.file(email: "old@example.invalid", modifiedMs: Accounts.creationMs + 1000)
            let new = Accounts.file(id: old.objectId, email: "new@example.invalid", modifiedMs: Accounts.creationMs + 2000)
            try SmallFileStore.save(new, in: local)
            try SmallFileStore.save(old, in: iCloud)
            #expect(try DataAreaMerger.mergeLocalIntoICloud(local: local, icloud: iCloud).failedItems.isEmpty)
            #expect(SmallFileStore.loadAll(ManagedModelFile.self, in: iCloud).items == [new])
            #expect(Accounts.names(in: local).isEmpty)
        }
    }

    @Test(arguments: [true, false])
    func `turning sync on or off never puts an account in place of one a newer FlowDown wrote`(isNewerInICloud: Bool) throws {
        try Sandbox.with("fdmm-switch-newer") { sandbox in
            let local = try Self.area(sandbox), iCloud = try Self.area(sandbox, iCloud: true)
            let file = Accounts.file(), later = Accounts.file(id: file.objectId, modifiedMs: Accounts.creationMs + 5000)
            let (newerSide, otherSide) = isNewerInICloud ? (iCloud, local) : (local, iCloud)
            try Accounts.ofNewerVersion(file).write(to: Accounts.url(file.objectId, in: newerSide))
            try SmallFileStore.save(later, in: otherSide)
            let before = [local, iCloud].map { Sandbox.snapshot(of: $0.managedModelsURL) }

            _ = try DataAreaMerger.mergeLocalIntoICloud(local: local, icloud: iCloud)
            #expect([local, iCloud].map { Sandbox.snapshot(of: $0.managedModelsURL) } == before)
            _ = try DataAreaMerger.copyICloudToLocal(icloud: iCloud, local: local)
            #expect([local, iCloud].map { Sandbox.snapshot(of: $0.managedModelsURL) } == before)
        }
    }

    // MARK: Not on This Device Yet, and Written by Another One

    @Test
    func `an account that is still in iCloud is asked for`() throws {
        try Sandbox.with("fdmm-download") { sandbox in
            let downloads = DataAreaNotes<String>()
            let area = try Self.area(sandbox, iCloud: true, downloads: downloads)
            let id = UUID().uuidString, name = "\(id).fdmm"
            let placeholder = try F.placeholder(for: Accounts.url(id, in: area))
            #expect(SmallFileStore.loadAll(ManagedModelFile.self, in: area) == .init(downloadingFiles: [name]))
            #expect(downloads.all == [name])
            #expect(SmallFileStore.requestBoundedDownloads(in: area, limit: 5).downloadRequestsIssued == 1)
            #expect(downloads.all == [name, name])

            let predicate = try #require(UbiquitousSmallFileScanner(area: area).makeMetadataQuery().predicate)
            #expect(predicate.evaluate(with: [NSMetadataItemFSNameKey: name]))
            #expect(predicate.evaluate(with: [NSMetadataItemFSNameKey: placeholder.lastPathComponent]))
            var tracker = UbiquitousSmallFileScanner.DeltaTracker(area: area)
            let marker = Accounts.markerURL("gone", in: area)
            let update = tracker.applyFull([
                .init(url: placeholder, downloadingStatus: NSMetadataUbiquitousItemDownloadingStatusNotDownloaded),
                .init(url: marker, downloadingStatus: NSMetadataUbiquitousItemDownloadingStatusCurrent),
            ])
            #expect(update.affectedKinds == [.managedModel] && update.notDownloadedURLs.map(\.lastPathComponent) == [name])
        }
    }

    @Test
    func `an account another device wrote is noticed`() async throws {
        try await Sandbox.withAsync("fdmm-watch") { sandbox in
            let area = try Self.area(sandbox)
            let seen = OSAllocatedUnfairLock<Set<SmallFileKind>>(initialState: [])
            let scanner = LocalSmallFileScanner(area: area)
            scanner.start { kinds in seen.withLock { $0.formUnion(kinds) } }
            await DataAreaFilePresenterRegistry.waitForPendingOperationsAsync()
            let file = Accounts.file()
            try await ConvTest.runOffMain { try DataAreaFiles.writeSmallFile(file.encode(), to: Accounts.url(file.objectId, in: area)) }
            try? await ConvTest.waitUntil(timeout: .seconds(20)) { !seen.withLock { $0.isEmpty } }
            await scanner.stopAndWaitAsync()
            #expect(seen.withLock { $0 } == [.managedModel])
        }
    }

    @Test
    func `what is to be erased names the accounts`() throws {
        try Sandbox.with("fdmm-erase-record") { sandbox in
            let area = try Self.area(sandbox)
            let file = Accounts.file()
            try SmallFileStore.save(file, in: area)
            let record = EraseRecord.everything(in: area, token: nil, erasedAt: 1, listed: [], alsoSmallFiles: [], localModels: [])
            #expect(record.rest?.smallFiles == ["\(file.objectId).fdmm"])
            let url = Accounts.url(file.objectId, in: area)
            #expect(!EraseRecord.wasChanged(.managedModel, at: url, after: file.effectiveModifiedMs))
            #expect(EraseRecord.wasChanged(.managedModel, at: url, after: file.effectiveModifiedMs - 1))
        }
    }
}
