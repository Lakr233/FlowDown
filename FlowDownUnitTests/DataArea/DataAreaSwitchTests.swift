import CloudKit
import Combine
@preconcurrency @testable import FlowDown
import Foundation
import os
@testable import Storage
import Testing

/// Step 3, commit 6 (Storage & sync-status tests):
/// - Account-change detection via archived ubiquity token unarchived + `isEqual` (Ato 5711 item 2), preserving `identity`
///   and `Index/<identity>/` across OS-upgrade token re-archiving.
/// - Two-area merger (`DataAreaMerger`): Local -> iCloud (union conversations + attachments, small files, symmetric
///   deletion markers both ways, table 2.13 post-delete reply resurrection, `.icloud` placeholders, idempotence,
///   read-only destination); iCloud -> Local (zero bytes modified in iCloud, `LocalData/` remains backed up).
/// - Live sync status & quota detection (`DataAreaSyncStatusMonitor` + `DataAreaStorageQuotaTracker` +
///   `UbiquitousMetadataPackageScanner` uploading quota errors + write quota errors + `iCloudDriveDisabled` probe).
/// - Ato 5795's two commit 5.1 non-blocking edge cases (`purgeReadiness` / `shouldDeferDefaultModelReset` using only
///   `remoteDeletedIds`, and `ModelManager.importCloudModel(at:)` throwing `DataAreaError.readOnly` on read-only areas).
/// Every data-area test ends with `DataAreaSandbox.finish`.
@Suite(.serialized, .globalAppState)
struct DataAreaSwitchTests {
    typealias F = DataAreaFixtures
    typealias Sandbox = DataAreaSandbox

    /// Custom `NSCoding` token whose `isEqual(_:)` depends only on `accountId`, while `archiveSalt` varies across
    /// archives to simulate an OS upgrade changing `NSKeyedArchiver` byte output for the same iCloud account.
    @objc(FDTestUbiquityIdentityToken)
    final class FakeUbiquityToken: NSObject, NSCoding, NSCopying {
        let accountId: String
        let archiveSalt: String

        init(accountId: String, archiveSalt: String) {
            self.accountId = accountId
            self.archiveSalt = archiveSalt
            super.init()
        }

        required init?(coder: NSCoder) {
            guard let accountId = coder.decodeObject(forKey: "accountId") as? String,
                  let archiveSalt = coder.decodeObject(forKey: "archiveSalt") as? String
            else { return nil }
            self.accountId = accountId
            self.archiveSalt = archiveSalt
            super.init()
        }

        func encode(with coder: NSCoder) {
            coder.encode(accountId, forKey: "accountId")
            coder.encode(archiveSalt, forKey: "archiveSalt")
        }

        func copy(with _: NSZone? = nil) -> Any {
            FakeUbiquityToken(accountId: accountId, archiveSalt: archiveSalt)
        }

        override func isEqual(_ object: Any?) -> Bool {
            guard let other = object as? FakeUbiquityToken else { return false }
            return accountId == other.accountId
        }

        override var hash: Int { accountId.hashValue }
    }

    private static func archive(_ object: Any) throws -> Data {
        try NSKeyedArchiver.archivedData(withRootObject: object, requiringSecureCoding: false)
    }

    private static func makeModelFile(
        id: String,
        name: String,
        modifiedMs: Int64,
        hasSecret: Bool = false,
    ) -> CloudModelFile {
        let date = Date(timeIntervalSince1970: TimeInterval(modifiedMs) / 1000)
        return CloudModelFile(
            objectId: id,
            deviceId: "dev",
            model_identifier: "test/\(name.lowercased())",
            model_list_endpoint: "",
            creation: date,
            modified: date,
            endpoint: "https://example.invalid/v1/chat/completions",
            name: name,
            modifiedMs: modifiedMs,
            hasSecret: hasSecret,
        )
    }

    private static func makeMCPFile(
        id: String,
        name: String,
        modifiedMs: Int64,
        hasSecret: Bool = false,
    ) -> MCPServerFile {
        let date = Date(timeIntervalSince1970: TimeInterval(modifiedMs) / 1000)
        return MCPServerFile(
            objectId: id,
            deviceId: "dev",
            name: name,
            endpoint: "https://mcp.invalid/\(id.lowercased())",
            creation: date,
            modified: date,
            modifiedMs: modifiedMs,
            hasSecret: hasSecret,
        )
    }

    private static func makeTemplateFile(
        id: UUID,
        name: String,
        prompt: String,
        modifiedMs: Int64,
        sortIndex: Int = 0,
    ) -> ChatTemplateFile {
        let date = Date(timeIntervalSince1970: TimeInterval(modifiedMs) / 1000)
        return ChatTemplateFile(
            id: id,
            name: name,
            avatar: Data([1, 2, 3]),
            prompt: prompt,
            inheritApplicationPrompt: true,
            deviceId: "dev",
            sortIndex: sortIndex,
            creation: date,
            modified: date,
            modifiedMs: modifiedMs,
        )
    }

    // MARK: 1. Account-Change Detection via Unarchived Token + isEqual (Ato 5711 item 2)

