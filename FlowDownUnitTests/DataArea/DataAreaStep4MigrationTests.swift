import AppIntents
@testable import ChatClientKit
import Combine
@preconcurrency @testable import FlowDown
import Foundation
import OrderedCollections
import os
@testable import Storage
import Testing
import UIKit

/// WCDB Removal PR 1 (Step 4 closeout) tests covering all 8 migrated 6.0 callers:
/// 1. `ConversationManager` Cmd+K content search (`searchConversations`), `recentConversations`, `initialConversation`
///    via `ConversationIndex` (FTS5 + CJK/substring/punctuation-safe queries) + open-session freshness, zero main-thread disk waits.
/// 2. `ConversationArchive`, `ConversationToolsShared`, and `ScriptConversationAPI` (`FlowDown.listConversations`,
///    `FlowDown.searchConversations`, `FlowDown.readConversation` + attachments + `HiddenReplyFilter`) on 6.0 `.fdconv`.
/// 3. Shortcuts: `SearchConversationsIntent`, `FindConversationsIntent`, `GetLatestConversationDetailsIntent`,
///    `ContinueConversationIntent` (local model source), `ConversationQuery`, and `ShortcutUtilities` on 6.0 `.fdconv`.
/// 4. Settings `DataControlController`: hides `"Export Database"` and empty `"Database"` section in 6.0 while preserving 5.x.
/// 5. Unmigrated/failed legacy overlay coexistence + Phase 2 overlay retirement + 5.x switch-OFF regression.
/// Every data-area test ends with `DataAreaSandbox.finish`.
@Suite(.serialized, .globalAppState)
struct DataAreaStep4MigrationTests {
    typealias F = DataAreaFixtures
    typealias Sandbox = DataAreaSandbox

    private static func allLabels(in view: UIView) -> [UILabel] {
        var result: [UILabel] = []
        if let label = view as? UILabel { result.append(label) }
        for sub in view.subviews { result.append(contentsOf: allLabels(in: sub)) }
        return result
    }

    @MainActor
    private static func clearLegacyDBRows() {
        ChatSelection.shared.select(.none)
        for conv in sdb.conversationList() { sdb.conversationRemove(conversationWith: conv.id) }
    }

