import AppIntents
@testable import ChatClientKit
import Combine
@preconcurrency @testable import FlowDown
import Foundation
import ListViewKit
import os
@testable import Storage
import Testing
import UIKit

/// Step 3, commit 3.6 (Ato 5757 review of commit 3.5): regression tests for H1–H4, M1–M7, L1–L2, and slow-coordination
/// attachment / erase+watcher concurrency. Every test ends with `DataAreaSandbox.finish`.
@Suite(.serialized, .globalAppState)
struct DataAreaReviewFixesTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    typealias F = DataAreaFixtures
    typealias Script = FDConvSessionTests.Script

    @MainActor
    private static func listed(_ id: Conversation.ID) -> Conversation? {
        ConversationManager.shared.conversations.value.lazy.map(\.value).first { $0.id == id }
    }

    private static func findAction(in menu: UIMenu, title: String) -> UIAction? {
        for element in menu.children {
            if let action = element as? UIAction, action.title == title { return action }
            if let submenu = element as? UIMenu, let found = findAction(in: submenu, title: title) { return found }
        }
        return nil
    }

    // MARK: 1. H1 — Unopened 6.0 Conversation Menu Actions via Indicator.progress

    @Test @MainActor
    func `unopened 6.0 conversation regenerates title and generates chat template via Indicator progress`() async throws {
        let sandbox = try DataAreaSandbox("c36-h1-menu")
        defer { sandbox.finish() }
        let area = try ConvArea.area(sandbox)
        let root = area.conversationsURL

        let manager = ConversationManager.shared
        let modelManager = ModelManager.shared
        let model = CloudModel(
            deviceId: Storage.deviceId, model_identifier: "gpt-4.1", endpoint: KWWKParity.endpoint, token: KWWKParity.token,
            bodyFields: "", context: .medium_64k, capabilities: [.tool], response_format: .chatCompletions,
        )
        modelManager.insertCloudModel(model)

        let originalDefaultModel = ModelManager.ModelIdentifier.defaultModelForConversation
        let originalFactory = modelManager.chatServiceFactory
        let originalSource = FDConvSession.packageRootSource
        let originalSwitch = ConversationSessionManager.usesConversationFile
        let originalForbids = DataAreaQueue.forbidsMainThreadWaits

        let seenRequests = DataAreaNotes<String>()
        let spy = ChatServiceSpy(chatHandler: { body in
            let userText = body.messages.compactMap { msg -> String? in
                if case let .user(.text(text), _) = msg { return text }
                return nil
            }.joined(separator: "\n")
            seenRequests.add(userText)
            if body.tools?.contains(where: {
                if case let .function(name, _, _, _) = $0 { return name == ConversationMetadataToolCall.name }
                return false
            }) == true {
                return ChatResponse(
                    reasoning: "", text: "", images: [],
                    tools: [ToolRequest(id: "meta-1", name: ConversationMetadataToolCall.name, args: #"{"title":"Kyoto Weekend","icon":"🧭"}"#)],
                )
            }
            return ChatResponse(
                reasoning: "", text: "", images: [],
                tools: [ToolRequest(
                    id: "tpl-1", name: "save_chat_template",
                    args: #"{"name":"Kyoto Planner","emoji":"🧭","prompt":"Help plan trips to Kyoto.","inherit_app_prompt":true}"#,
                )],
            )
        })

        ModelManager.ModelIdentifier.defaultModelForConversation = model.id
        modelManager.chatServiceFactory = { _, _ in spy }
        FDConvSession.packageRootSource = .init(resolve: { root }, state: { .ready(root) })
        ConversationSessionManager.usesConversationFile = { true }
        DataAreaQueue.forbidsMainThreadWaits = true

        var createdId: Conversation.ID?
        defer {
            DataAreaQueue.forbidsMainThreadWaits = originalForbids
            if let id = createdId {
                ConversationDataAreaSessionTests.close(id)
                try? DataAreaQueue.conversation(id).run {}
            }
            ConversationSessionManager.usesConversationFile = originalSwitch
            FDConvSession.packageRootSource = originalSource
            modelManager.chatServiceFactory = originalFactory
            ModelManager.ModelIdentifier.defaultModelForConversation = originalDefaultModel
            modelManager.removeCloudModel(identifier: model.id)
            manager.files.reset()
            manager.scanAll()
        }

        // Seed a never-opened 6.0 conversation package directly on disk (as launch listing exposes it: no cached session
        // and no cached showsMessages entry, files.known == .described).
        let id = F.newId()
        createdId = id
        let creationMs = F.creationMs + 4000
        let creation = ConvArea.creation(creationMs)
        let uId = F.newId()
        let aId = F.newId()
        var jsonl = try F.jsonl(id: id, entries: [], creationMs: creationMs)
        jsonl = try ConversationFileWriter.appending(ConvArea.user(uId, parent: nil, ms: creationMs + 1, text: "Plan a weekend in Kyoto"), to: jsonl)
        let reply = PIAssistantMessage(
            content: [.text(PITextContent(text: "Day one: visit Fushimi Inari."))],
            api: "", provider: "", model: "", stopReason: "stop", timestamp: creationMs + 2,
        )
        jsonl = try ConversationFileWriter.appending(
            ConversationEntry(id: aId, parentId: uId, timestamp: ConversationTimestamp.string(milliseconds: creationMs + 2), body: .message(.assistant(reply))),
            to: jsonl,
        )
        let package = ConversationPackage.packageURL(root: root, conversationId: id, creationMilliseconds: creationMs)
        try ConversationPackage.write(jsonl: jsonl, attachments: [:], to: package)
        let conversation = Conversation.inMemory(id: id, creation: creation)
        conversation.update(\.title, to: "Unopened 6.0 Chat")
        conversation.update(\.modelId, to: model.id)
        conversation.update(\.shouldAutoRename, to: false)
        manager.files.made(conversation, info: ConversationInfo(title: "Unopened 6.0 Chat", autoRename: false))
        manager.scanAll()
        #expect(ConversationSessionManager.shared.cachedSession(for: id) == nil)
        #expect(manager.files.known(id) == .described)

        try await withAsyncWindow(makeKey: true) { _, controller in
            // 1. Trigger "Generate New Title" directly from the menu (runs inside Indicator.progress's Task.detached).
            let menu = try #require(manager.menu(forConversation: id, view: controller.view))
            #expect(ConversationSessionManager.shared.cachedSession(for: id) == nil, "building the menu leaves the session unopened")
            let regenerate = try #require(Self.findAction(in: menu, title: String(localized: "Generate New Title")))
            regenerate.performWithSender(nil, target: nil)

            try await ConvTest.waitUntil(timeout: .seconds(10)) { Self.listed(id)?.title == "Kyoto Weekend" }
            try await ConvTest.waitUntil(timeout: .seconds(5)) { controller.presentedViewController == nil }
            #expect(seenRequests.all.contains { $0.contains("Plan a weekend in Kyoto") && $0.contains("Fushimi Inari") })

            // 2. Close session again so it is unopened, then run Generate Chat Template via Indicator.progress.
            ConversationDataAreaSessionTests.close(id)
            #expect(ConversationSessionManager.shared.cachedSession(for: id) == nil)
            let updatedConv = try #require(manager.conversation(identifier: id))
            let templateOutcome = DataAreaNotes<Result<ChatTemplate, Error>>()
            Indicator.progress(title: "Generating Template", controller: controller) { completion in
                let result = await withCheckedContinuation { cont in
                    ChatTemplateManager.shared.createTemplateFromConversation(updatedConv, model: model.id) { cont.resume(returning: $0) }
                }
                templateOutcome.add(result)
                await completion {}
            }
            try await ConvTest.waitUntil(timeout: .seconds(10)) { !templateOutcome.all.isEmpty }
            try await ConvTest.waitUntil(timeout: .seconds(5)) { controller.presentedViewController == nil }
            let template = try #require(templateOutcome.all.first).get()
            #expect(template.name == "Kyoto Planner")
            #expect(template.prompt == "Help plan trips to Kyoto.")
        }
    }

    // MARK: 2. H2 + M7 — Duplicate Failure + Immediate Selection Leaves Zero Empty Packages

    @Test @MainActor
    func `duplicate failure with immediate selection leaves no empty package and closed session skips openOnQueue`() async throws {
        let sandbox = try DataAreaSandbox("c36-h2-m7-duplicate")
        defer { sandbox.finish() }
        let downloads = DataAreaNotes<String>()
        let area = try ConvArea.iCloudArea(sandbox, downloads: downloads)
        let root = area.conversationsURL

        let manager = ConversationManager.shared
        let modelManager = ModelManager.shared
        let model = CloudModel(
            deviceId: Storage.deviceId, model_identifier: "gpt-4.1", endpoint: KWWKParity.endpoint, token: KWWKParity.token,
            bodyFields: "", context: .medium_64k, capabilities: [.tool], response_format: .chatCompletions,
        )
        modelManager.insertCloudModel(model)

        let originalSource = FDConvSession.packageRootSource
        let originalSwitch = ConversationSessionManager.usesConversationFile
        let originalForbids = DataAreaQueue.forbidsMainThreadWaits
        let originalDelay = DataAreaFiles.coordinationDelay

        FDConvSession.packageRootSource = .init(resolve: { root }, state: { .ready(root) })
        ConversationSessionManager.usesConversationFile = { true }
        DataAreaQueue.forbidsMainThreadWaits = true
        DataAreaFiles.coordinationDelay = 0.05

        var trackedIds: [Conversation.ID] = []
        defer {
            DataAreaFiles.coordinationDelay = originalDelay
            DataAreaQueue.forbidsMainThreadWaits = originalForbids
            for id in trackedIds {
                ConversationDataAreaSessionTests.close(id)
                try? DataAreaQueue.conversation(id).run {}
            }
            ConversationSessionManager.usesConversationFile = originalSwitch
            FDConvSession.packageRootSource = originalSource
            modelManager.removeCloudModel(identifier: model.id)
            manager.files.reset()
            manager.scanAll()
        }

        // Case A: source package is not downloaded (FDConvStore.duplicate returns .failure).
        let undownloadedId = F.newId()
        trackedIds.append(undownloadedId)
        let undownloadedConv = Conversation.inMemory(id: undownloadedId, creation: ConvArea.creation())
        manager.files.made(undownloadedConv, info: ConversationInfo(title: "Cloud Only"))
        manager.scanAll()
        let undownloadedPkg = ConversationPackage.packageURL(root: root, conversationId: undownloadedId, creationMilliseconds: F.creationMs)
        _ = try F.placeholder(for: undownloadedPkg)

        let copyIdA = try #require(manager.duplicateConversation(identifier: undownloadedId))
        trackedIds.append(copyIdA)
        // Immediately select the copy and start a send before duplicate finishes failing.
        let copySessionA = ConversationSessionManager.shared.session(for: copyIdA)
        let script = Script([.stream(Script.text("Should never send"))])
        copySessionA.engine?.httpClient = script
        copySessionA.models.chat = model.id
        let sendDone = ConvTest.Flag()
        copySessionA.doInfere(modelID: model.id, inputObject: .init(text: "Hello failed copy", options: [.tools: .bool(false)])) {
            sendDone.value = true
        }

        try await ConvTest.waitUntil(timeout: .seconds(10)) {
            Self.listed(copyIdA) == nil && ConversationSessionManager.shared.cachedSession(for: copyIdA) == nil && sendDone.value
        }
        try await DataAreaQueue.conversation(copyIdA).perform {}
        #expect(FDConvStore.packages(root: root).isEmpty, "no empty .fdconv package created after failed duplicate")
        #expect(script.bodies.isEmpty, "send on failed duplicate was cancelled")

        // Case B: source has no package on disk (FDConvStore.duplicate returns .success(nil)).
        let missingSourceId = F.newId()
        trackedIds.append(missingSourceId)
        manager.files.made(Conversation.inMemory(id: missingSourceId, creation: ConvArea.creation(F.creationMs + 2000)), info: ConversationInfo(title: "Missing File"))
        manager.scanAll()
        let copyIdB = try #require(manager.duplicateConversation(identifier: missingSourceId))
        trackedIds.append(copyIdB)
        _ = ConversationSessionManager.shared.session(for: copyIdB)

        try await ConvTest.waitUntil(timeout: .seconds(10)) {
            Self.listed(copyIdB) == nil && ConversationSessionManager.shared.cachedSession(for: copyIdB) == nil
        }
        try await DataAreaQueue.conversation(copyIdB).perform {}
        #expect(FDConvStore.packages(root: root).isEmpty, "no empty .fdconv package created when source returned nil")

        // Case C (M7): session closed while startOpening is still waiting on its queue skips openOnQueue entirely.
        let closedId = F.newId()
        trackedIds.append(closedId)
        manager.files.made(Conversation.inMemory(id: closedId, creation: ConvArea.creation(F.creationMs + 3000)), info: ConversationInfo(title: "Closed Before Open"))
        manager.scanAll()
        let gate = DispatchSemaphore(value: 0)
        DataAreaQueue.conversation(closedId).enqueue { gate.wait() }
        let closedSession = ConversationSessionManager.shared.session(for: closedId)
        #expect(closedSession.engine?.isOpening == true)
        closedSession.engine?.close()
        ConversationSessionManager.shared.invalidateSession(for: closedId)
        gate.signal()
        try await DataAreaQueue.conversation(closedId).perform {}
        #expect(FDConvStore.packages(root: root).isEmpty, "closed session never ran openOnQueue to create a package")
    }

    // MARK: 3. H3 — Delete While isOpeningDataArea == true

    @Test @MainActor
    func `creating and deleting a conversation while isOpeningDataArea leaves no orphan package and stops queued send`() async throws {
        let sandbox = try DataAreaSandbox("c36-h3-delete-opening")
        defer { sandbox.finish() }

        let areaRoot = sandbox.container.appendingPathComponent("FlowDown", isDirectory: true)
        let conversationsURL = areaRoot.appendingPathComponent("Conversations", isDirectory: true)
        try FileManager.default.createDirectory(at: conversationsURL, withIntermediateDirectories: true)
        let formatURL = areaRoot.appendingPathComponent(DataAreaFormat.fileName, isDirectory: false)
        let formatPlaceholder = try F.placeholder(for: formatURL)

        final class LaunchBox: @unchecked Sendable {
            let lock = NSLock()
            let setupQueue = DispatchQueue(label: "wiki.qaq.flowdown.test.c36-h3", qos: .userInitiated)
            var area: (any DataArea)?
            var opened: URL?
            var failed = false
        }
        let launchBox = LaunchBox()
        let environment = sandbox.environment(iCloud: true, syncEnabled: true)
        let directories = sandbox.directories
        let prepareOnce: @Sendable () throws -> URL = {
            if let url = launchBox.lock.withLock({ launchBox.opened }) { return url }
            return try DataAreaQueue.offMain("open test data area for H3") {
                try launchBox.setupQueue.sync {
                    if let url = launchBox.lock.withLock({ launchBox.opened }) { return url }
                    do {
                        let result = try DataAreaSetup.run(environment: environment, directories: directories, post: false, formatDownloadWait: 5)
                        launchBox.lock.withLock {
                            launchBox.area = result.area
                            launchBox.opened = result.area.conversationsURL
                        }
                        return result.area.conversationsURL
                    } catch {
                        launchBox.lock.withLock { launchBox.failed = true }
                        throw error
                    }
                }
            }
        }

        let manager = ConversationManager.shared
        let modelManager = ModelManager.shared
        let model = CloudModel(
            deviceId: Storage.deviceId, model_identifier: "gpt-4.1", endpoint: KWWKParity.endpoint, token: KWWKParity.token,
            bodyFields: "", context: .medium_64k, capabilities: [.tool], response_format: .chatCompletions,
        )
        modelManager.insertCloudModel(model)

        let originalSource = FDConvSession.packageRootSource
        let originalSwitch = ConversationSessionManager.usesConversationFile
        let originalPrepare = ConversationManager.prepareDataAreaAtLaunch
        let originalForbids = DataAreaQueue.forbidsMainThreadWaits

        FDConvSession.packageRootSource = .init(
            resolve: prepareOnce,
            state: {
                launchBox.lock.withLock {
                    if let url = launchBox.opened { return .ready(url) }
                    return launchBox.failed ? .unavailable : .opening
                }
            },
        )
        ConversationSessionManager.usesConversationFile = { true }
        ConversationManager.prepareDataAreaAtLaunch = { _ = try prepareOnce() }
        DataAreaQueue.forbidsMainThreadWaits = true
        manager.files.reset()

        var createdId: Conversation.ID?
        defer {
            DataAreaQueue.forbidsMainThreadWaits = originalForbids
            if FileManager.default.fileExists(atPath: formatPlaceholder.path) {
                try? Data(#"{"version":1}"#.utf8).write(to: formatURL, options: .atomic)
                try? FileManager.default.removeItem(at: formatPlaceholder)
            }
            launchBox.setupQueue.sync {}
            if let area = launchBox.lock.withLock({ launchBox.area }) { sandbox.track(area) }
            if let id = createdId {
                ConversationDataAreaSessionTests.close(id)
                try? DataAreaQueue.conversation(id).run {}
            }
            ConversationManager.prepareDataAreaAtLaunch = originalPrepare
            ConversationSessionManager.usesConversationFile = originalSwitch
            FDConvSession.packageRootSource = originalSource
            modelManager.removeCloudModel(identifier: model.id)
            manager.files.reset()
            manager.scanAll()
        }

        ConversationManager.listConversationFilesAtLaunch()
        #expect(manager.isOpeningDataArea)

        // Create a conversation with a title (queues FDConvStore.describe) and start a send while data area is opening.
        let conversation = manager.createNewConversation {
            $0.update(\.title, to: "Delete While Opening")
            $0.update(\.modelId, to: model.id)
            $0.update(\.shouldAutoRename, to: false)
        }
        let id = conversation.id
        createdId = id
        let session = ConversationSessionManager.shared.session(for: id)
        let engine = try #require(session.engine)
        #expect(engine.isOpening)
        let script = Script([.stream(Script.text("Must never run"))])
        engine.httpClient = script
        session.models.chat = model.id
        let sendDone = ConvTest.Flag()
        session.doInfere(modelID: model.id, inputObject: .init(text: "Queued before delete", options: [.tools: .bool(false)])) {
            sendDone.value = true
        }

        // Delete while isOpeningDataArea is STILL true.
        #expect(manager.isOpeningDataArea)
        manager.deleteConversation(identifier: id)

        // Immediately stopped, closed, and invalidated before format.json even arrives.
        #expect(Self.listed(id) == nil)
        #expect(ConversationSessionManager.shared.cachedSession(for: id) == nil)
        #expect(engine.store.isClosed)
        try await ConvTest.waitUntil(timeout: .seconds(2)) { sendDone.value }
        #expect(script.bodies.isEmpty)

        // Deliver format.json so data area finishes opening and deferred delete runs.
        try Data(#"{"version":1}"#.utf8).write(to: formatURL, options: .atomic)
        try FileManager.default.removeItem(at: formatPlaceholder)
        await manager.conversationFilesListed()

        let marker = ConversationDeletion.markerURL(root: conversationsURL, conversationId: id)
        let package = FDConvStore.packageURL(conversationId: id, creation: conversation.creation, root: conversationsURL)
        try await ConvTest.waitUntil(timeout: .seconds(10)) { F.exists(marker) && !F.exists(package) }
        try await DataAreaQueue.conversation(id).perform {}

        #expect(!F.exists(package), "no orphan package left on disk after delete during isOpeningDataArea")
        #expect(FDConvStore.packages(root: conversationsURL).isEmpty)
        #expect(FDConvStore.pendingDeletions(in: FDConvSession.pendingDeletionsURL(root: conversationsURL)).isEmpty)
        #expect(script.bodies.isEmpty, "queued send never ran after data area opened")
    }

    // MARK: 4. H4 — Background Shortcuts Flush Writes Before Returning

    @Test @MainActor
    func `background Shortcuts persist package and messages on disk before returning`() async throws {
        let sandbox = try DataAreaSandbox("c36-h4-shortcuts")
        defer { sandbox.finish() }
        let area = try ConvArea.area(sandbox)
        let root = area.conversationsURL

        let manager = ConversationManager.shared
        let originalSource = FDConvSession.packageRootSource
        let originalSwitch = ConversationSessionManager.usesConversationFile
        let originalForbids = DataAreaQueue.forbidsMainThreadWaits
        let originalDelay = DataAreaFiles.coordinationDelay

        FDConvSession.packageRootSource = .init(resolve: { root }, state: { .ready(root) })
        ConversationSessionManager.usesConversationFile = { true }
        DataAreaQueue.forbidsMainThreadWaits = true
        DataAreaFiles.coordinationDelay = 0.15

        var createdIds: [Conversation.ID] = []
        let template = ChatTemplate(id: UUID(), name: "Shortcut Disk Template", prompt: "Always answer concisely.", inheritApplicationPrompt: false)
        ChatTemplateManager.shared.addTemplate(template)
        defer {
            DataAreaFiles.coordinationDelay = originalDelay
            DataAreaQueue.forbidsMainThreadWaits = originalForbids
            for id in createdIds {
                ConversationDataAreaSessionTests.close(id)
                try? DataAreaQueue.conversation(id).run {}
            }
            ChatTemplateManager.shared.remove(for: template.id)
            ConversationSessionManager.usesConversationFile = originalSwitch
            FDConvSession.packageRootSource = originalSource
            manager.files.reset()
            manager.scanAll()
        }

        try await STTest.withNoGuideMessage {
            let snapshot = STTest.snapshot(cloudModels: [STTest.cloudModel(id: "shortcut-h4-model", identifier: "fast-1", name: "Fast Model")], defaultModel: "shortcut-h4-model")
            try await STTest.withSnapshot(snapshot) {
                // 1. CreateNewConversationIntent with template + custom title.
                let createdEntity = try #require(try await STTest.make(CreateNewConversationIntent()) {
                    $0.switchToConversation = false
                    $0.template = .init(template: template)
                    $0.model = .init(id: "shortcut-h4-model", displayName: "Fast Model", source: .cloud)
                    $0.title = "Shortcut Created"
                }.perform().value)
                createdIds.append(createdEntity.id)

                // Immediately inspect disk directly without any extra queue barrier.
                let createdConv = try #require(manager.conversation(identifier: createdEntity.id))
                let createdPkg = FDConvStore.packageURL(conversationId: createdConv.id, creation: createdConv.creation, root: root)
                let createdData = try Data(contentsOf: ConversationPackage.jsonlURL(package: createdPkg))
                let createdContents = ConversationFileContents.parse(createdData)
                #expect(ConversationInfo(contents: createdContents).title == "Shortcut Created")
                let createdText = String(decoding: createdData, as: UTF8.self)
                #expect(createdText.contains("Always answer concisely."))

                // 2. ContinueConversationIntent on that conversation.
                let deps = STTest.dependencies(defaultModelID: "shortcut-h4-model", responseText: "Shortcut reply")
                try await STTest.withDependencies(deps) {
                    let reply = try await STTest.make(ContinueConversationIntent()) {
                        $0.conversation = .init(conversation: createdConv)
                        $0.message = "Follow-up from Shortcut"
                    }.perform().value
                    #expect(reply == "Shortcut reply")
                }

                // Immediately inspect disk directly without any extra queue barrier.
                let continuedText = String(decoding: try Data(contentsOf: ConversationPackage.jsonlURL(package: createdPkg)), as: UTF8.self)
                #expect(continuedText.contains("Follow-up from Shortcut"))
                #expect(continuedText.contains("Shortcut reply"))

                // 3. persistQuickReplyConversation.
                let quickConv = await InferenceIntentHandler.persistQuickReplyConversation(
                    modelIdentifier: "shortcut-h4-model",
                    userMessage: "Quick question",
                    attachments: [],
                    response: "Quick answer",
                    reasoning: "",
                    date: Date(timeIntervalSince1970: 1_700_000_000),
                    titleSource: "Quick question",
                )
                createdIds.append(quickConv.id)

                // Immediately inspect disk directly without any extra queue barrier.
                let quickPkg = FDConvStore.packageURL(conversationId: quickConv.id, creation: quickConv.creation, root: root)
                let quickData = try Data(contentsOf: ConversationPackage.jsonlURL(package: quickPkg))
                let quickContents = ConversationFileContents.parse(quickData)
                #expect(ConversationInfo(contents: quickContents).title == "Quick question")
                #expect(ConversationInfo(contents: quickContents).icon == .emoji(InferenceIntentHandler.quickReplyIconEmoji))
                let quickText = String(decoding: quickData, as: UTF8.self)
                #expect(quickText.contains("Quick question"))
                #expect(quickText.contains("Quick answer"))
            }
        }
    }

    // MARK: 5a. M1 + M5 — Cancellation During Slow Open & Multi-Attachment Write, Plus Post-Await Store Close

    @Test @MainActor
    func `cancellation during slow open or multi-attachment write stops immediately and closed store throws post-await`() async throws {
        let sandbox = try DataAreaSandbox("c36-m1-m5-cancel")
        defer { sandbox.finish() }
        let area = try ConvArea.area(sandbox)
        let root = area.conversationsURL

        let manager = ConversationManager.shared
        let modelManager = ModelManager.shared
        let model = CloudModel(
            deviceId: Storage.deviceId, model_identifier: "gpt-4.1", endpoint: KWWKParity.endpoint, token: KWWKParity.token,
            bodyFields: "", context: .medium_64k, capabilities: [.tool, .visual], response_format: .chatCompletions,
        )
        modelManager.insertCloudModel(model)

        let originalSource = FDConvSession.packageRootSource
        let originalSwitch = ConversationSessionManager.usesConversationFile
        let originalForbids = DataAreaQueue.forbidsMainThreadWaits
        let originalDelay = DataAreaFiles.coordinationDelay
        let originalObserver = Indicator.presentObserver

        FDConvSession.packageRootSource = .init(resolve: { root }, state: { .ready(root) })
        ConversationSessionManager.usesConversationFile = { true }
        DataAreaQueue.forbidsMainThreadWaits = true

        var createdIds: [Conversation.ID] = []
        let presentedIndicators = DataAreaNotes<String>()
        Indicator.presentObserver = { title, _ in presentedIndicators.add(title) }

        defer {
            Indicator.presentObserver = originalObserver
            DataAreaFiles.coordinationDelay = originalDelay
            DataAreaQueue.forbidsMainThreadWaits = originalForbids
            for id in createdIds {
                ConversationDataAreaSessionTests.close(id)
                try? DataAreaQueue.conversation(id).run {}
            }
            ConversationSessionManager.usesConversationFile = originalSwitch
            FDConvSession.packageRootSource = originalSource
            modelManager.removeCloudModel(identifier: model.id)
            manager.files.reset()
            manager.scanAll()
        }

        // M1: cancel while waitUntilOpen is blocked on a slow queue -> wakes immediately WITHOUT waiting for openOnQueue.
        let slowId = F.newId()
        createdIds.append(slowId)
        manager.files.made(Conversation.inMemory(id: slowId, creation: ConvArea.creation()), info: ConversationInfo(title: "Slow Open"))
        manager.scanAll()

        let openGate = DispatchSemaphore(value: 0)
        DataAreaQueue.conversation(slowId).enqueue { openGate.wait() }
        defer { openGate.signal() }

        let slowSession = ConversationSessionManager.shared.session(for: slowId)
        let slowEngine = try #require(slowSession.engine)
        #expect(slowEngine.isOpening)
        let script = Script([.stream(Script.text("Never sent"))])
        slowEngine.httpClient = script
        slowSession.models.chat = model.id

        let sendDone = ConvTest.Flag()
        slowSession.doInfere(modelID: model.id, inputObject: .init(text: "Cancel during open", options: [.tools: .bool(false)])) {
            sendDone.value = true
        }
        // Let the send task reach waitUntilOpen(), then cancel while openGate is still held.
        try await Task.sleep(for: .milliseconds(50))
        let cancelStart = Date()
        slowSession.cancelCurrentTask {}
        try await ConvTest.waitUntil(timeout: .seconds(1)) { sendDone.value }
        #expect(Date().timeIntervalSince(cancelStart) < 0.8, "waitUntilOpen woke immediately on cancellation")
        #expect(slowEngine.isOpening, "openGate is still held; openOnQueue has not finished yet")
        #expect(script.bodies.isEmpty)
        #expect(!presentedIndicators.all.contains(String(localized: "Unable to Send")))
        openGate.signal()
        await slowSession.waitUntilOpen()

        // M1b: cancel during slow open whose openOnQueue falls back to .todaysPath or hits openError ->
        // must neither invoke 5.x doInfere nor present "Unable to Send".
        let unavailableId = F.newId()
        createdIds.append(unavailableId)
        manager.files.made(Conversation.inMemory(id: unavailableId, creation: ConvArea.creation(F.creationMs + 1000)), info: ConversationInfo(title: "Corrupt Open"))
        manager.scanAll()
        let badPkg = ConversationPackage.packageURL(root: root, conversationId: unavailableId, creationMilliseconds: F.creationMs + 1000)
        // Write a package with a mismatched header id so hadPackage == true and openOnQueue returns .unavailable.
        try ConversationPackage.write(jsonl: try F.jsonl(id: F.newId(), entries: [], creationMs: F.creationMs + 1000), attachments: [:], to: badPkg)
        let errGate = DispatchSemaphore(value: 0)
        DataAreaQueue.conversation(unavailableId).enqueue { errGate.wait() }
        defer { errGate.signal() }
        let errSession = ConversationSessionManager.shared.session(for: unavailableId)
        let errDone = ConvTest.Flag()
        errSession.doInfere(modelID: model.id, inputObject: .init(text: "Cancel before openError", options: [.tools: .bool(false)])) {
            errDone.value = true
        }
        try await Task.sleep(for: .milliseconds(40))
        errSession.cancelCurrentTask {}
        errGate.signal()
        try await ConvTest.waitUntil(timeout: .seconds(2)) { errDone.value }
        await errSession.waitUntilOpen()
        #expect(errSession.engine?.openError != nil)
        #expect(!presentedIndicators.all.contains(String(localized: "Unable to Send")), "cancelled send must not present Unable to Send on openError")
        try await ConvTest.runOffMain { try? DataAreaFiles.remove(badPkg) }

        // M1c: cancel during slow open that falls back to .todaysPath -> must NOT invoke 5.x doInfere.
        let fallbackConv = sdb.conversationMake { $0.update(\.title, to: "Cancel Before Fallback") }
        let fbId = fallbackConv.id
        createdIds.append(fbId)
        defer { sdb.conversationRemove(conversationWith: fbId) }
        manager.scanAll()
        let savedSource = FDConvSession.packageRootSource
        FDConvSession.packageRootSource = .init(resolve: { throw CocoaError(.fileWriteNoPermission) }, state: { .ready(root) })
        let fbGate = DispatchSemaphore(value: 0)
        DataAreaQueue.conversation(fbId).enqueue { fbGate.wait() }
        defer {
            fbGate.signal()
            FDConvSession.packageRootSource = savedSource
        }
        let fbSession = ConversationSessionManager.shared.session(for: fbId)
        let fbDone = ConvTest.Flag()
        fbSession.doInfere(modelID: model.id, inputObject: .init(text: "Cancel before todaysPath", options: [.tools: .bool(false)])) {
            fbDone.value = true
        }
        try await Task.sleep(for: .milliseconds(40))
        fbSession.cancelCurrentTask {}
        fbGate.signal()
        try await ConvTest.waitUntil(timeout: .seconds(2)) { fbDone.value }
        await fbSession.waitUntilOpen()
        FDConvSession.packageRootSource = savedSource
        #expect(fbSession.engine == nil, "session fell back to todaysPath")
        #expect(!sdb.listMessages(within: fbId).contains { $0.role == .user && $0.document == "Cancel before todaysPath" }, "cancelled send did not forward to 5.x doInfere")

        // M5a: cancel during slow multi-attachment write skips remaining attachments and user message append.
        let attConv = manager.createNewConversation {
            $0.update(\.title, to: "Multi Attachment Cancel")
            $0.update(\.modelId, to: model.id)
            $0.update(\.shouldAutoRename, to: false)
        }
        createdIds.append(attConv.id)
        let attSession = ConversationSessionManager.shared.session(for: attConv.id)
        await attSession.waitUntilOpen()
        let attEngine = try #require(attSession.engine)
        let attScript = Script([.stream(Script.text("Should not send"))])
        attEngine.httpClient = attScript
        attSession.models.chat = model.id

        let editorStorage = TemporaryStorage(id: "c36-m5-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: editorStorage.storageDir) }
        let att1 = try #require(await RichEditorView.Object.Attachment.makeImageAttachment(data: FDConvGeneratedImageTests.png(1), storage: editorStorage))
        let att2 = try #require(await RichEditorView.Object.Attachment.makeImageAttachment(data: FDConvGeneratedImageTests.png(2), storage: editorStorage))
        let att3 = try #require(await RichEditorView.Object.Attachment.makeImageAttachment(data: FDConvGeneratedImageTests.png(3), storage: editorStorage))

        DataAreaFiles.coordinationDelay = 0.25
        let attSendDone = ConvTest.Flag()
        attSession.doInfere(
            modelID: model.id,
            inputObject: .init(text: "Three attachments cancelled", attachments: [att1, att2, att3], options: [.tools: .bool(false)]),
        ) { attSendDone.value = true }
        try await Task.sleep(for: .milliseconds(80))
        attSession.cancelCurrentTask {}
        try await ConvTest.waitUntil(timeout: .seconds(5)) { attSendDone.value }
        DataAreaFiles.coordinationDelay = nil
        try await DataAreaQueue.conversation(attConv.id).perform {}

        #expect(!attSession.messages.contains { $0.role == .user && $0.document == "Three attachments cancelled" })
        #expect(attScript.bodies.isEmpty)
        let attachmentsDir = attEngine.store.packageURL.appendingPathComponent(ConversationFileFormat.attachmentsDirectoryName, isDirectory: true)
        let writtenFiles = (try? FileManager.default.contentsOfDirectory(atPath: attachmentsDir.path)) ?? []
        #expect(writtenFiles.count < 6, "remaining attachments were skipped after cancel (wrote \(writtenFiles.count))")

        // M5b: FDConvStore.storeAttachmentWaitingForFile and appendWaitingForFile throw StoreError.closed if closed mid-await.
        let storeId = F.newId()
        createdIds.append(storeId)
        let store = try await ConvTest.runOffMain { try FDConvStore.open(conversationId: storeId, creation: ConvArea.creation(F.creationMs + 5000), root: root) }
        let initialLineCount = store.contents.lines.count
        let storeGate = DispatchSemaphore(value: 0)
        DataAreaQueue.conversation(storeId).enqueue { storeGate.wait() }
        let attTask = Task { @MainActor in
            let png = FDConvGeneratedImageTests.png(9)
            return try await store.storeAttachmentWaitingForFile(png, type: ConversationAttachmentFile.detectType(png))
        }
        let appendTask = Task { @MainActor in
            let msg = PIUserMessage(content: .text("Closed mid-await"), timestamp: ConversationTimestamp.milliseconds(of: Date()))
            _ = try await store.appendWaitingForFile([FDConvStore.Record(parentId: nil, body: .message(.user(msg)))], keepingLastLineOnActiveBranch: false)
        }
        try await Task.sleep(for: .milliseconds(40))
        store.close()
        storeGate.signal()

        await #expect(throws: FDConvStore.StoreError.closed(storeId.lowercased())) { _ = try await attTask.value }
        await #expect(throws: FDConvStore.StoreError.closed(storeId.lowercased())) { try await appendTask.value }
        #expect(store.contents.lines.count == initialLineCount, "closed store did not mutate contents after await")
    }

    // MARK: 5b. M2 — .todaysPath Fallback Replays Queued Rows, Attachments, and Metadata Edits

    @Test @MainActor
    func `todaysPath fallback replays queued rows, attachments, and describe edits into database`() async throws {
        let sandbox = try DataAreaSandbox("c36-m2-todays-path")
        defer { sandbox.finish() }
        let area = try ConvArea.area(sandbox)
        let root = area.conversationsURL

        let manager = ConversationManager.shared
        let originalSource = FDConvSession.packageRootSource
        let originalSwitch = ConversationSessionManager.usesConversationFile
        let originalForbids = DataAreaQueue.forbidsMainThreadWaits

        let failOpen = OSAllocatedUnfairLock(initialState: false)
        FDConvSession.packageRootSource = .init(
            resolve: {
                if failOpen.withLock({ $0 }) { throw CocoaError(.fileWriteNoPermission) }
                return root
            },
            state: { .ready(root) },
        )
        ConversationSessionManager.usesConversationFile = { true }
        DataAreaQueue.forbidsMainThreadWaits = true

        var createdId: Conversation.ID?
        defer {
            DataAreaQueue.forbidsMainThreadWaits = originalForbids
            if let id = createdId {
                ConversationDataAreaSessionTests.close(id)
                sdb.conversationRemove(conversationWith: id)
                try? DataAreaQueue.conversation(id).run {}
            }
            ConversationSessionManager.usesConversationFile = originalSwitch
            FDConvSession.packageRootSource = originalSource
            manager.files.reset()
            manager.scanAll()
        }

        // Seed a conversation in sdb, gate its conversation queue, then force packageRoot() to fail -> .todaysPath.
        let conv = sdb.conversationMake {
            $0.update(\.title, to: "Before Fallback")
            $0.update(\.isFavorite, to: false)
        }
        let id = conv.id
        createdId = id
        manager.scanAll()

        let gate = DispatchSemaphore(value: 0)
        DataAreaQueue.conversation(id).enqueue { gate.wait() }
        defer { gate.signal() }
        failOpen.withLock { $0 = true }

        let session = ConversationSessionManager.shared.session(for: id)
        let engine = try #require(session.engine)
        #expect(engine.isOpening)

        let editorStorage = TemporaryStorage(id: "c36-m2-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: editorStorage.storageDir) }
        let attachment = try #require(await RichEditorView.Object.Attachment.makeImageAttachment(data: FDConvGeneratedImageTests.png(7), storage: editorStorage))

        // Queue rows, attachments, and metadata edits while opening.
        session.appendNewMessage(role: .system) { $0.update(\.document, to: "Fallback system") }
        session.appendNewMessage(role: .hint) { $0.update(\.document, to: "Fallback hint") }
        let userRow = session.appendNewMessage(role: .user) { $0.update(\.document, to: "Fallback question") }
        session.addAttachments([attachment], to: userRow)
        session.appendNewMessage(role: .assistant) { $0.update(\.document, to: "Fallback answer") }
        session.save()
        manager.editConversation(identifier: id) {
            $0.update(\.title, to: "Replayed Fallback Title")
            $0.update(\.isFavorite, to: true)
        }

        // Let openOnQueue fail and finishOpening run .todaysPath fallback.
        gate.signal()
        await session.waitUntilOpen()

        #expect(session.engine == nil, "session fell back to today's path")
        let storedConv = try #require(sdb.conversationWith(identifier: id))
        #expect(storedConv.title == "Replayed Fallback Title")
        #expect(storedConv.isFavorite == true)
        let storedMessages = sdb.listMessages(within: id)
        #expect(storedMessages.map(\.document) == ["Fallback system", "Fallback hint", "Fallback question", "Fallback answer"])
        #expect(session.messages.map(\.document) == ["Fallback system", "Fallback hint", "Fallback question", "Fallback answer"])
        #expect(session.attachments(for: userRow.objectId).count == 1)
    }

    // MARK: 5c. M3 + L2 — .notDownloaded Handling Across Callers and showsMessages

    @Test @MainActor
    func `notDownloaded conversation fails explicitly across export, link router, intent, template, and menu without triggering download in showsMessages`() async throws {
        let sandbox = try DataAreaSandbox("c36-m3-l2-not-downloaded")
        defer { sandbox.finish() }
        let downloads = DataAreaNotes<String>()
        let area = try ConvArea.iCloudArea(sandbox, downloads: downloads)
        let root = area.conversationsURL

        let manager = ConversationManager.shared
        let modelManager = ModelManager.shared
        let model = CloudModel(
            deviceId: Storage.deviceId, model_identifier: "gpt-4.1", endpoint: KWWKParity.endpoint, token: KWWKParity.token,
            bodyFields: "", context: .medium_64k, capabilities: [.tool], response_format: .chatCompletions,
        )
        modelManager.insertCloudModel(model)

        let originalDefaultModel = ModelManager.ModelIdentifier.defaultModelForConversation
        let originalSource = FDConvSession.packageRootSource
        let originalSwitch = ConversationSessionManager.usesConversationFile
        let originalForbids = DataAreaQueue.forbidsMainThreadWaits
        let originalPresentObserver = Indicator.presentObserver
        let originalProgressErrorObserver = Indicator.progressErrorObserver

        ModelManager.ModelIdentifier.defaultModelForConversation = model.id
        FDConvSession.packageRootSource = .init(resolve: { root }, state: { .ready(root) })
        ConversationSessionManager.usesConversationFile = { true }
        DataAreaQueue.forbidsMainThreadWaits = true

        let id = F.newId()
        let creation = ConvArea.creation()
        let conv = Conversation.inMemory(id: id, creation: creation)
        conv.update(\.title, to: "In iCloud Only")
        conv.update(\.modelId, to: model.id)
        manager.files.made(conv, info: ConversationInfo(title: "In iCloud Only"))
        manager.scanAll()
        let package = ConversationPackage.packageURL(root: root, conversationId: id, creationMilliseconds: F.creationMs)
        _ = try F.placeholder(for: package)

        defer {
            DataAreaQueue.forbidsMainThreadWaits = originalForbids
            Indicator.presentObserver = originalPresentObserver
            Indicator.progressErrorObserver = originalProgressErrorObserver
            ConversationDataAreaSessionTests.close(id)
            try? DataAreaQueue.conversation(id).run {}
            ConversationSessionManager.usesConversationFile = originalSwitch
            FDConvSession.packageRootSource = originalSource
            ModelManager.ModelIdentifier.defaultModelForConversation = originalDefaultModel
            modelManager.removeCloudModel(identifier: model.id)
            manager.files.reset()
            manager.scanAll()
        }

        // L2: showsMessages on a .notDownloaded placeholder does NOT trigger a download or read.
        let shown = FDConvSession.showsMessages(conversationId: id, creation: creation)
        #expect(shown == nil)
        try await DataAreaQueue.conversation(id).perform {}
        #expect(downloads.all.isEmpty, "showsMessages must not request download for a .notDownloaded conversation")

        // Open the session -> enters isWaitingForDownload state.
        let session = ConversationSessionManager.shared.session(for: id)
        await session.waitUntilOpen()
        let engine = try #require(session.engine)
        #expect(engine.isWaitingForDownload)
        let expectedText = String(localized: "This conversation is downloading from iCloud. Please try again shortly.")

        // 1. exportConversation returns .failure with downloading message instead of an empty export.
        let exportResult = await withCheckedContinuation { cont in
            manager.exportConversation(identifier: id, exportFormat: .markdown) { cont.resume(returning: $0) }
        }
        switch exportResult {
        case .success:
            Issue.record("exportConversation should fail on .notDownloaded")
        case let .failure(error):
            #expect(error.localizedDescription == expectedText)
        }

        // 2. FlowDownLinkRouter with messageID shows Downloading Conversation instead of Message Not Found.
        let notices = DataAreaNotes<(title: String, message: String?)>()
        Indicator.presentObserver = { title, message in notices.add((title, message)) }
        FlowDownLinkRouter.open(ConversationLink.Target(conversationID: id, messageID: "m1"), referencingView: nil)
        #expect(notices.all.contains { $0.title == String(localized: "Downloading Conversation") })
        #expect(!notices.all.contains { $0.title == String(localized: "Message Not Found") })
        #expect(FlowDownLinkRouter.takePendingFocus(for: id) == nil)

        // 3. ContinueConversationIntent throws explicit error and never calls the model.
        let inferCalls = OSAllocatedUnfairLock(initialState: 0)
        let deps = STTest.dependencies(defaultModelID: model.id) { _, _, _, _ in
            inferCalls.withLock { $0 += 1 }
            return makeResponseStream([.text("Should not happen")])
        }
        try await STTest.withDependencies(deps) {
            do {
                _ = try await STTest.make(ContinueConversationIntent()) {
                    $0.conversation = .init(conversation: conv)
                    $0.message = "Hello cloud"
                }.perform()
                Issue.record("ContinueConversationIntent should throw on .notDownloaded")
            } catch {
                #expect(error.localizedDescription == expectedText)
            }
        }
        #expect(inferCalls.withLock { $0 } == 0)

        // 4. ChatTemplateManager fails with downloading error instead of "not enough messages".
        let templateResult = await withCheckedContinuation { cont in
            ChatTemplateManager.shared.createTemplateFromConversation(conv, model: model.id) { cont.resume(returning: $0) }
        }
        switch templateResult {
        case .success:
            Issue.record("createTemplateFromConversation should fail on .notDownloaded")
        case let .failure(error):
            #expect(error.localizedDescription == expectedText)
        }

        // 5. Save Image and Generate New Title menu actions fail with downloading error via Indicator.progress.
        try await withAsyncWindow(makeKey: true) { _, controller in
            let progressErrors = DataAreaNotes<String>()
            Indicator.progressErrorObserver = { progressErrors.add($0.localizedDescription) }
            // Close session so menu treats the described data-area file as non-empty and shows Save Image / Generate New Title.
            ConversationDataAreaSessionTests.close(id)
            let menu = try #require(manager.menu(forConversation: id, view: controller.view))

            let saveSmall = try #require(Self.findAction(in: menu, title: ConversationCaptureView.LayoutPreset.small.displayName))
            saveSmall.performWithSender(nil, target: nil)
            try await ConvTest.waitUntil(timeout: .seconds(10)) { progressErrors.all.count == 1 }
            #expect(progressErrors.all.last == expectedText)
            if let presented = controller.presentedViewController {
                await withCheckedContinuation { cont in presented.dismiss(animated: false) { cont.resume() } }
            }

            let regenerate = try #require(Self.findAction(in: menu, title: String(localized: "Generate New Title")))
            regenerate.performWithSender(nil, target: nil)
            try await ConvTest.waitUntil(timeout: .seconds(10)) { progressErrors.all.count == 2 }
            #expect(progressErrors.all.last == expectedText)
            if let presented = controller.presentedViewController {
                await withCheckedContinuation { cont in presented.dismiss(animated: false) { cont.resume() } }
            }
        }
    }

    // MARK: 5d/5e/5f. M4, M6, L1 — Export Deleted While Opening, MessageListView Focus, and didEraseAllData

    @Test @MainActor
    func `export deleted while opening returns failure cleanly, MessageListView preserves pendingFocusMessageID, and didEraseAllData closes engine`() async throws {
        let sandbox = try DataAreaSandbox("c36-m4-m6-l1")
        defer { sandbox.finish() }
        let area = try ConvArea.area(sandbox)
        let root = area.conversationsURL

        let manager = ConversationManager.shared
        let originalSource = FDConvSession.packageRootSource
        let originalSwitch = ConversationSessionManager.usesConversationFile
        let originalForbids = DataAreaQueue.forbidsMainThreadWaits

        FDConvSession.packageRootSource = .init(resolve: { root }, state: { .ready(root) })
        ConversationSessionManager.usesConversationFile = { true }
        DataAreaQueue.forbidsMainThreadWaits = true

        var createdIds: [Conversation.ID] = []
        defer {
            DataAreaQueue.forbidsMainThreadWaits = originalForbids
            for id in createdIds {
                ConversationDataAreaSessionTests.close(id)
                try? DataAreaQueue.conversation(id).run {}
            }
            ConversationSessionManager.usesConversationFile = originalSwitch
            FDConvSession.packageRootSource = originalSource
            manager.files.reset()
            manager.scanAll()
        }

        // M4: exportConversation deleted while opening returns .failure without assertionFailure.
        let m4Id = F.newId()
        createdIds.append(m4Id)
        manager.files.made(Conversation.inMemory(id: m4Id, creation: ConvArea.creation()), info: ConversationInfo(title: "Delete Mid Export"))
        manager.scanAll()
        let m4Gate = DispatchSemaphore(value: 0)
        DataAreaQueue.conversation(m4Id).enqueue { m4Gate.wait() }
        defer { m4Gate.signal() }

        let exportOutcome = DataAreaNotes<Result<String, Error>>()
        manager.exportConversation(identifier: m4Id, exportFormat: .plainText) { exportOutcome.add($0) }
        manager.deleteConversation(identifier: m4Id)
        try await ConvTest.waitUntil(timeout: .seconds(5)) { !exportOutcome.all.isEmpty }
        m4Gate.signal()
        try await DataAreaQueue.conversation(m4Id).perform {}
        if case .success = exportOutcome.all.first {
            Issue.record("expected .failure when conversation was deleted while opening")
        }

        // M6: MessageListView keeps pendingFocusMessageID across loading row -> loaded rows and scrolls to target.
        let m6Conv = manager.createNewConversation { $0.update(\.title, to: "Deep Link Focus") }
        let m6Id = m6Conv.id
        createdIds.append(m6Id)
        let seeded = ConversationSessionManager.shared.session(for: m6Id)
        await seeded.waitUntilOpen()
        var targetMessageID: Message.ID?
        for index in 1 ... 12 {
            let user = ConvTest.append(seeded, .user, "Question \(index): " + String(repeating: "details ", count: 12))
            if index == 2 { targetMessageID = user.objectId }
            ConvTest.append(seeded, .assistant, "Answer \(index): " + String(repeating: "explanation ", count: 18))
        }
        seeded.save()
        try await DataAreaQueue.conversation(m6Id).perform {}
        let focusID = try #require(targetMessageID)
        ConversationDataAreaSessionTests.close(m6Id)

        let m6Gate = DispatchSemaphore(value: 0)
        DataAreaQueue.conversation(m6Id).enqueue { m6Gate.wait() }
        defer { m6Gate.signal() }

        try await withAsyncWindow(size: CGSize(width: 375, height: 300), makeKey: true) { _, controller in
            let openingSession = ConversationSessionManager.shared.session(for: m6Id)
            #expect(openingSession.engine?.isOpening == true)
            let listView = MessageListView()
            listView.frame = CGRect(x: 0, y: 0, width: 375, height: 300)
            controller.view.addSubview(listView)
            listView.session = openingSession
            listView.layoutIfNeeded()

            // Wait for the first load to finish displaying the loading activity row (alpha == 1, isFirstLoad == false).
            try await ConvTest.waitUntil(timeout: .seconds(5)) { listView.alpha == 1 }
            listView.focus(onMessage: focusID)
            try await Task.sleep(for: .milliseconds(80))
            #expect(listView.pendingFocusMessageID == focusID, "pendingFocusMessageID must survive until target row renders")

            // Unblock open so real messages arrive on the non-first-load branch of present().
            m6Gate.signal()
            await openingSession.waitUntilOpen()
            try await ConvTest.waitUntil(timeout: .seconds(10)) {
                listView.pendingFocusMessageID == nil && listView.entries.count >= 20
            }
            listView.layoutIfNeeded()
            listView.listView.layoutIfNeeded()
            let maxY = listView.listView.maximumContentOffset.y
            #expect(maxY > 100, "list overflows viewport height (\(maxY))")
            #expect(listView.listView.contentOffset.y < maxY - 20, "list scrolled to target message instead of bottom (\(listView.listView.contentOffset.y) vs \(maxY))")
            listView.removeFromSuperview()
        }

        // L1: ConversationManager.didEraseAllData closes the engine before invalidating the session.
        let l1Conv = manager.createNewConversation { $0.update(\.title, to: "Erase All Close") }
        createdIds.append(l1Conv.id)
        let l1Session = ConversationSessionManager.shared.session(for: l1Conv.id)
        await l1Session.waitUntilOpen()
        let l1Engine = try #require(l1Session.engine)
        #expect(!l1Engine.store.isClosed)
        manager.didEraseAllData(erasedConversations: [l1Conv.id])
        #expect(l1Engine.store.isClosed)
        #expect(ConversationSessionManager.shared.cachedSession(for: l1Conv.id) == nil)
    }

    // MARK: 6. Reopen Attachments (loadAttachments) & Erase + Watcher Concurrency Under coordinationDelay

    @Test @MainActor
    func `reopen with attachments covers async loadAttachments and erase plus watcher concurrency under coordinationDelay`() async throws {
        let sandbox = try DataAreaSandbox("c36-g6-attachments-erase")
        defer { sandbox.finish() }
        let area = try ConvArea.area(sandbox)
        let root = area.conversationsURL

        let manager = ConversationManager.shared
        let originalSource = FDConvSession.packageRootSource
        let originalSwitch = ConversationSessionManager.usesConversationFile
        let originalForbids = DataAreaQueue.forbidsMainThreadWaits
        let originalDelay = DataAreaFiles.coordinationDelay
        let originalProbe = DataAreaFiles.threadProbe
        let probe = DataAreaNotes<Bool>()

        FDConvSession.packageRootSource = .init(resolve: { root }, state: { .ready(root) })
        ConversationSessionManager.usesConversationFile = { true }
        DataAreaQueue.forbidsMainThreadWaits = true
        DataAreaFiles.threadProbe = { probe.add($0) }

        var createdIds: [Conversation.ID] = []
        defer {
            DataAreaFiles.coordinationDelay = originalDelay
            DataAreaFiles.threadProbe = originalProbe
            DataAreaQueue.forbidsMainThreadWaits = originalForbids
            for id in createdIds {
                ConversationDataAreaSessionTests.close(id)
                try? DataAreaQueue.conversation(id).run {}
            }
            ConversationSessionManager.usesConversationFile = originalSwitch
            FDConvSession.packageRootSource = originalSource
            manager.files.reset()
            manager.scanAll()
        }

        // Part A: Reopen a conversation with attachments under coordinationDelay and exercise async loadAttachments().
        let attConv = manager.createNewConversation { $0.update(\.title, to: "Slow Attachments") }
        let attId = attConv.id
        createdIds.append(attId)
        let initialSession = ConversationSessionManager.shared.session(for: attId)
        await initialSession.waitUntilOpen()

        let png1 = FDConvGeneratedImageTests.png(21)
        let editorStorage = TemporaryStorage(id: "c36-g6-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: editorStorage.storageDir) }
        let att = try #require(await RichEditorView.Object.Attachment.makeImageAttachment(data: png1, storage: editorStorage))
        let u1 = initialSession.appendNewMessage(role: .user) { $0.update(\.document, to: "First image") }
        initialSession.addAttachments([att], to: u1)
        initialSession.save()
        try await DataAreaQueue.conversation(attId).perform {}
        let package = try #require(initialSession.engine?.store.packageURL)
        ConversationDataAreaSessionTests.close(attId)

        // Turn on slow coordination and reopen -> preloads existing attachment off-main.
        DataAreaFiles.coordinationDelay = 0.12
        let reopened = ConversationSessionManager.shared.session(for: attId)
        await reopened.waitUntilOpen()
        let reopenedEngine = try #require(reopened.engine)
        #expect(reopened.attachments(for: u1.objectId).first?.imageRepresentation == att.imageRepresentation)

        // Another device writes a message referencing a new attachment file not in attachmentCache -> watcher reload
        // exercises async FDConvSession.loadAttachments() under coordinationDelay without blocking main.
        let png2 = FDConvGeneratedImageTests.png(22)
        let png2Name = ConversationAttachmentFile.fileName(for: png2, type: ConversationAttachmentFile.detectType(png2))
        let foreignMsgId = FDConvStore.newId()
        let nowMs = ConversationTimestamp.milliseconds(of: Date()) + 2000
        let imageBlock = PIContentBlock.image(PIImageContent(
            data: "", mimeType: "image/png",
            fd: BlockFD(file: png2Name, preview: nil, name: "foreign.png", bytes: Int64(png2.count), description: nil, id: UUID().uuidString, storageSuffix: nil),
        ))
        let foreignEntry = ConversationEntry(
            id: foreignMsgId, parentId: reopenedEngine.store.activeLeafId, timestamp: ConversationTimestamp.string(milliseconds: nowMs),
            body: .message(.user(PIUserMessage(content: .blocks([imageBlock, .text(PITextContent(text: "Foreign image"))]), timestamp: nowMs))),
        )
        let att2URL = ConversationPackage.attachmentURL(package: package, fileName: png2Name)
        let jsonlURL = ConversationPackage.jsonlURL(package: package)
        try await ConvTest.runOffMain {
            try DataAreaFiles.writeSmallFile(png2, to: att2URL)
            try DataAreaFiles.append(foreignEntry, to: jsonlURL)
        }
        try await ConvTest.waitUntil(timeout: .seconds(20)) {
            reopened.attachments(for: foreignMsgId).first?.imageRepresentation == png2
        }

        // Part B: Erase + watcher concurrency under slow coordination.
        DataAreaFiles.coordinationDelay = nil
        let eraseConv = manager.createNewConversation { $0.update(\.title, to: "Slow Erase Watcher") }
        let eraseId = eraseConv.id
        createdIds.append(eraseId)
        let eraseSession = ConversationSessionManager.shared.session(for: eraseId)
        await eraseSession.waitUntilOpen()
        let eraseEngine = try #require(eraseSession.engine)
        ConvTest.append(eraseSession, .user, "Turn 1")
        ConvTest.append(eraseSession, .assistant, "Reply 1")
        ConvTest.append(eraseSession, .user, "Turn 2")
        let targetReply = ConvTest.append(eraseSession, .assistant, "Reply 2 to erase")
        ConvTest.append(eraseSession, .user, "Turn 3")
        ConvTest.append(eraseSession, .assistant, "Reply 3")
        eraseSession.save()
        try await DataAreaQueue.conversation(eraseId).perform {}
        let erasePackage = eraseEngine.store.packageURL
        let staleSnapshot = try await DataAreaQueue.conversation(eraseId).perform { try ConvArea.contents(erasePackage) }

        DataAreaFiles.coordinationDelay = 0.25
        eraseSession.delete(messageIdentifier: targetReply.objectId)
        #expect(eraseEngine.store.rewritesInFlight >= 1, "erase rewrite is in flight on the conversation queue")
        #expect(!eraseSession.messages.contains { $0.objectId == targetReply.objectId })
        #expect(!eraseEngine.store.isChanged(by: staleSnapshot), "stale watcher snapshot is ignored while erase rewrite is in flight")

        try await ConvTest.waitUntil(timeout: .seconds(10)) { eraseEngine.store.rewritesInFlight == 0 }
        try await DataAreaQueue.conversation(eraseId).perform {}
        let afterErase = try await DataAreaQueue.conversation(eraseId).perform { try ConvArea.contents(erasePackage) }
        #expect(afterErase.lines.first { $0.id == targetReply.objectId }?.isErased == true)
        #expect(!eraseSession.messages.contains { $0.objectId == targetReply.objectId })

        // Subsequent foreign write after erase completes is still picked up by watcher and never resurrects erased reply.
        let foreignAfterEraseId = FDConvStore.newId()
        let foreignAfterErase = ConvArea.user(
            foreignAfterEraseId, parent: eraseEngine.store.activeLeafId,
            ms: ConversationTimestamp.milliseconds(of: Date()) + 4000, text: "After slow erase",
        )
        let eraseJsonl = ConversationPackage.jsonlURL(package: erasePackage)
        try await ConvTest.runOffMain { try DataAreaFiles.append(foreignAfterErase, to: eraseJsonl) }
        try await ConvTest.waitUntil(timeout: .seconds(20)) {
            eraseEngine.store.tree.entry(id: foreignAfterEraseId) != nil
        }
        #expect(eraseSession.messages.contains { $0.document == "After slow erase" })
        #expect(!eraseSession.messages.contains { $0.objectId == targetReply.objectId })
        #expect(!probe.all.contains(true), "no coordinated operation ran on the main thread")
    }

    // MARK: 7. CI Regression — compressConversation Waits For Target Open Under Slow Coordination

    @Test @MainActor
    func `compressConversation awaits target open under slow coordination on both failure and success and rejects notDownloaded source`() async throws {
        let sandbox = try DataAreaSandbox("c36-compress-slow")
        defer { sandbox.finish() }
        let downloads = DataAreaNotes<String>()
        let area = try ConvArea.iCloudArea(sandbox, downloads: downloads)
        let root = area.conversationsURL

        let manager = ConversationManager.shared
        let modelManager = ModelManager.shared
        let model = CloudModel(
            deviceId: Storage.deviceId, model_identifier: "gpt-4.1", endpoint: KWWKParity.endpoint, token: KWWKParity.token,
            bodyFields: "", context: .medium_64k, capabilities: [.tool], response_format: .chatCompletions,
        )
        modelManager.insertCloudModel(model)

        let originalSource = FDConvSession.packageRootSource
        let originalSwitch = ConversationSessionManager.usesConversationFile
        let originalForbids = DataAreaQueue.forbidsMainThreadWaits
        let originalDelay = DataAreaFiles.coordinationDelay
        let originalGuide = ConversationManager.shouldShowGuideMessage

        FDConvSession.packageRootSource = .init(resolve: { root }, state: { .ready(root) })
        ConversationSessionManager.usesConversationFile = { true }
        DataAreaQueue.forbidsMainThreadWaits = true
        ConversationManager.shouldShowGuideMessage = false

        var createdIds: [Conversation.ID] = []
        defer {
            DataAreaFiles.coordinationDelay = originalDelay
            DataAreaQueue.forbidsMainThreadWaits = originalForbids
            ConversationManager.shouldShowGuideMessage = originalGuide
            for id in createdIds {
                ConversationDataAreaSessionTests.close(id)
                try? DataAreaQueue.conversation(id).run {}
            }
            ConversationSessionManager.usesConversationFile = originalSwitch
            FDConvSession.packageRootSource = originalSource
            modelManager.removeCloudModel(identifier: model.id)
            manager.files.reset()
            manager.scanAll()
        }

        let source = manager.createNewConversation {
            $0.update(\.title, to: "Source Chat")
            $0.update(\.modelId, to: model.id)
            $0.update(\.shouldAutoRename, to: false)
        }
        createdIds.append(source.id)
        let sourceSession = ConversationSessionManager.shared.session(for: source.id)
        await sourceSession.waitUntilOpen()
        ConvTest.append(sourceSession, .user, "Hello compression.")
        ConvTest.append(sourceSession, .assistant, "Ready to compress.")
        sourceSession.save()
        try await DataAreaQueue.conversation(source.id).perform {}

        DataAreaFiles.coordinationDelay = 0.2

        // 1. Fast-failing stream under slow coordination: completion waits until target open drains afterOpening.
        let failingSpy = ChatServiceSpy(streamHandler: { _ in
            AnyAsyncSequence(AsyncThrowingStream<ChatResponseChunk, Error> { continuation in
                continuation.yield(.text("Half summary"))
                continuation.finish(throwing: URLError(.networkConnectionLost))
            })
        })
        try await ConvTest.withChatService(failingSpy) {
            var created: Conversation.ID?
            var outcome: Result<Conversation.ID, Error>?
            manager.compressConversation(identifier: source.id, model: model.id, onConversationCreated: { created = $0 }, completion: { outcome = $0 })
            try await ConvTest.waitUntil(timeout: .seconds(15)) { outcome != nil }
            let targetId = try #require(created)
            createdIds.append(targetId)
            if case .success = outcome { Issue.record("expected compression failure") }
            let targetSession = try #require(ConversationSessionManager.shared.cachedSession(for: targetId))
            let targetEngine = try #require(targetSession.engine)
            #expect(!targetEngine.isOpening, "target engine finished opening before completion ran")
            let records = FDConvSessionTests.records(targetEngine.store.tree)
            #expect(!records.contains { $0.contains("Half summary") }, "\(records)")
            #expect(records.count == 3 && records.first == "system" && records[1].hasPrefix("hint "), "\(records)")
            #expect(records.last?.hasPrefix("assistant stop \(String(localized: "An error occurred during compression: \(URLError(.networkConnectionLost).localizedDescription)"))") == true, "\(records)")
        }

        // 2. Fast-succeeding stream under slow coordination: summary record is in store.tree before completion runs.
        let okSpy = ChatServiceSpy(streamHandler: { _ in AnyAsyncSequence(makeResponseStream([.text("Clean summary.")])) })
        try await ConvTest.withChatService(okSpy) {
            var created: Conversation.ID?
            var outcome: Result<Conversation.ID, Error>?
            manager.compressConversation(identifier: source.id, model: model.id, onConversationCreated: { created = $0 }, completion: { outcome = $0 })
            try await ConvTest.waitUntil(timeout: .seconds(15)) { outcome != nil }
            let targetId = try #require(created)
            createdIds.append(targetId)
            #expect((try? outcome?.get()) == targetId)
            let targetSession = try #require(ConversationSessionManager.shared.cachedSession(for: targetId))
            let targetEngine = try #require(targetSession.engine)
            #expect(!targetEngine.isOpening)
            #expect(FDConvSessionTests.records(targetEngine.store.tree).last == "assistant stop Clean summary.")
        }

        // 3. Source conversation not downloaded fails cleanly without creating a target conversation.
        DataAreaFiles.coordinationDelay = nil
        let cloudId = F.newId()
        createdIds.append(cloudId)
        manager.files.made(Conversation.inMemory(id: cloudId, creation: ConvArea.creation(F.creationMs + 8000)), info: ConversationInfo(title: "Cloud Source"))
        manager.scanAll()
        let cloudPkg = ConversationPackage.packageURL(root: root, conversationId: cloudId, creationMilliseconds: F.creationMs + 8000)
        _ = try F.placeholder(for: cloudPkg)

        var cloudCreated: Conversation.ID?
        var cloudOutcome: Result<Conversation.ID, Error>?
        manager.compressConversation(identifier: cloudId, model: model.id, onConversationCreated: { cloudCreated = $0 }, completion: { cloudOutcome = $0 })
        try await ConvTest.waitUntil(timeout: .seconds(10)) { cloudOutcome != nil }
        #expect(cloudCreated == nil)
        switch cloudOutcome {
        case let .failure(error)?:
            #expect(error.localizedDescription == String(localized: "This conversation is downloading from iCloud. Please try again shortly."))
        default:
            Issue.record("expected downloading failure when compressing .notDownloaded source")
        }
    }
}