    @Test
    func `account change detection unarchives tokens with isEqual and preserves identity across OS upgrade re-archiving`() throws {
        let tokenAv1 = try Self.archive(FakeUbiquityToken(accountId: "apple-account-1", archiveSalt: "ios-18"))
        let tokenAv2 = try Self.archive(FakeUbiquityToken(accountId: "apple-account-1", archiveSalt: "ios-19-rearchived"))
        let tokenB = try Self.archive(FakeUbiquityToken(accountId: "apple-account-2", archiveSalt: "ios-19-rearchived"))

        #expect(tokenAv1 != tokenAv2, "simulated OS upgrade produces distinct archived bytes")
        #expect(DataAreaChooser.identity(token: tokenAv1) != DataAreaChooser.identity(token: tokenAv2))
        #expect(DataAreaAccountIdentity.tokensEqual(tokenAv1, tokenAv2) == true)
        #expect(DataAreaAccountIdentity.tokensEqual(tokenAv1, tokenB) == false)
        #expect(DataAreaAccountIdentity.tokensEqual(nil, nil) == true)
        #expect(DataAreaAccountIdentity.tokensEqual(tokenAv1, nil) == false)

        // Verify Foundation tokens (`NSString`, `NSData`, `NSUUID`) also compare cleanly via unarchived `isEqual`.
        let uuid = UUID()
        #expect(DataAreaAccountIdentity.tokensEqual(try Self.archive(uuid as NSUUID), try Self.archive(uuid as NSUUID)))
        #expect(DataAreaAccountIdentity.tokensEqual(try Self.archive("acct" as NSString), try Self.archive("acct" as NSString)))
        #expect(!DataAreaAccountIdentity.tokensEqual(try Self.archive("acct-1" as NSString), try Self.archive("acct-2" as NSString)))

        // Synthetic non-archive raw bytes fall back to byte equality cleanly without throwing.
        #expect(DataAreaAccountIdentity.tokensEqual(Sandbox.tokenA, Sandbox.tokenA) == true)
        #expect(DataAreaAccountIdentity.tokensEqual(Sandbox.tokenA, Sandbox.tokenB) == false)

        try Sandbox.with("account-token-isequal") { sandbox in
            let first = try sandbox.setup(sandbox.environment(iCloud: true, token: tokenAv1, syncEnabled: true))
            let originalIdentity = first.area.identity
            let originalIndexURL = sandbox.directories.indexFileURL(forIdentity: originalIdentity)
            #expect(first.rootChange == nil)
            #expect(first.state.ubiquityIdentityToken == tokenAv1)

            // Reopen after OS upgrade re-archived the SAME account token into different bytes:
            // must be treated as the SAME account, keep `originalIdentity` (no index rebuild!), and refresh token bytes.
            let upgraded = try sandbox.setup(sandbox.environment(iCloud: true, token: tokenAv2, syncEnabled: true))
            #expect(upgraded.rootChange == nil, "equal unarchived token must not emit rootChange")
            #expect(upgraded.area.identity == originalIdentity, "identity folder is preserved across OS upgrade")
            #expect(upgraded.state.identity == originalIdentity)
            #expect(upgraded.state.ubiquityIdentityToken == tokenAv2)
            #expect(sandbox.directories.indexFileURL(forIdentity: upgraded.area.identity) == originalIndexURL)

            let persisted = try JSONDecoder().decode(DataAreaState.self, from: Data(contentsOf: sandbox.directories.state))
            #expect(persisted.identity == originalIdentity)
            #expect(persisted.ubiquityIdentityToken == tokenAv2)

            // Different iCloud account token emits `rootChange` and switches identity/index folder.
            let switchedAccount = try sandbox.setup(sandbox.environment(iCloud: true, token: tokenB, syncEnabled: true))
            #expect(switchedAccount.rootChange != nil)
            #expect(switchedAccount.area.identity != originalIdentity)
            #expect(sandbox.directories.indexFileURL(forIdentity: switchedAccount.area.identity) != originalIndexURL)

            // Sign-out switches to local and emits `rootChange`.
            let signedOut = try sandbox.setup(sandbox.environment(iCloud: false, syncEnabled: true))
            #expect(signedOut.rootChange != nil)
            #expect(signedOut.area.kind == .local && signedOut.area.identity == LocalDataArea.identity)

            // Legacy `state.json` without `ubiquityIdentityToken` decodes backward-compatibly.
            let legacyJSON = #"{"formatVersion":1,"identity":"\#(switchedAccount.area.identity)","kind":"icloud"}"#
            try Data(legacyJSON.utf8).write(to: sandbox.directories.state, options: .atomic)
            let fromLegacy = try sandbox.setup(sandbox.environment(iCloud: true, token: tokenB, syncEnabled: true))
            #expect(fromLegacy.rootChange == nil)
            #expect(fromLegacy.state.ubiquityIdentityToken == tokenB)
        }
    }

    // MARK: 2. Local -> iCloud Merge (Table 8 + Ato 2.M.2 + Table 2.13)