    @MainActor
    private static func withAppArea(
        _ label: String,
        _ body: @MainActor (Sandbox, any DataArea) async throws -> Void,
    ) async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        try await Sandbox.withAsync(label) { sandbox in
            let area = try ConvArea.area(sandbox)
            let root = area.conversationsURL

            let origSwitch = ConversationSessionManager.usesConversationFile
            let origRootSource = FDConvSession.packageRootSource
            let origPrepare = ConversationManager.prepareDataAreaAtLaunch
            let origScanner = ConversationManager.makePackageScanner
            let origGuide = ConversationManager.shouldShowGuideMessage
            let origForbids = DataAreaQueue.forbidsMainThreadWaits
            let origDelay = DataAreaFiles.coordinationDelay
            let origAutoCreate = ConversationSelectionView.autoCreatesInitialConversationWhenEmpty

            Self.clearLegacyDBRows()
            ConversationSelectionView.autoCreatesInitialConversationWhenEmpty = false
            ConversationManager.shouldShowGuideMessage = false
            FDConvDataArea.resetForTesting()
            FDConvDataArea.directoriesProvider = { sandbox.directories }
            FDConvDataArea.versionProviderFactory = { FakeVersionProvider() }
            FDConvDataArea.environmentProvider = { _ in sandbox.environment(iCloud: false, syncEnabled: false) }
            FDConvSession.packageRootSource = .init(resolve: { root }, state: { .ready(root) })
            ConversationSessionManager.usesConversationFile = { true }
            ConversationManager.prepareDataAreaAtLaunch = {}
            ConversationManager.makePackageScanner = nil
            await DataAreaMigrationCoordinator.shared.resetForTesting()
            DataAreaMigrationCoordinator.shared.configurationProvider = {
                var cfg = DataAreaMigrationOrchestrator.Configuration()
                cfg.skipLegacyCloudPull = true
                return cfg
            }
            await ConversationManager.shared.files.resetAndStopReconciler()

            @MainActor
            func restore() async {
                DataAreaFiles.coordinationDelay = origDelay
                DataAreaQueue.forbidsMainThreadWaits = origForbids
                ChatSelection.shared.select(.none)
                ConversationSessionManager.shared.closeAndInvalidateAllSessions()
                await DataAreaMigrationCoordinator.shared.resetForTesting()
                await ConversationManager.shared.files.resetAndStopReconciler()
                await DataAreaQueue.drainAllQueues()
                FDConvDataArea.resetForTesting()
                ConversationManager.prepareDataAreaAtLaunch = origPrepare
                ConversationManager.makePackageScanner = origScanner
                ConversationSessionManager.usesConversationFile = origSwitch
                FDConvSession.packageRootSource = origRootSource
                ConversationManager.shouldShowGuideMessage = origGuide
                ConversationSelectionView.autoCreatesInitialConversationWhenEmpty = origAutoCreate
                Self.clearLegacyDBRows()
                ConversationManager.shared.scanAll()
            }

            do {
                try await body(sandbox, area)
            } catch {
                await restore()
                throw error
            }
            await restore()
        }
    }

    /// Writes a rich `.fdconv` package containing system, user, assistant, reasoning, placeholder, error, tool, and attachment blocks.
    @discardableResult
    private static func writeRichConversation(
        id: String,
        title: String,
        isFavorite: Bool = false,
        creationMs: Int64,
        root: URL,
        entries builder: (Int64) -> [ConversationEntry],
        attachments: [String: Data] = [:],
    ) throws -> URL {
        var file = try ConversationFileWriter.newFile(
            header: PISessionHeader(id: id, timestamp: ConversationTimestamp.string(milliseconds: creationMs)),
        )
        let builtEntries = builder(creationMs)
        for entry in builtEntries {
            file = try ConversationFileWriter.appending(entry, to: file)
        }
        let lastParent = builtEntries.last?.id
        let info = ConversationInfo(title: title, isFavorite: isFavorite, autoRename: false)
        var infoTick = creationMs + Int64(builtEntries.count + 10) * 1000
        for record in info.records(parentId: lastParent) {
            infoTick += 1
            let entry = ConversationEntry(
                id: record.id,
                parentId: record.parentId,
                timestamp: ConversationTimestamp.string(milliseconds: infoTick),
                body: record.body,
            )
            file = try ConversationFileWriter.appending(entry, to: file)
        }
        let package = ConversationPackage.packageURL(root: root, conversationId: id, creationMilliseconds: creationMs)
        try ConversationPackage.write(jsonl: file, attachments: attachments, to: package)
        return package
    }

    // MARK: 1. Cmd+K Content Search, Recents & Initial Conversation on 6.0 (Zero Objects.db Rows)

    @Test @MainActor
    func `6.0 Cmd+K search finds new fdconv conversations across title, body, CJK, substrings, punctuation, and open sessions without touching sdb or blocking main`() async throws {
        try await Self.withAppArea("step4-cmdk-search") { _, area in
            let root = area.conversationsURL
            let baseMs: Int64 = 1_766_000_000_000
            let titleConvId = F.newId()
            let bodyConvId = F.newId()
            let cjkConvId = F.newId()
            let systemOnlyId = F.newId()
            let deletedConvId = F.newId()

            try ConversationIndexTests.writeConversation(
                id: titleConvId,
                title: "Spotlight Roadmap",
                isFavorite: true,
                autoRename: false,
                messages: [
                    ("u-title", "user", "General planning"),
                    ("a-title", "assistant", "Latest preview for title hit"),
                ],
                creationMs: baseMs + 10_000,
                root: root,
            )
            try ConversationIndexTests.writeConversation(
                id: bodyConvId,
                title: "Engineering Notes",
                autoRename: false,
                messages: [
                    ("u-body-1", "user", "Earlier spotlight mention in C++ and foo-bar"),
                    ("a-body-2", "assistant", "İstanbul'a gidiyorum with 100% spotlight coverage AND \"quoted\""),
                ],
                creationMs: baseMs + 20_000,
                root: root,
            )
            try ConversationIndexTests.writeConversation(
                id: cjkConvId,
                title: "Subscription Plan",
                autoRename: false,
                messages: [
                    ("u-cjk", "user", "我们定的价格是每月39元"),
                    ("a-cjk", "assistant", "好的，每月39元已记录。"),
                ],
                creationMs: baseMs + 30_000,
                root: root,
            )
            try Self.writeRichConversation(
                id: systemOnlyId,
                title: "System Prompt Only",
                creationMs: baseMs + 40_000,
                root: root,
                entries: { ms in
                    [
                        ConversationEntry(
                            id: "sys-1",
                            parentId: nil,
                            timestamp: ConversationTimestamp.string(milliseconds: ms + 1000),
                            body: .message(.system(PISystemMessage(
                                content: .text("spotlight secret in system prompt only"),
                                timestamp: ms + 1000,
                            ))),
                        ),
                    ]
                },
            )
            try ConversationIndexTests.writeConversation(
                id: deletedConvId,
                title: "Deleted Spotlight",
                autoRename: false,
                messages: [("u-del", "user", "spotlight deleted body")],
                creationMs: baseMs + 50_000,
                root: root,
            )
            try ConversationDeletion.writeMarker(
                at: ConversationDeletion.markerURL(root: root, conversationId: deletedConvId),
                deletedAt: .max,
            )

            let manager = ConversationManager.shared
            ConversationManager.listConversationFilesAtLaunch()
            await manager.conversationFilesListed()
            await manager.files.activeReconciler?.waitUntilIdle()

            // Confirm ZERO legacy DB rows exist for any of these 6.0 conversations.
            for id in [titleConvId, bodyConvId, cjkConvId, systemOnlyId, deletedConvId] {
                #expect(sdb.conversationWith(identifier: id) == nil)
            }

            // Enforce zero main-thread waits while exercising Cmd+K search & recents.
            DataAreaQueue.forbidsMainThreadWaits = true

            // Title matches rank ahead of message matches, carry indexed preview, and system-only/deleted are excluded.
            let spotlightResults = manager.searchConversations(query: "spotlight")
            #expect(spotlightResults.map(\.conversation.id) == [titleConvId, bodyConvId])
            #expect(spotlightResults.map(\.matchType) == [.title, .message])
            #expect(spotlightResults[0].messagePreview == "Latest preview for title hit")
            #expect(spotlightResults[1].messagePreview?.contains("100% spotlight coverage") == true, "picks newest matching message")

            // Off-main execution (mirroring SearchContentController.searchQueue) works cleanly too.
            let offMainSpotlight = await Task.detached { manager.searchConversations(query: "spotlight") }.value
            #expect(offMainSpotlight.map(\.conversation.id) == [titleConvId, bodyConvId])

            // Mid-word substring, Unicode/Turkish case folding, CJK substring, and FTS5-breaking syntax all work safely!
            #expect(manager.searchConversations(query: "light").map(\.conversation.id) == [titleConvId, bodyConvId])
            #expect(manager.searchConversations(query: "GIDIYORUM").map(\.conversation.id) == [bodyConvId])
            #expect(manager.searchConversations(query: "价格").map(\.conversation.id) == [cjkConvId])
            for syntaxTricky in ["C++", "foo-bar", "100%", "AND", "\"quoted\""] {
                let hits = manager.searchConversations(query: syntaxTricky)
                #expect(hits.map(\.conversation.id) == [bodyConvId], "query \(syntaxTricky) should match safely without FTS5 syntax error")
            }

            // Freshly created 6.0 conversation with messages saved in an open session is searchable immediately (main & off-main).
            let liveConv = manager.createNewConversation {
                $0.update(\.title, to: "Live Open Chat")
                $0.update(\.shouldAutoRename, to: false)
            }
            let liveSession = ConversationSessionManager.shared.session(for: liveConv.id)
            await liveSession.waitUntilOpen()
            liveSession.appendNewMessage(role: .user) { $0.update(\.document, to: "Brand new nebula-token-991 message") }
            liveSession.save()
            try await DataAreaQueue.conversation(liveConv.id).perform {}

            #expect(sdb.conversationWith(identifier: liveConv.id) == nil)
            let liveMain = manager.searchConversations(query: "nebula-token-991")
            #expect(liveMain.map(\.conversation.id) == [liveConv.id] && liveMain.first?.matchType == .message)
            let liveOffMain = await Task.detached { manager.searchConversations(query: "nebula-token-991") }.value
            #expect(liveOffMain.map(\.conversation.id) == [liveConv.id] && liveOffMain.first?.matchType == .message)

            // Recents shows live preview from open session and indexed previews from closed conversations without touching sdb.
            let recents = manager.recentConversations()
            #expect(recents.first { $0.conversation.id == liveConv.id }?.messagePreview == "Brand new nebula-token-991 message")
            #expect(recents.first { $0.conversation.id == titleConvId }?.messagePreview == "Latest preview for title hit")
            #expect(!recents.contains { $0.conversation.id == deletedConvId })

            // initialConversation reuses a truly empty 6.0 conversation (both closed/indexed and open/cached) without touching sdb.
            let emptyConvId = F.newId()
            let futureMs = ConversationTimestamp.milliseconds(of: Date()) + 60_000
            let emptyPackage = try ConversationIndexTests.writeConversation(
                id: emptyConvId,
                title: "Fresh Empty",
                autoRename: false,
                messages: [],
                creationMs: futureMs,
                root: root,
            )
            let activeReconciler = try #require(manager.files.activeReconciler)
            activeReconciler.reconcilePackage(at: emptyPackage)
            await activeReconciler.waitUntilIdle()
            try await ConvTest.waitUntil(timeout: .seconds(5)) {
                manager.conversations.value.values.first?.id == emptyConvId
            }
            #expect(sdb.conversationWith(identifier: emptyConvId) == nil)
            #expect(manager.initialConversation().id == emptyConvId, "reuses closed empty 6.0 conversation via index")
            let emptySession = ConversationSessionManager.shared.session(for: emptyConvId)
            await emptySession.waitUntilOpen()
            #expect(manager.initialConversation().id == emptyConvId, "reuses open empty 6.0 conversation via cached session")
        }
    }

    // MARK: 2. ConversationArchive, ConversationToolsShared & flowdown_script API on 6.0

    @Test @MainActor
    func `6.0 flowdown_script list, search, and read work end to end on fdconv conversations with attachments and hidden reply filtering`() async throws {
        try await Self.withAppArea("step4-script-api") { _, area in
            let root = area.conversationsURL
            let unique = "FD6Token\(UUID().uuidString.prefix(8))"
            let baseMs: Int64 = 1_766_100_000_000
            let placeholder = String(localized: "Thinking finished without output any content.")
            let failureText = "Provider returned 503 from https://api.example.com \(unique)-FAILED"
            let pngBytes = FDConvGeneratedImageTests.png(5)
            let pngFile = ConversationAttachmentFile.fileName(for: pngBytes, type: ConversationAttachmentFile.detectType(pngBytes))
            let txtBytes = Data("Budget breakdown".utf8)
            let txtFile = ConversationAttachmentFile.fileName(for: txtBytes, type: ConversationAttachmentFile.text)

            let currentId = F.newId()
            let richId = F.newId()
            let emptyId = F.newId()
            let deletedId = F.newId()

            try ConversationIndexTests.writeConversation(
                id: currentId,
                title: "Current Chat \(unique)",
                autoRename: false,
                messages: [("cur-u1", "user", "Look in the other chat for \(unique)")],
                creationMs: baseMs + 50_000,
                root: root,
            )

            // Build a 6.0 conversation mirroring ScriptConversationAPITests' exact edge-case matrix:
            // 1. user question with text attachment `notes.txt`
            // 2. assistant reasoning-only placeholder (hidden unless includeReasoning: true)
            // 3. assistant real answer
            // 4. user follow-up in CJK
            // 5. assistant image-only reply (`chart.png`, whitespace document -> KEPT with document == "")
            // 6. assistant failed reply (`ReplyErrorDocument` -> ALWAYS hidden from scripts)
            let questionId = F.newId()
            let reasoningOnlyId = F.newId()
            let answerId = F.newId()
            let cjkFollowUpId = F.newId()
            let imageReplyId = F.newId()
            let failedReplyId = F.newId()

            try Self.writeRichConversation(
                id: richId,
                title: "Pricing \(unique)",
                isFavorite: true,
                creationMs: baseMs + 10_000,
                root: root,
                entries: { ms in
                    [
                        ConversationEntry(
                            id: questionId,
                            parentId: nil,
                            timestamp: ConversationTimestamp.string(milliseconds: ms + 1000),
                            body: .message(.user(PIUserMessage(
                                content: .blocks([
                                    .text(PITextContent(text: "What is the price \(unique)?")),
                                    .text(PITextContent(text: "", fd: BlockFD(kind: "document", file: txtFile, name: "notes.txt", id: UUID().uuidString))),
                                ]),
                                timestamp: ms + 1000,
                            ))),
                        ),
                        ConversationEntry(
                            id: reasoningOnlyId,
                            parentId: questionId,
                            timestamp: ConversationTimestamp.string(milliseconds: ms + 2000),
                            body: .message(.assistant(PIAssistantMessage(
                                content: [.thinking(PIThinkingContent(thinking: "secret reasoning \(unique)"))],
                                api: "openai-completions", provider: "test", model: "gpt-4.1", stopReason: "stop",
                                timestamp: ms + 2000,
                                fd: MessageFD(placeholder: placeholder),
                            ))),
                        ),
                        ConversationEntry(
                            id: answerId,
                            parentId: reasoningOnlyId,
                            timestamp: ConversationTimestamp.string(milliseconds: ms + 3000),
                            body: .message(.assistant(PIAssistantMessage(
                                content: [
                                    .thinking(PIThinkingContent(thinking: "hidden chain \(unique)")),
                                    .text(PITextContent(text: "It is 39 per month \(unique).")),
                                ],
                                api: "openai-completions", provider: "test", model: "gpt-4.1", stopReason: "stop",
                                timestamp: ms + 3000,
                            ))),
                        ),
                        ConversationEntry(
                            id: cjkFollowUpId,
                            parentId: answerId,
                            timestamp: ConversationTimestamp.string(milliseconds: ms + 4000),
                            body: .message(.user(PIUserMessage(
                                content: .text("我们定的价格是每月 39 元 \(unique)"),
                                timestamp: ms + 4000,
                            ))),
                        ),
                        ConversationEntry(
                            id: imageReplyId,
                            parentId: cjkFollowUpId,
                            timestamp: ConversationTimestamp.string(milliseconds: ms + 5000),
                            body: .message(.assistant(PIAssistantMessage(
                                content: [
                                    .text(PITextContent(text: " \n")),
                                    .image(PIImageContent(data: "", mimeType: "image/png", fd: BlockFD(file: pngFile, name: "chart.png", id: UUID().uuidString))),
                                ],
                                api: "openai-completions", provider: "test", model: "gpt-4.1", stopReason: "stop",
                                timestamp: ms + 5000,
                            ))),
                        ),
                        ConversationEntry(
                            id: failedReplyId,
                            parentId: imageReplyId,
                            timestamp: ConversationTimestamp.string(milliseconds: ms + 6000),
                            body: .message(.assistant(PIAssistantMessage(
                                content: [.text(PITextContent(text: ReplyErrorDocument.document(for: failureText)))],
                                api: "openai-completions", provider: "test", model: "gpt-4.1", stopReason: "error",
                                errorMessage: failureText,
                                timestamp: ms + 6000,
                            ))),
                        ),
                    ]
                },
                attachments: [pngFile: pngBytes, txtFile: txtBytes],
            )

            try ConversationIndexTests.writeConversation(
                id: emptyId,
                title: "Empty 6.0 Chat",
                autoRename: false,
                messages: [],
                creationMs: baseMs + 20_000,
                root: root,
            )
            try ConversationIndexTests.writeConversation(
                id: deletedId,
                title: "Deleted \(unique)",
                autoRename: false,
                messages: [("del-u1", "user", "price \(unique) deleted")],
                creationMs: baseMs + 30_000,
                root: root,
            )
            try ConversationDeletion.writeMarker(
                at: ConversationDeletion.markerURL(root: root, conversationId: deletedId),
                deletedAt: .max,
            )

            ConversationManager.listConversationFilesAtLaunch()
            await ConversationManager.shared.conversationFilesListed()
            await ConversationManager.shared.files.activeReconciler?.waitUntilIdle()

            for id in [currentId, richId, emptyId, deletedId] {
                #expect(sdb.conversationWith(identifier: id) == nil)
            }

            // Off-main ConversationArchive + ConversationToolsShared checks (matching script thread behavior).
            let archiveStats = await Task.detached { () -> (allCount: Int, shownCount: Int, withReasoningCount: Int, activityAll: Int?, activityHidden: Int?, digestCount: Int?, summary: String?, attachments: [Message.ID: [String]]) in
                let all = ConversationArchive.chatMessageTexts(in: richId)
                let shown = ConversationArchive.chatMessageTexts(in: richId, includesReasoning: false, hidesEmptyAndFailedReplies: true)
                let withReasoning = ConversationArchive.chatMessageTexts(in: richId, includesReasoning: true, hidesEmptyAndFailedReplies: true)
                let actAll = ConversationArchive.chatMessageActivity()[richId]?.messageCount
                let actHidden = ConversationArchive.chatMessageActivity(hidesEmptyAndFailedReplies: true)[richId]?.messageCount
                let digests = ConversationToolsShared.loadDigests()
                let digestCount = digests.first { $0.id == richId }?.messageCount
                let summary = ConversationToolsShared.summary(for: richId)
                let attachNames = ConversationArchive.attachmentNames(in: richId, forMessages: shown.map(\.id))
                return (all.count, shown.count, withReasoning.count, actAll, actHidden, digestCount, summary, attachNames)
            }.value

            #expect(archiveStats.allCount == 6)
            #expect(archiveStats.shownCount == 4, "excludes reasoning-only placeholder and failed reply, keeps image-only chart.png reply")
            #expect(archiveStats.withReasoningCount == 5, "includes reasoning-only placeholder when includeReasoning is true")
            #expect(archiveStats.activityAll == 6)
            #expect(archiveStats.activityHidden == 4)
            #expect(archiveStats.digestCount == 4)
            #expect(archiveStats.summary == nil, "6.0 does not read ConversationSummary from sdb")
            #expect(archiveStats.attachments[questionId] == ["notes.txt"])
            #expect(archiveStats.attachments[imageReplyId] == ["chart.png"])

            // Full MTFlowDownScriptTool end-to-end JavaScript run!
            let currentSession = ConversationSessionManager.shared.session(for: currentId)
            await currentSession.waitUntilOpen()
            let tool = MTFlowDownScriptTool()
            let context = ModelToolContext(session: currentSession, row: nil)

            let script = """
            var listed = FlowDown.listConversations({limit: 50});
            var favs = FlowDown.listConversations({limit: 50, favoritesOnly: true});
            var withCurrent = FlowDown.listConversations({limit: 50, includeCurrent: true});
            var searchPrice = FlowDown.searchConversations('price \(unique)');
            var searchCJK = FlowDown.searchConversations('价格 39');
            var searchHiddenReasoning = FlowDown.searchConversations('secret reasoning \(unique)');
            var searchFailed = FlowDown.searchConversations('\(unique)-FAILED');
            var readAll = FlowDown.readConversation('\(richId)');
            var readReasoning = FlowDown.readConversation('\(richId)', {includeReasoning: true});
            var readLast = FlowDown.readConversation('\(richId)', {mode: 'last_reply'});
            var deletedError = (function () { try { FlowDown.readConversation('\(deletedId)'); return 'none'; } catch (e) { return e.message; } })();
            ({
              listedIds: listed.map(function (c) { return c.id; }),
              favIds: favs.map(function (c) { return c.id; }),
              hasCurrent: withCurrent.some(function (c) { return c.id === '\(currentId)' && c.current === true; }),
              priceMatchIds: searchPrice.matches.map(function (m) { return m.id; }),
              priceHitUrl: searchPrice.matches[0] && searchPrice.matches[0].hits[0] ? searchPrice.matches[0].hits[0].url : '',
              priceMessageCount: searchPrice.matches[0] ? searchPrice.matches[0].messageCount : -1,
              cjkMatchIds: searchCJK.matches.map(function (m) { return m.id; }),
              reasoningMatchCount: searchHiddenReasoning.matches.length,
              failedMatchCount: searchFailed.matches.length,
              readAllCount: readAll.messageCount,
              readAllHasNotes: readAll.text.indexOf('notes.txt') >= 0,
              readAllHasChart: readAll.text.indexOf('chart.png') >= 0,
              readAllHasHiddenReasoning: readAll.text.indexOf('secret reasoning') >= 0,
              readAllHasFailed: readAll.text.indexOf('\(unique)-FAILED') >= 0,
              readReasoningCount: readReasoning.messageCount,
              readReasoningHasSecret: readReasoning.text.indexOf('secret reasoning \(unique)') >= 0,
              readLastText: readLast.text,
              deletedError: deletedError
            })
            """
            let output = try await tool.execute(ModelToolArguments(object: ["script": script, "timeout": 30]), context: context).text
            let prefix = ConversationToolsShared.linkInstruction + "\n\nResult: "
            #expect(output.hasPrefix(prefix), "\(output)")
            let json = try #require(try JSONSerialization.jsonObject(with: Data(output.dropFirst(prefix.count).utf8)) as? [String: Any])

            #expect(json["listedIds"] as? [String] == [richId], "excludes current, empty, and deleted conversations")
            #expect(json["favIds"] as? [String] == [richId])
            #expect(json["hasCurrent"] as? Bool == true)
            #expect(json["priceMatchIds"] as? [String] == [richId])
            #expect(json["priceHitUrl"] as? String == "flowdown://conversation/\(richId)?message=\(questionId)")
            #expect(json["priceMessageCount"] as? Int == 4)
            #expect(json["cjkMatchIds"] as? [String] == [richId])
            #expect(json["reasoningMatchCount"] as? Int == 0, "hidden reasoning must not match FlowDown.searchConversations")
            #expect(json["failedMatchCount"] as? Int == 0, "failed replies must not match FlowDown.searchConversations")
            #expect(json["readAllCount"] as? Int == 4)
            #expect(json["readAllHasNotes"] as? Bool == true)
            #expect(json["readAllHasChart"] as? Bool == true)
            #expect(json["readAllHasHiddenReasoning"] as? Bool == false)
            #expect(json["readAllHasFailed"] as? Bool == false)
            #expect(json["readReasoningCount"] as? Int == 5)
            #expect(json["readReasoningHasSecret"] as? Bool == true)
            #expect(json["readLastText"] as? String == "It is 39 per month \(unique).")
            #expect(json["deletedError"] as? String == "Conversation not found. It may have been deleted.")
        }
    }

    // MARK: 3. Shortcuts Query Intents, ConversationQuery, ShortcutUtilities & Local Model Source on 6.0

    @Test @MainActor
    func `6.0 Shortcuts intents, ConversationQuery, ShortcutUtilities, and ContinueConversation local model source work on fdconv without sdb`() async throws {
        try await Self.withAppArea("step4-shortcuts") { _, area in
            let root = area.conversationsURL
            let unique = "SC6-\(UUID().uuidString.prefix(8))"
            let baseMs: Int64 = 1_766_200_000_000
            let olderId = F.newId()
            let newerId = F.newId()
            let deletedId = F.newId()

            try Self.writeRichConversation(
                id: olderId,
                title: "Quantum Notes",
                creationMs: baseMs + 10_000,
                root: root,
                entries: { ms in
                    [
                        ConversationEntry(
                            id: "sc-u1",
                            parentId: nil,
                            timestamp: ConversationTimestamp.string(milliseconds: ms + 1000),
                            body: .message(.user(PIUserMessage(content: .text("Explain entanglement \(unique)"), timestamp: ms + 1000))),
                        ),
                        ConversationEntry(
                            id: "sc-a1",
                            parentId: "sc-u1",
                            timestamp: ConversationTimestamp.string(milliseconds: ms + 2000),
                            body: .message(.assistant(PIAssistantMessage(
                                content: [
                                    .thinking(PIThinkingContent(thinking: "bell-inequality-\(unique)")),
                                    .text(PITextContent(text: "Particles remain correlated \(unique).")),
                                ],
                                api: "openai-completions", provider: "test", model: "gpt-4.1", stopReason: "stop",
                                timestamp: ms + 2000,
                            ))),
                        ),
                    ]
                },
            )
            try ConversationIndexTests.writeConversation(
                id: newerId,
                title: "Latest Shortcut Chat \(unique)",
                autoRename: false,
                messages: [
                    ("sc-u2", "user", "我们准备发布浮望6.0"),
                    ("sc-a2", "assistant", "最新回复内容 \(unique)"),
                ],
                creationMs: baseMs + 20_000,
                root: root,
            )
            try ConversationIndexTests.writeConversation(
                id: deletedId,
                title: "Deleted Shortcut \(unique)",
                autoRename: false,
                messages: [("sc-del", "user", "deleted \(unique)")],
                creationMs: baseMs + 30_000,
                root: root,
            )
            try ConversationDeletion.writeMarker(
                at: ConversationDeletion.markerURL(root: root, conversationId: deletedId),
                deletedAt: .max,
            )

            ConversationManager.listConversationFilesAtLaunch()
            await ConversationManager.shared.conversationFilesListed()
            await ConversationManager.shared.files.activeReconciler?.waitUntilIdle()

            for id in [olderId, newerId, deletedId] {
                #expect(sdb.conversationWith(identifier: id) == nil)
            }

            // Enforce zero main-thread waits while running all Shortcuts intents and queries!
            DataAreaQueue.forbidsMainThreadWaits = true

            // 1. ConversationQuery: loadEntities, suggestedEntities, allEntities, entities(matching:), entities(for:)
            let query = ShortcutsEntities.ConversationQuery()
            let loaded = await query.loadEntities()
            #expect(loaded.map(\.id) == [newerId, olderId])
            let suggested = try await query.suggestedEntities()
            #expect(suggested.map(\.id) == [newerId, olderId])
            let all = try await query.allEntities()
            #expect(all.map(\.id) == [newerId, olderId])
            let matchingTitle = try await query.entities(matching: "Quantum")
            #expect(matchingTitle.map(\.id) == [olderId])
            let byIds = try await query.entities(for: [olderId, deletedId])
            #expect(byIds.map(\.id) == [olderId])

            // 2. FindConversationsIntent (title, body, reasoning, CJK, and empty keyword)
            let findByBody = (try await STTest.make(FindConversationsIntent()) {
                $0.keyword = "entanglement \(unique)"
                $0.resultLimit = 10
            }.perform().value) ?? []
            #expect(findByBody.map(\.id) == [olderId])

            let findByReasoning = (try await STTest.make(FindConversationsIntent()) {
                $0.keyword = "bell-inequality-\(unique)"
                $0.resultLimit = 10
            }.perform().value) ?? []
            #expect(findByReasoning.map(\.id) == [olderId])

            let findByCJK = (try await STTest.make(FindConversationsIntent()) {
                $0.keyword = "浮望6.0"
                $0.resultLimit = 10
            }.perform().value) ?? []
            #expect(findByCJK.map(\.id) == [newerId])

            let findAll = (try await STTest.make(FindConversationsIntent()) {
                $0.keyword = ""
                $0.resultLimit = 10
            }.perform().value) ?? []
            #expect(findAll.map(\.id) == [newerId, olderId])

            // 3. SearchConversationsIntent (body, reasoning, CJK, and empty keyword recent summaries)
            let searchBody = (try await STTest.make(SearchConversationsIntent()) {
                $0.keyword = "entanglement \(unique)"
                $0.resultLimit = 5
            }.perform().value) ?? []
            #expect(searchBody.count == 1 && searchBody[0].contains("Quantum Notes") && searchBody[0].contains("Explain entanglement \(unique)"))

            let searchRecent = (try await STTest.make(SearchConversationsIntent()) {
                $0.keyword = ""
                $0.resultLimit = 5
            }.perform().value) ?? []
            #expect(searchRecent.count == 2 && searchRecent[0].contains("Latest Shortcut Chat \(unique)") && searchRecent[1].contains("Quantum Notes"))

            // 4. GetLatestConversationDetailsIntent returns newest 6.0 conversation
            let latestDetails = try #require(try await GetLatestConversationDetailsIntent().perform().value)
            #expect(latestDetails.contains("# Latest Shortcut Chat \(unique)"))
            #expect(latestDetails.contains("最新回复内容 \(unique)"))

            // 5. ShortcutUtilities async & sync helpers work on 6.0 `.fdconv`
            let newerConv = try #require(ConversationManager.shared.conversation(identifier: newerId))
            let asyncTranscript = try await ShortcutUtilities.conversationTranscriptAsync(for: newerConv)
            #expect(asyncTranscript.contains("# Latest Shortcut Chat \(unique)") && asyncTranscript.contains("最新回复内容 \(unique)"))
            let asyncReply = try await ShortcutUtilities.latestReplyAsync(for: newerConv)
            #expect(asyncReply == "最新回复内容 \(unique)")

            let syncOffMain: (latest: String, transcript: String, reply: String) = try await Task.detached {
                (
                    try ShortcutUtilities.latestConversationTranscript(),
                    try ShortcutUtilities.conversationTranscript(for: newerConv),
                    try ShortcutUtilities.latestReply(for: newerConv),
                )
            }.value
            #expect(syncOffMain.latest.contains("最新回复内容 \(unique)"))
            #expect(syncOffMain.transcript.contains("最新回复内容 \(unique)"))
            #expect(syncOffMain.reply == "最新回复内容 \(unique)")

            // 6. ContinueConversationIntent bonus: stored local model ID resolves with `.local` source!
            let localModel = LocalModel(id: "local-mlx-shortcut", model_identifier: "mlx-qwen-fast", downloaded: Date(), size: 1024, capabilities: [])
            let localConv = ConversationManager.shared.createNewConversation {
                $0.update(\.title, to: "Local Model Chat")
                $0.update(\.modelId, to: localModel.id)
                $0.update(\.shouldAutoRename, to: false)
            }
            let recorder = STTest.Recorder()
            let snapshot = STTest.snapshot(localModels: [localModel], defaultModel: localModel.id, nameResolver: { $0 == localModel.id ? "Qwen Fast Local" : $0 })
            try await STTest.withSnapshot(snapshot) {
                try await STTest.withDependencies(STTest.dependencies(defaultModelID: localModel.id, responseText: "Local reply", recorder: recorder)) {
                    let reply = try await STTest.make(ContinueConversationIntent()) {
                        $0.conversation = .init(conversation: localConv)
                        $0.message = "Ping local"
                    }.perform().value
                    #expect(reply == "Local reply")
                }
            }
            #expect(recorder.resolvedModel?.id == localModel.id)
            #expect(recorder.resolvedModel?.source == .local, "local conversation model should resolve with .local source")
        }
    }

    // MARK: 4. Phase 2 Overlay Coexistence & Retirement on 6.0

    @Test @MainActor
    func `6.0 honors Phase 2 overlay retirement so unmigrated legacy rows are searchable before completion and retired after completion`() async throws {
        try await Self.withAppArea("step4-overlay-retirement") { _, area in
            let root = area.conversationsURL
            let unique = "OV6-\(UUID().uuidString.prefix(8))"
            let baseMs: Int64 = 1_766_300_000_000
            let fileConvId = F.newId()

            try ConversationIndexTests.writeConversation(
                id: fileConvId,
                title: "Migrated File Chat \(unique)",
                autoRename: false,
                messages: [("f-u1", "user", "file message \(unique)"), ("f-a1", "assistant", "file reply \(unique)")],
                creationMs: baseMs + 10_000,
                root: root,
            )

            // Seed a legacy DB row with a NEWER creation date than the 6.0 file chat!
            let legacyConv = sdb.conversationMake {
                $0.update(\.title, to: "Legacy Only Chat \(unique)")
                $0.update(\.creation, to: Date(timeIntervalSince1970: TimeInterval(baseMs + 50_000) / 1000))
            }
            let legacyUser = sdb.makeMessage(with: legacyConv.id) {
                $0.update(\.role, to: .user)
                $0.update(\.document, to: "legacy overlay body \(unique)")
            }
            let legacyReply = sdb.makeMessage(with: legacyConv.id) {
                $0.update(\.role, to: .assistant)
                $0.update(\.document, to: "legacy overlay reply \(unique)")
            }
            sdb.messagePut(messages: [legacyUser, legacyReply])

            // Before Phase 2 completes (default overlay active): BOTH 6.0 file and unmigrated legacy DB row are searchable!
            ConversationManager.listConversationFilesAtLaunch()
            await ConversationManager.shared.conversationFilesListed()
            await ConversationManager.shared.files.activeReconciler?.waitUntilIdle()

            let beforeSearch = ConversationManager.shared.searchConversations(query: "legacy overlay body \(unique)")
            #expect(beforeSearch.map { $0.conversation.id.lowercased() } == [legacyConv.id.lowercased()])
            let beforeQuery = await ShortcutsEntities.ConversationQuery().loadEntities()
            #expect(Set(beforeQuery.map { $0.id.lowercased() }) == Set([fileConvId.lowercased(), legacyConv.id.lowercased()]))
            let beforeDigests = await Task.detached { ConversationToolsShared.loadDigests() }.value
            #expect(Set(beforeDigests.map { $0.id.lowercased() }) == Set([fileConvId.lowercased(), legacyConv.id.lowercased()]))

            // Persist a completed Phase 2 MigrationState (with ZERO failed items) and start coordinator so overlay retires!
            var completedState = MigrationState(targetAreaIdentity: area.identity)
            completedState.smallFilesCompleted = true
            completedState.conversationsCompleted = true
            completedState.legacyPullCompletedOnce = true
            try MigrationStateStore.write(completedState, to: MigrationStateStore.fileURL(for: area))
            DataAreaMigrationCoordinator.shared.startAtLaunch()
            await DataAreaMigrationCoordinator.shared.waitForLaunchReady()
            await ConversationManager.shared.files.activeReconciler?.waitUntilIdle()

            // After Phase 2 completion: retired legacy row is GONE from Cmd+K, scripts, Shortcuts, and GetLatestConversationDetailsIntent!
            #expect(ConversationManager.shared.searchConversations(query: "legacy overlay body \(unique)").isEmpty)
            #expect(ConversationManager.shared.searchConversations(query: "file message \(unique)").map(\.conversation.id) == [fileConvId])

            let afterQuery = await ShortcutsEntities.ConversationQuery().loadEntities()
            #expect(afterQuery.map(\.id) == [fileConvId])

            let afterDigests = await Task.detached { ConversationToolsShared.loadDigests() }.value
            #expect(afterDigests.map(\.id) == [fileConvId])

            let afterFind = (try await STTest.make(FindConversationsIntent()) {
                $0.keyword = unique
                $0.resultLimit = 10
            }.perform().value) ?? []
            #expect(afterFind.map(\.id) == [fileConvId])

            let afterLatest = try #require(try await GetLatestConversationDetailsIntent().perform().value)
            #expect(afterLatest.contains("# Migrated File Chat \(unique)") && !afterLatest.contains("Legacy Only Chat"))
        }
    }

    // MARK: 5. Settings DataControlController (6.0 hides Export Database & empty Database section; 5.x preserves them)

    @Test @MainActor
    func `DataControlController hides Export Database and Database header in 6.0 and keeps them visible in 5.x`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        let origSwitch = ConversationSessionManager.usesConversationFile
        defer {
            ConversationSessionManager.usesConversationFile = origSwitch
            DataAreaSyncStatusMonitor.shared.resetForTesting()
        }

        let monitor = DataAreaSyncStatusMonitor.shared
        monitor.syncEnabledProvider = { false }
        monitor.activeAreaProvider = { nil }
        monitor.downloadingCountProvider = { 0 }
        monitor.unreadableSummaryProvider = { .empty }

        // 6.0 path: Database header, Import Database, Export Database, export footer, and Try Recovering Database are ALL hidden.
        ConversationSessionManager.usesConversationFile = { true }
        let vc6 = SettingController.SettingContent.DataControlController()
        vc6.loadViewIfNeeded()
        let labels6 = Self.allLabels(in: vc6.view).compactMap(\.text)

        #expect(vc6.importDatabaseRow == nil)
        #expect(vc6.exportDatabaseRow == nil)
        #expect(vc6.recoverDatabaseRow == nil)
        #expect(!labels6.contains(String(localized: "Database")))
        #expect(!labels6.contains(String(localized: "Import Database")))
        #expect(!labels6.contains(String(localized: "Export Database")))
        #expect(!labels6.contains(String(localized: "Exported database contains all conversations data and cloud model configurations, but does not include local model data (weights).")))
        #expect(labels6.contains(String(localized: "Maintenance")))
        for text in labels6 {
            #expect(!text.contains(" · "), "forbidden middle dot: \(text)")
            #expect(!text.contains("•"), "forbidden bullet dot: \(text)")
        }

        // 5.x switch OFF: Database section, Import Database, Export Database, and export footer stay intact.
        ConversationSessionManager.usesConversationFile = { false }
        let vc5 = SettingController.SettingContent.DataControlController()
        vc5.loadViewIfNeeded()
        let labels5 = Self.allLabels(in: vc5.view).compactMap(\.text)

        #expect(vc5.importDatabaseRow != nil)
        #expect(vc5.exportDatabaseRow != nil)
        #expect(labels5.contains(String(localized: "Database")))
        #expect(labels5.contains(String(localized: "Import Database")))
        #expect(labels5.contains(String(localized: "Export Database")))
        #expect(labels5.contains(String(localized: "Exported database contains all conversations data and cloud model configurations, but does not include local model data (weights).")))
        #expect(labels5.contains(String(localized: "Maintenance")))
    }

    // MARK: 6. 5.x Switch-OFF Regression Matrix Across All 8 Callers

    @Test @MainActor
    func `5.x switch-off regression keeps Cmd+K, scripts, and Shortcuts working on sdb`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        let origSwitch = ConversationSessionManager.usesConversationFile
        ConversationSessionManager.usesConversationFile = { false }
        defer { ConversationSessionManager.usesConversationFile = origSwitch }

        let unique = "Legacy5x-\(UUID().uuidString.prefix(8))"
        let conv = sdb.conversationMake { $0.update(\.title, to: "Legacy Chat \(unique)") }
        defer { ConversationManager.shared.deleteConversation(identifier: conv.id) }
        let u = sdb.makeMessage(with: conv.id) {
            $0.update(\.role, to: .user)
            $0.update(\.document, to: "Question in 5.x \(unique)")
        }
        let a = sdb.makeMessage(with: conv.id) {
            $0.update(\.role, to: .assistant)
            $0.update(\.document, to: "Answer in 5.x \(unique)")
        }
        sdb.messagePut(messages: [u, a])
        _ = sdb.attachmentMake(with: u.id) { $0.update(\.name, to: "legacy.pdf") }
        ConversationManager.shared.scanAll()

        // Cmd+K search
        let search = ConversationManager.shared.searchConversations(query: "Question in 5.x \(unique)")
        #expect(search.map(\.conversation.id) == [conv.id] && search.first?.matchType == .message)

        // ScriptConversationAPI
        let api = ScriptConversationAPI(currentID: nil)
        let listed = try api.list([["limit": 50, "includeCurrent": true]])
        #expect(listed.contains { $0["id"] as? String == conv.id })
        let read = try api.read([conv.id])
        #expect((read["text"] as? String)?.contains("legacy.pdf") == true)
        #expect((read["text"] as? String)?.contains("Answer in 5.x \(unique)") == true)

        // Shortcuts
        let entities = await ShortcutsEntities.ConversationQuery().loadEntities()
        #expect(entities.contains { $0.id == conv.id })
        let found = (try await STTest.make(FindConversationsIntent()) {
            $0.keyword = unique
            $0.resultLimit = 10
        }.perform().value) ?? []
        #expect(found.map(\.id) == [conv.id])
        let summaries = (try await STTest.make(SearchConversationsIntent()) {
            $0.keyword = unique
            $0.resultLimit = 5
        }.perform().value) ?? []
        #expect(summaries.count == 1 && summaries[0].contains("Answer in 5.x \(unique)"))
        let latest = try #require(try await GetLatestConversationDetailsIntent().perform().value)
        #expect(latest.contains("Answer in 5.x \(unique)"))
    }
}