    @Test
    func `local to iCloud merge merges conversations, small files, and deletion markers both ways while respecting placeholders and read-only`() throws {
        try Sandbox.with("merge-local-to-icloud") { sandbox in
            let localSetup = try sandbox.setup(sandbox.environment(iCloud: false, syncEnabled: false))
            let local = localSetup.area

            let downloads = DataAreaNotes<String>()
            let versions = FakeVersionProvider()
            let icloudRoot = sandbox.container.appendingPathComponent("FlowDown", isDirectory: true)
            let icloud = ICloudDataArea(
                rootURL: icloudRoot,
                identity: DataAreaChooser.identity(token: Sandbox.tokenA),
                versions: versions,
                download: { downloads.add($0.lastPathComponent) },
            )
            sandbox.register(icloud)
            _ = DataAreaFormat.prepare(icloud, downloadWait: 0)
            for folder in [icloud.conversationsURL, icloud.deletedURL, icloud.modelsURL, icloud.mcpURL, icloud.templatesURL] {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            }

            // 1. Conversation present on both sides with disjoint records and attachments + conflict version on iCloud.
            let sharedConvId = F.newId()
            let sharedMs = F.creationMs + 1000
            let localSharedPkg = try F.package(
                id: sharedConvId,
                entries: ["base", "local-reply"],
                attachments: ["local-att.txt": Data("from-local".utf8)],
                root: local.conversationsURL,
                creationMs: sharedMs,
            )
            let icloudSharedPkg = try F.package(
                id: sharedConvId,
                entries: ["base", "icloud-reply"],
                attachments: ["icloud-att.txt": Data("from-icloud".utf8)],
                root: icloud.conversationsURL,
                creationMs: sharedMs,
            )
            let conflictFile = sandbox.folder.appendingPathComponent("conflict.jsonl")
            try F.jsonl(id: sharedConvId, entries: ["base", "conflict-reply"], creationMs: sharedMs).write(to: conflictFile)
            versions.add(
                DataAreaConflictVersion(id: "v1", url: conflictFile, modificationDate: Date(), savingComputer: "OtherMac"),
                of: ConversationPackage.jsonlURL(package: icloudSharedPkg),
            )

            // 2. Local-only conversation copied into iCloud.
            let localOnlyConvId = F.newId()
            let localOnlyPkg = try F.package(
                id: localOnlyConvId,
                entries: ["l1"],
                root: local.conversationsURL,
                creationMs: F.creationMs + 2000,
            )

            // 3. Conversation deleted on Local while sync was off -> must delete iCloud copy and NOT resurrect!
            let deletedOnLocalId = F.newId()
            let deletedOnLocalMs = F.creationMs + 3000
            let icloudDeletedOnLocalPkg = try F.package(
                id: deletedOnLocalId,
                entries: ["old-msg"],
                root: icloud.conversationsURL,
                creationMs: deletedOnLocalMs,
            )
            try ConversationDeletion.writeMarker(
                at: ConversationDeletion.markerURL(root: local.conversationsURL, conversationId: deletedOnLocalId),
                deletedAt: deletedOnLocalMs + 50_000,
            )

            // 4. Conversation deleted on Local at t1, but iCloud has a reply AFTER t1 (table 2.13) -> stays & clears BOTH markers!
            let resurrectedICloudId = F.newId()
            let resICloudMs = F.creationMs + 4000
            let icloudResPkg = try F.package(
                id: resurrectedICloudId,
                entries: ["early"],
                root: icloud.conversationsURL,
                creationMs: resICloudMs,
            )
            let icloudResJsonl = ConversationPackage.jsonlURL(package: icloudResPkg)
            let newerReply = F.entry("newer-icloud-reply", parent: "early", ms: resICloudMs + 90_000)
            try DataAreaFiles.append(newerReply, to: icloudResJsonl)
            try ConversationDeletion.writeMarker(
                at: ConversationDeletion.markerURL(root: local.conversationsURL, conversationId: resurrectedICloudId),
                deletedAt: resICloudMs + 10_000,
            )

            // 5. Conversation deleted on iCloud at t1, but Local has a reply AFTER t1 (table 2.13) -> resurrects & merges into iCloud!
            let resurrectedLocalId = F.newId()
            let resLocalMs = F.creationMs + 5000
            let localResPkg = try F.package(
                id: resurrectedLocalId,
                entries: ["early-local"],
                root: local.conversationsURL,
                creationMs: resLocalMs,
            )
            try DataAreaFiles.append(
                F.entry("newer-local-reply", parent: "early-local", ms: resLocalMs + 80_000),
                to: ConversationPackage.jsonlURL(package: localResPkg),
            )
            try ConversationDeletion.writeMarker(
                at: ConversationDeletion.markerURL(root: icloud.conversationsURL, conversationId: resurrectedLocalId),
                deletedAt: resLocalMs + 10_000,
            )

            // 6. Conversation whose target in iCloud is an undownloaded `.icloud` placeholder -> leave local & placeholder intact!
            let placeholderConvId = F.newId()
            let placeholderMs = F.creationMs + 6000
            let localPlaceholderPkg = try F.package(
                id: placeholderConvId,
                entries: ["pending-merge"],
                root: local.conversationsURL,
                creationMs: placeholderMs,
            )
            let placeholderRelPath = try #require(FDConvStore.relativePath(ofPackage: localPlaceholderPkg, root: local.conversationsURL))
            let icloudPlaceholderURL = try F.placeholder(for: icloud.conversationsURL.appendingPathComponent(placeholderRelPath, isDirectory: true))

            // 7. Small files: convergent merge (`effectiveModifiedMs`), local-only copy, and tombstone-wins deletes!
            let convergedModelId = UUID().uuidString
            try SmallFileStore.save(Self.makeModelFile(id: convergedModelId, name: "Newer Local", modifiedMs: 2_000_000), in: local)
            try SmallFileStore.save(Self.makeModelFile(id: convergedModelId, name: "Older iCloud", modifiedMs: 1_000_000), in: icloud)

            let deletedModelId = UUID().uuidString
            try SmallFileStore.save(Self.makeModelFile(id: deletedModelId, name: "Deleted On Local", modifiedMs: 5_000_000), in: icloud)
            try SmallFileStore.delete(id: deletedModelId, kind: .model, in: local)

            let deletedMCPId = UUID().uuidString
            try SmallFileStore.save(Self.makeMCPFile(id: deletedMCPId, name: "Deleted MCP", modifiedMs: 5_000_000), in: icloud)
            try SmallFileStore.delete(id: deletedMCPId, kind: .mcp, in: local)

            let deletedTemplateId = UUID()
            try SmallFileStore.save(Self.makeTemplateFile(id: deletedTemplateId, name: "Deleted Template", prompt: "p", modifiedMs: 5_000_000), in: icloud)
            try SmallFileStore.delete(id: deletedTemplateId.uuidString, kind: .template, in: local)

            let localOnlyTemplateId = UUID()
            try SmallFileStore.save(Self.makeTemplateFile(id: localOnlyTemplateId, name: "Local Template", prompt: "hi", modifiedMs: 3_000_000), in: local)

            let placeholderModelId = UUID().uuidString
            try SmallFileStore.save(Self.makeModelFile(id: placeholderModelId, name: "Local Waiting Model", modifiedMs: 3_000_000), in: local)
            let icloudPlaceholderModel = try F.placeholder(for: SmallFileKind.model.fileURL(in: icloud, id: placeholderModelId))

            // Execute Mode A merge!
            let report = try DataAreaMerger.mergeLocalIntoICloud(local: local, icloud: icloud)
            #expect(!report.destinationReadOnly)
            #expect(report.failedItems.isEmpty)

            // Verify merged shared conversation has union of local + iCloud + conflict records AND both attachments.
            let mergedShared = ConversationFileContents.parse(try Data(contentsOf: ConversationPackage.jsonlURL(package: icloudSharedPkg)))
            #expect(Set(mergedShared.lines.compactMap(\.id)) == ["base", "local-reply", "icloud-reply", "conflict-reply"])
            #expect(try Data(contentsOf: ConversationPackage.attachmentURL(package: icloudSharedPkg, fileName: "local-att.txt")) == Data("from-local".utf8))
            #expect(try Data(contentsOf: ConversationPackage.attachmentURL(package: icloudSharedPkg, fileName: "icloud-att.txt")) == Data("from-icloud".utf8))
            #expect(!F.exists(localSharedPkg), "transferred local package cleaned up")

            // Verify local-only conversation moved into iCloud.
            let localOnlyRel = try #require(FDConvStore.relativePath(ofPackage: localOnlyPkg, root: local.conversationsURL))
            #expect(F.exists(icloud.conversationsURL.appendingPathComponent(localOnlyRel, isDirectory: true)))
            #expect(!F.exists(localOnlyPkg))

            // Verify conversation deleted on Local deleted the iCloud package and kept markers on both sides.
            #expect(!F.exists(icloudDeletedOnLocalPkg))
            #expect(F.exists(ConversationDeletion.markerURL(root: icloud.conversationsURL, conversationId: deletedOnLocalId)))
            #expect(F.exists(ConversationDeletion.markerURL(root: local.conversationsURL, conversationId: deletedOnLocalId)))

            // Verify table 2.13 resurrection in BOTH directions!
            #expect(F.exists(icloudResPkg))
            #expect(!F.exists(ConversationDeletion.markerURL(root: icloud.conversationsURL, conversationId: resurrectedICloudId)))
            #expect(!F.exists(ConversationDeletion.markerURL(root: local.conversationsURL, conversationId: resurrectedICloudId)))

            let localResRel = try #require(FDConvStore.relativePath(ofPackage: localResPkg, root: local.conversationsURL))
            #expect(F.exists(icloud.conversationsURL.appendingPathComponent(localResRel, isDirectory: true)))
            #expect(!F.exists(ConversationDeletion.markerURL(root: icloud.conversationsURL, conversationId: resurrectedLocalId)))
            #expect(!F.exists(ConversationDeletion.markerURL(root: local.conversationsURL, conversationId: resurrectedLocalId)))

            // Verify `.icloud` placeholders were NEVER deleted, triggered downloads, and left local copies safe.
            #expect(F.exists(icloudPlaceholderURL))
            #expect(F.exists(localPlaceholderPkg))
            #expect(F.exists(icloudPlaceholderModel))
            #expect(F.exists(SmallFileKind.model.fileURL(in: local, id: placeholderModelId)))
            #expect(report.waitingForDownload.contains(placeholderRelPath))
            #expect(report.waitingForDownload.contains("Models/\(placeholderModelId).fdmodel"))
            #expect(downloads.all.contains(localPlaceholderPkg.lastPathComponent))
            #expect(downloads.all.contains("\(placeholderModelId).fdmodel"))

            // Verify small files converged and tombstones deleted iCloud files.
            #expect(SmallFileStore.loadOne(CloudModelFile.self, id: convergedModelId, in: icloud)?.name == "Newer Local")
            #expect(!F.exists(SmallFileKind.model.fileURL(in: local, id: convergedModelId)))
            #expect(SmallFileStore.loadOne(ChatTemplateFile.self, id: localOnlyTemplateId.uuidString, in: icloud)?.name == "Local Template")
            #expect(!F.exists(SmallFileKind.model.fileURL(in: icloud, id: deletedModelId)))
            #expect(!F.exists(SmallFileKind.mcp.fileURL(in: icloud, id: deletedMCPId)))
            #expect(!F.exists(SmallFileKind.template.fileURL(in: icloud, id: deletedTemplateId.uuidString)))

            // Repeating the merge is idempotent (only the still-placeholder items remain waiting).
            let second = try DataAreaMerger.mergeLocalIntoICloud(local: local, icloud: icloud)
            #expect(second.conversationsCopied == 0 && second.conversationsMerged == 0)
            #expect(second.smallFilesCopied == 0 && second.smallFilesMerged == 0)
            #expect(second.conversationMarkersWritten == 0 && second.smallFileMarkersWritten == 0)

            // Read-only iCloud destination refuses writes and leaves both sides untouched.
            try Data(#"{"version":99}"#.utf8).write(to: icloud.formatURL, options: .atomic)
            _ = DataAreaFormat.prepare(icloud, downloadWait: 0)
            #expect(icloud.access == .readOnly(formatVersion: 99))
            let newLocalId = F.newId()
            _ = try F.package(id: newLocalId, entries: ["ro-test"], root: local.conversationsURL, creationMs: F.creationMs + 9000)
            let localBeforeRO = Sandbox.snapshot(of: local.rootURL)
            let icloudBeforeRO = Sandbox.snapshot(of: icloud.rootURL)
            let roReport = try DataAreaMerger.mergeLocalIntoICloud(local: local, icloud: icloud)
            #expect(roReport.destinationReadOnly == true)
            #expect(Sandbox.snapshot(of: local.rootURL) == localBeforeRO)
            #expect(Sandbox.snapshot(of: icloud.rootURL) == icloudBeforeRO)
        }
    }

    // MARK: 3. iCloud -> Local Copy (Table 8 + Ato Question 3)

    @Test
    func `iCloud to local copy preserves iCloud untouched and keeps LocalData backed up`() throws {
        try Sandbox.with("copy-icloud-to-local") { sandbox in
            let downloads = DataAreaNotes<String>()
            let versions = FakeVersionProvider()
            let icloudRoot = sandbox.container.appendingPathComponent("FlowDown", isDirectory: true)
            let icloud = ICloudDataArea(
                rootURL: icloudRoot,
                identity: DataAreaChooser.identity(token: Sandbox.tokenA),
                versions: versions,
                download: { downloads.add($0.lastPathComponent) },
            )
            sandbox.register(icloud)
            _ = DataAreaFormat.prepare(icloud, downloadWait: 0)
            for folder in [icloud.conversationsURL, icloud.deletedURL, icloud.modelsURL, icloud.mcpURL, icloud.templatesURL] {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            }

            let localSetup = try sandbox.setup(sandbox.environment(iCloud: false, syncEnabled: false))
            let local = localSetup.area

            // Seed iCloud with a conversation + attachment + conflict version, a placeholder conversation, small files,
            // and deletion markers for a stale local conversation and small file.
            let convId = F.newId()
            let convMs = F.creationMs + 10_000
            let icloudPkg = try F.package(
                id: convId,
                entries: ["ic-1"],
                attachments: ["pic.png": Data([0x89, 0x50, 0x4E, 0x47])],
                root: icloud.conversationsURL,
                creationMs: convMs,
            )
            let conflictFile = sandbox.folder.appendingPathComponent("ic-conflict.jsonl")
            try F.jsonl(id: convId, entries: ["ic-1", "ic-conflict-2"], creationMs: convMs).write(to: conflictFile)
            versions.add(
                DataAreaConflictVersion(id: "ic-v1", url: conflictFile, modificationDate: Date(), savingComputer: "iPad"),
                of: ConversationPackage.jsonlURL(package: icloudPkg),
            )

            let placeholderConvId = F.newId()
            let placeholderRel = ConversationPackage.relativePath(conversationId: placeholderConvId, creationMilliseconds: F.creationMs + 11_000)
            _ = try F.placeholder(for: icloud.conversationsURL.appendingPathComponent(placeholderRel, isDirectory: true))

            let deletedConvId = F.newId()
            let staleLocalPkg = try F.package(id: deletedConvId, entries: ["stale"], root: local.conversationsURL, creationMs: F.creationMs + 12_000)
            try ConversationDeletion.writeMarker(
                at: ConversationDeletion.markerURL(root: icloud.conversationsURL, conversationId: deletedConvId),
                deletedAt: F.creationMs + 50_000,
            )

            let modelId = UUID().uuidString
            try SmallFileStore.save(Self.makeModelFile(id: modelId, name: "iCloud Model", modifiedMs: 2_000_000), in: icloud)
            let mcpId = UUID().uuidString
            try SmallFileStore.save(Self.makeMCPFile(id: mcpId, name: "iCloud MCP", modifiedMs: 2_000_000), in: icloud)
            let templateId = UUID()
            try SmallFileStore.save(Self.makeTemplateFile(id: templateId, name: "iCloud Template", prompt: "hello", modifiedMs: 2_000_000), in: icloud)

            let deletedModelId = UUID().uuidString
            try SmallFileStore.save(Self.makeModelFile(id: deletedModelId, name: "Stale Local Model", modifiedMs: 1_000_000), in: local)
            try DataAreaFiles.writeSmallFile(Data(), to: SmallFileKind.model.markerURL(in: icloud, id: deletedModelId))

            let icloudSnapshotBefore = Sandbox.snapshot(of: icloud.rootURL)

            let report = try DataAreaMerger.copyICloudToLocal(icloud: icloud, local: local)
            #expect(!report.destinationReadOnly)
            #expect(report.conversationsCopied == 1)
            #expect(report.smallFilesCopied == 3)
            #expect(report.waitingForDownload.contains(placeholderRel))
            #expect(downloads.all.contains(URL(fileURLWithPath: placeholderRel).lastPathComponent))

            // Verify ZERO bytes modified or deleted in iCloud (including conflict versions untouched)!
            #expect(Sandbox.snapshot(of: icloud.rootURL) == icloudSnapshotBefore, "iCloud data area must stay 100% untouched")
            #expect(versions.conflictVersions(of: ConversationPackage.jsonlURL(package: icloudPkg)).count == 1)

            // Verify local received merged conversation (including read-only conflict version), attachments, small files,
            // and cleaned stale deleted items.
            let convRel = try #require(FDConvStore.relativePath(ofPackage: icloudPkg, root: icloud.conversationsURL))
            let localCopiedPkg = local.conversationsURL.appendingPathComponent(convRel, isDirectory: true)
            let localParsed = ConversationFileContents.parse(try Data(contentsOf: ConversationPackage.jsonlURL(package: localCopiedPkg)))
            #expect(Set(localParsed.lines.compactMap(\.id)) == ["ic-1", "ic-conflict-2"])
            #expect(try Data(contentsOf: ConversationPackage.attachmentURL(package: localCopiedPkg, fileName: "pic.png")) == Data([0x89, 0x50, 0x4E, 0x47]))
            #expect(!F.exists(staleLocalPkg))
            #expect(SmallFileStore.loadOne(CloudModelFile.self, id: modelId, in: local)?.name == "iCloud Model")
            #expect(SmallFileStore.loadOne(MCPServerFile.self, id: mcpId, in: local)?.name == "iCloud MCP")
            #expect(SmallFileStore.loadOne(ChatTemplateFile.self, id: templateId.uuidString, in: local)?.name == "iCloud Template")
            #expect(!F.exists(SmallFileKind.model.fileURL(in: local, id: deletedModelId)))

            // Ato question 3: `LocalData/` MUST remain backed up; only `Index/` is excluded!
            #expect(try F.isExcludedFromBackup(sandbox.directories.localData) == false)
            #expect(try F.isExcludedFromBackup(sandbox.directories.index) == true)
        }
    }

    // MARK: 4. Live Sync Status & Quota Detection (Ato 5711 item 3 + Table 2)

    @Test @MainActor
    func `sync status monitor and quota tracker distinguish every status state and unreadable count`() async throws {
        try await Sandbox.withAsync("sync-status-quota") { sandbox in
            let tracker = DataAreaStorageQuotaTracker()
            let monitor = DataAreaSyncStatusMonitor.shared
            defer {
                monitor.resetForTesting()
                tracker.reset()
            }
            monitor.quotaTracker = tracker
            monitor.downloadingCountProvider = { 0 }
            monitor.unreadableSummaryProvider = { .empty }

            let iCloudSetup = try sandbox.setup(sandbox.environment(iCloud: true, syncEnabled: true))
            let icloudArea = iCloudSetup.area
            let localArea = LocalDataArea(rootURL: sandbox.directories.localData, versions: FakeVersionProvider())

            // 1. Sync off -> `.syncOff`
            monitor.syncEnabledProvider = { false }
            monitor.activeAreaProvider = { localArea }
            monitor.environmentProvider = { sync in sandbox.environment(iCloud: true, syncEnabled: sync) }
            #expect(await monitor.refreshNow() == .syncOff)

            // 2. Switching -> `.switching`
            monitor.setSwitching(true)
            #expect(monitor.status.value == .switching)
            monitor.setSwitching(false)

            // 3. Not signed in (token nil, CKAccountStatus .noAccount) -> `.notSignedIn`
            monitor.syncEnabledProvider = { true }
            monitor.activeAreaProvider = { localArea }
            monitor.environmentProvider = { _ in DataAreaEnvironment(ubiquityContainer: nil, ubiquityIdentityToken: nil, syncEnabled: true, isDebug: false) }
            monitor.accountStatusProbe = { .noAccount }
            #expect(await monitor.refreshNow() == .notSignedIn)

            // 4a. iCloud Drive disabled (token present, ubiquityContainer nil) -> `.iCloudDriveDisabled`
            monitor.environmentProvider = { _ in DataAreaEnvironment(ubiquityContainer: nil, ubiquityIdentityToken: Sandbox.tokenA, syncEnabled: true, isDebug: false) }
            monitor.accountStatusProbe = { .noAccount }
            #expect(await monitor.refreshNow() == .iCloudDriveDisabled)

            // 4b. iCloud Drive disabled (token nil, CKContainer.accountStatus == .available) -> `.iCloudDriveDisabled` (Ato 5711 item 3)
            monitor.environmentProvider = { _ in DataAreaEnvironment(ubiquityContainer: nil, ubiquityIdentityToken: nil, syncEnabled: true, isDebug: false) }
            monitor.accountStatusProbe = { .available }
            #expect(await monitor.refreshNow() == .iCloudDriveDisabled)

            // 5. Healthy active iCloud area -> `.synced`
            monitor.activeAreaProvider = { icloudArea }
            monitor.environmentProvider = { _ in sandbox.environment(iCloud: true, syncEnabled: true) }
            #expect(await monitor.refreshNow() == .synced)

            // 6. Active downloads -> `.downloading(count:)`
            monitor.downloadingCountProvider = { 3 }
            #expect(await monitor.refreshNow() == .downloading(count: 3))
            monitor.downloadingCountProvider = { 0 }

            // 7a. Storage full via `NSMetadataQuery` uploading quota error (4355) -> `.storageFull`
            let quotaErr = NSError(
                domain: NSCocoaErrorDomain,
                code: CocoaError.ubiquitousFileNotUploadedDueToQuota.rawValue,
            )
            let pkgURL = icloudArea.conversationsURL.appendingPathComponent("2026-12/2026-12-15/08-04-27-a1b2c3d4.fdconv/conversation.jsonl")
            let discovery = UbiquitousMetadataPackageScanner.discovery(
                from: [
                    UbiquitousMetadataPackageScanner.MetadataItemSnapshot(
                        url: pkgURL,
                        downloadingStatus: NSMetadataUbiquitousItemDownloadingStatusCurrent,
                        uploadingError: quotaErr,
                    ),
                ],
                conversationsURL: icloudArea.conversationsURL,
                deletedURL: icloudArea.deletedURL,
            )
            #expect(discovery.hasStorageQuotaError == true)
            tracker.updateMetadataQuotaStatus(hasQuotaError: discovery.hasStorageQuotaError, forAreaRoot: icloudArea.rootURL)
            #expect(await monitor.refreshNow() == .storageFull)

            // Subsequent clean metadata scan clears quota error back to `.synced`.
            tracker.updateMetadataQuotaStatus(hasQuotaError: false, forAreaRoot: icloudArea.rootURL, clearWriteErrors: true)
            #expect(await monitor.refreshNow() == .synced)

            // 7b. Storage full via coordinated write out-of-space error (640 / underlying ENOSPC) -> `.storageFull`
            let writeQuotaErr = NSError(
                domain: NSCocoaErrorDomain,
                code: CocoaError.fileWriteOutOfSpace.rawValue,
                userInfo: [NSUnderlyingErrorKey: POSIXError(.ENOSPC)],
            )
            #expect(DataAreaStorageQuotaError.isQuotaError(writeQuotaErr))
            tracker.recordWriteError(writeQuotaErr, for: icloudArea.formatURL)
            #expect(await monitor.refreshNow() == .storageFull)
            tracker.recordWriteSuccess(for: icloudArea.formatURL)
            #expect(await monitor.refreshNow() == .synced)

            // 8. Read-only newer format -> `.readOnlyNewerFormat`
            icloudArea.access = .readOnly(formatVersion: 99)
            #expect(await monitor.refreshNow() == .readOnlyNewerFormat(version: 99))
            icloudArea.access = .readWrite

            // 9. Unreadable summary across all 4 categories + zero middle-dot check across every status string!
            let summary = DataAreaUnreadableSummary(conversations: 1, models: 2, mcpServers: 1, templates: 3)
            monitor.unreadableSummaryProvider = { summary }
            _ = await monitor.refreshNow()
            #expect(monitor.unreadableSummary.value == summary)
            #expect(summary.totalCount == 7)
            #expect(!summary.localizedDescription.contains(" · ") && !summary.localizedDescription.contains("•"))

            let allStatuses: [DataAreaSyncStatus] = [
                .syncOff, .switching, .notSignedIn, .iCloudDriveDisabled,
                .readOnlyNewerFormat(version: 2), .storageFull, .downloading(count: 2), .synced,
            ]
            for s in allStatuses {
                #expect(!s.localizedValue.contains(" · ") && !s.localizedValue.contains("•"))
                #expect(!s.localizedDescription.contains(" · ") && !s.localizedDescription.contains("•"))
            }
        }
    }

    // MARK: 5. Ato 5795 Commit 5.1 Edge Cases

    @Test @MainActor
    func `ato 5795 edge cases use only remoteDeletedIds during partial load and throw readOnly on cloud model import`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        try await Sandbox.withAsync("ato-5795-edge-cases") { sandbox in
            let setup = try sandbox.setup(sandbox.environment(iCloud: false, syncEnabled: false))
            let area = setup.area

            // Edge case 1a: `MCPDataAreaBox.purgeReadiness` (`canFullPurge == false`) returns ONLY `remoteDeletedIds`,
            // NOT unconfirmed `localDeletedIds`.
            let mcpBox = MCPDataAreaBox()
            let areaPath = area.rootURL.standardizedFileURL.path
            mcpBox.adoptLoad(
                SmallFileLoadResult(
                    items: [],
                    deletedIds: ["confirmed-remote-deleted"],
                    unreadableFiles: [],
                    downloadingFiles: ["still-downloading.fdmcp"],
                ),
                areaRootPath: areaPath,
            )
            mcpBox.recordOptimisticDelete(id: "unconfirmed-local-delete", areaRootPath: areaPath)
            let readiness = mcpBox.purgeReadiness(forAreaPath: areaPath)
            #expect(readiness.canFullPurge == false)
            #expect(readiness.deletedLowerIds == ["confirmed-remote-deleted"])
            #expect(!readiness.deletedLowerIds.contains("unconfirmed-local-delete"))

            // Edge case 1b: `CloudModelDataAreaBox.shouldDeferDefaultModelReset` checks ONLY `remoteDeletedIds`.
            let modelBox = CloudModelDataAreaBox()
            modelBox.adoptLoad(
                SmallFileLoadResult(
                    items: [],
                    deletedIds: ["confirmed-deleted-model"],
                    unreadableFiles: [],
                    downloadingFiles: ["still-downloading.fdmodel"],
                ),
                areaRootPath: areaPath,
            )
            modelBox.recordOptimisticDelete(id: "unconfirmed-local-model", areaRootPath: areaPath)
            #expect(modelBox.shouldDeferDefaultModelReset(for: "confirmed-deleted-model", areaRootPath: areaPath) == false)
            #expect(modelBox.shouldDeferDefaultModelReset(for: "unconfirmed-local-model", areaRootPath: areaPath) == true)

            // Edge case 2: `ModelManager.importCloudModel(at:)` throws `DataAreaError.readOnly` on a read-only area.
            try Data(#"{"version":99}"#.utf8).write(to: area.formatURL, options: .atomic)
            _ = DataAreaFormat.prepare(area, downloadWait: 0)
            #expect(area.access == .readOnly(formatVersion: 99))

            let origRootSource = FDConvSession.packageRootSource
            let origSecrets = ModelManager.shared.secretStore
            let backend = FakeKeychainBackend()
            let secretStore = SecretStore(backend: backend)

            FDConvSession.packageRootSource = .init(resolve: { area.conversationsURL }, state: { .ready(area.conversationsURL) })
            await SmallFilesCoordinator.shared.activate(area: area, secretStore: secretStore)
            let cleanup: @MainActor () async -> Void = {
                await SmallFilesCoordinator.shared.deactivate()
                ModelManager.shared.secretStore = origSecrets
                FDConvSession.packageRootSource = origRootSource
                ModelManager.shared.cloudModels.send(ModelManager.shared.scanCloudModels())
            }

            let exportURL = sandbox.folder.appendingPathComponent("import-test.fdmodel")
            let sample = CloudModel(
                deviceId: "dev",
                model_identifier: "test/import-ro",
                endpoint: "https://ro-import.invalid/v1/chat/completions",
                token: "ro-import-token",
            )
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .xml
            try encoder.encode(sample).write(to: exportURL)

            let diskBefore = Sandbox.snapshot(of: area.rootURL)
            F.expectReadOnly("ModelManager.importCloudModel(at:)") {
                _ = try ModelManager.shared.importCloudModel(at: exportURL)
            }
            #expect(backend.writeCount == 0)
            #expect(Sandbox.snapshot(of: area.rootURL) == diskBefore)
            await cleanup()
        }
    }

    @Test
    func `DataAreaMerger preserves and merges files directories in both directions and tracks undownloaded user files`() throws {
        try Sandbox.with("merge-files-both-ways") { sandbox in
            let localSetup = try sandbox.setup(sandbox.environment(iCloud: false, syncEnabled: false))
            let local = localSetup.area
            let versions = FakeVersionProvider()
            let downloads = DataAreaNotes<String>()
            let icloudRoot = sandbox.container.appendingPathComponent("FlowDown", isDirectory: true)
            let icloud = ICloudDataArea(
                rootURL: icloudRoot,
                identity: DataAreaChooser.identity(token: Sandbox.tokenA),
                versions: versions,
                download: { downloads.add($0.lastPathComponent) },
            )
            sandbox.register(icloud)
            _ = DataAreaFormat.prepare(icloud, downloadWait: 0)
            try FileManager.default.createDirectory(at: icloud.conversationsURL, withIntermediateDirectories: true)

            let convId = F.newId()
            let ms = F.creationMs + 1000
            let localPkg = try F.package(id: convId, entries: ["m1", "local"], root: local.conversationsURL, creationMs: ms)
            let icloudPkg = try F.package(id: convId, entries: ["m1", "icloud"], root: icloud.conversationsURL, creationMs: ms)
            let localFiles = ConversationPackage.filesURL(package: localPkg)
            let icloudFiles = ConversationPackage.filesURL(package: icloudPkg)
            try FileManager.default.createDirectory(at: localFiles.appendingPathComponent("sub", isDirectory: true), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: icloudFiles, withIntermediateDirectories: true)
            try Data("from-local".utf8).write(to: localFiles.appendingPathComponent("shared.txt"))
            try Data("only-local".utf8).write(to: localFiles.appendingPathComponent("sub/local.csv"))
            try Data("from-icloud".utf8).write(to: icloudFiles.appendingPathComponent("shared.txt"))

            // Also test that an undownloaded file in a local package prevents deleting that local source package.
            let incompleteId = F.newId()
            let incompleteLocalPkg = try F.package(id: incompleteId, entries: ["x1"], root: local.conversationsURL, creationMs: ms + 2000)
            let incompleteFiles = ConversationPackage.filesURL(package: incompleteLocalPkg)
            try FileManager.default.createDirectory(at: incompleteFiles, withIntermediateDirectories: true)
            try Data("ready".utf8).write(to: incompleteFiles.appendingPathComponent("ready.txt"))
            _ = try F.placeholder(for: incompleteFiles.appendingPathComponent("pending.pdf"))

            // 1. Local -> iCloud
            let upReport = try DataAreaMerger.mergeLocalIntoICloud(local: local, icloud: icloud)
            #expect(upReport.waitingForDownload.contains { $0.hasSuffix("/files/pending.pdf") })
            #expect(F.exists(incompleteLocalPkg), "local source package must stay while a file in files/ is undownloaded")
            #expect(!F.exists(localPkg), "fully merged local package is removed")
            #expect(try Data(contentsOf: icloudFiles.appendingPathComponent("shared.txt")) == Data("from-icloud".utf8))
            #expect(try Data(contentsOf: icloudFiles.appendingPathComponent("shared (conflict).txt")) == Data("from-local".utf8))
            #expect(try Data(contentsOf: icloudFiles.appendingPathComponent("sub/local.csv")) == Data("only-local".utf8))

            // 2. iCloud -> Local (read-only on iCloud, including conflict version's files/ and undownloaded file tracking)
            let conflictPkg = sandbox.folder.appendingPathComponent("icloud-conflict.fdconv", isDirectory: true)
            try FileManager.default.copyItem(at: icloudPkg, to: conflictPkg)
            try Data("from-conflict-version".utf8).write(to: ConversationPackage.filesURL(package: conflictPkg).appendingPathComponent("conflict-only.txt"))
            versions.add(DataAreaConflictVersion(id: "cv1", url: conflictPkg, modificationDate: Date(), savingComputer: "Other"), of: icloudPkg)
            _ = try F.placeholder(for: icloudFiles.appendingPathComponent("cloud-only.bin"))

            let icloudBefore = Sandbox.snapshot(of: icloud.rootURL)
            let downReport = try DataAreaMerger.copyICloudToLocal(icloud: icloud, local: local)
            #expect(Sandbox.snapshot(of: icloud.rootURL) == icloudBefore, "copyICloudToLocal must never mutate iCloud")
            #expect(downReport.waitingForDownload.contains { $0.hasSuffix("/files/cloud-only.bin") })
            #expect(downloads.all.contains("cloud-only.bin"))
            #expect(try Data(contentsOf: localFiles.appendingPathComponent("shared.txt")) == Data("from-icloud".utf8))
            #expect(try Data(contentsOf: localFiles.appendingPathComponent("shared (conflict).txt")) == Data("from-local".utf8))
            #expect(try Data(contentsOf: localFiles.appendingPathComponent("sub/local.csv")) == Data("only-local".utf8))
            #expect(try Data(contentsOf: localFiles.appendingPathComponent("conflict-only.txt")) == Data("from-conflict-version".utf8))
        }
    }
}
