@testable import ChatClientKit
@preconcurrency @testable import FlowDown
import Foundation
@testable import Storage
import class Storage.Attachment
import Testing
import UIKit

/// Review test 5: the request built from a converted conversation file must be byte-for-byte the request
/// `buildInitialRequestMessages` builds from the same rows today, for every model capability and context option.
@Suite(.serialized, .globalAppState)
struct ConversationRequestParityTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    struct Configuration: CustomStringConvertible {
        let capabilities: Set<ModelCapabilities>
        let placement: ConversationSystemPromptBuilder.ContextPlacement
        let dynamicInfo: Bool

        var description: String {
            let caps = capabilities.map(\.rawValue).sorted().joined(separator: "+")
            return "caps[\(caps)]-\(placement == .finalUserMessage ? "final" : "system")-\(dynamicInfo ? "dynamic" : "static")"
        }

        static let all: [Configuration] = [Set<ModelCapabilities>(), [.visual], [.visual, .auditory]].flatMap { caps in
            [(ConversationSystemPromptBuilder.ContextPlacement.finalUserMessage, true), (.finalUserMessage, false), (.systemMessages, true)].map {
                Configuration(capabilities: caps, placement: $0.0, dynamicInfo: $0.1)
            }
        }
    }

    /// Images the app can actually render for a vision model (the factory's sample bytes are only magic numbers).
    static let realPNG: Data = ModelManager.testImage.pngData() ?? Data()
    static let realJPEG: Data = ModelManager.testImage.jpegData(compressionQuality: 0.9) ?? Data()

    static func withRenderableImages(_ factory: LegacyFactory) -> LegacyFactory {
        var copy = factory
        copy.replaceAttachments { attachment in
            guard attachment.type == "image", !attachment.imageRepresentation.isEmpty else { return }
            attachment.imageRepresentation = attachment.name.hasSuffix(".jpg") ? realJPEG : realPNG
        }
        return copy
    }

    /// Inserts the rows into `seeder` under `conversationId` with fresh ids (the attachments keep theirs with
    /// `keepingAttachmentIds`, which must then be new to the database); times, roles, payloads, metadata and removed
    /// flags are kept, and the attachments go in in the snapshot's order.
    @MainActor
    static func insert(_ snapshot: LegacyConversationSnapshot, into conversationId: Conversation.ID, seeder: SQLiteTestSeeder, keepingAttachmentIds: Bool = false) throws {
        var ids: [String: String] = [:]
        var messages: [Message] = []
        for row in snapshot.messages {
            let message = Message(deviceId: Storage.deviceId, conversationId: conversationId)
            message.objectId = UUID().uuidString
            ids[row.objectId] = message.objectId
            message.role = Message.Role(rawValue: row.role) ?? .hint
            message.document = row.document
            message.reasoningContent = row.reasoningContent
            message.thinkingDuration = row.thinkingDuration
            message.isThinkingFold = row.isThinkingFold
            message.webSearchStatus = row.webSearchStatus
            message.toolStatus = row.toolStatus
            message.metadata = row.metadata
            message.removed = row.removed
            message.creation = row.creation
            message.modified = row.modified
            messages.append(message)
        }
        try seeder.insert(messages: messages)
        var attachments: [Attachment] = []
        for row in snapshot.attachments {
            guard let messageId = ids[row.messageId] else { continue }
            let attachment = Attachment(deviceId: Storage.deviceId)
            attachment.messageId = messageId
            attachment.objectId = keepingAttachmentIds ? row.objectId : UUID().uuidString
            attachment.type = row.type
            attachment.name = row.name
            attachment.storageSuffix = row.storageSuffix
            attachment.previewImageData = row.previewImageData
            attachment.imageRepresentation = row.imageRepresentation
            attachment.representedDocument = row.representedDocument
            attachment.removed = row.removed
            attachment.creation = row.creation
            attachment.modified = row.modified
            attachments.append(attachment)
        }
        try seeder.insert(attachments: attachments)
    }

    struct Mismatch: CustomStringConvertible {
        let configuration: Configuration
        let index: Int
        let app: String
        let file: String
        var description: String { "\(configuration) message \(index)\n  app:  \(app)\n  file: \(file)" }
    }

    /// The request's messages, one canonical JSON string each.
    static func elements(_ data: Data, sortingSearchResultKeys: Bool = false) -> [String] {
        guard let array = try? JSONSerialization.jsonObject(with: data) as? [Any] else { return [] }
        return array.map { item in
            var item = item
            if sortingSearchResultKeys, var object = item as? [String: Any], object["role"] as? String == "tool", let content = object["content"] as? String {
                object["content"] = Self.sortingSearchResultKeys(content)
                item = object
            }
            return (try? JSONSerialization.data(withJSONObject: item, options: [.sortedKeys, .withoutEscapingSlashes])).map { String(decoding: $0, as: UTF8.self) } ?? "?"
        }
    }

    /// The app writes each web search result inside `<content>` with a `JSONEncoder` that does not sort keys, so the
    /// order of `title` and `url` changes from one request to the next, even within one process. The file writes them
    /// sorted. This puts both sides in sorted order so that difference, and only it, is set aside.
    static func sortingSearchResultKeys(_ text: String) -> String {
        var result = ""
        var rest = Substring(text)
        while let open = rest.range(of: "<content>"), let close = rest[open.upperBound...].range(of: "</content>") {
            result += rest[..<open.upperBound]
            let inner = rest[open.upperBound ..< close.lowerBound]
            if let object = try? JSONSerialization.jsonObject(with: Data(inner.utf8)), object is [String: Any],
               let sorted = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            {
                result += String(decoding: sorted, as: UTF8.self)
            } else {
                result += inner
            }
            result += "</content>"
            rest = rest[close.upperBound...]
        }
        return result + rest
    }

    /// Builds both requests for every configuration and returns where they differ, and today's request bytes for each
    /// configuration. Writes both sides for inspection.
    @MainActor
    static func compare(
        _ name: String, _ source: LegacyConversationSnapshot, keepingAttachmentIds: Bool = false,
    ) async throws -> (mismatches: [Mismatch], keyOrderOnly: Int, converted: ConvertedConversation, today: [(configuration: Configuration, bytes: Data)]) {
        var mismatches: [Mismatch] = []
        var keyOrderOnly = 0
        var converted: ConvertedConversation?
        var today: [(configuration: Configuration, bytes: Data)] = []
        let tempDir = try StorageUnitTestSupport.makeTempDir("Parity-\(name)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let seeder = try SQLiteTestSeeder(databaseDir: tempDir)
        let conversation = try seeder.conversationMake { $0.update(\.title, to: "Parity \(name)") }
        try insert(source, into: conversation.id, seeder: seeder, keepingAttachmentIds: keepingAttachmentIds)
        try seeder.checkpointAndClose()
        let reader = seeder.makeReader()
        // The snapshot is taken before the session sanitizes interrupted tools, as a migration would see the rows.
        let snapshot = try #require(try reader.legacyConversationSnapshot(identifier: conversation.id))
        #expect(snapshot.messages.count == source.messages.count && snapshot.attachments.count == source.attachments.count)
        let file = try LegacyConversationConverter.convert(snapshot, models: try reader.legacyModelLookup())
        converted = file
        let previousEnv = AppEnvironment.swapForTesting(.init(legacyDatabase: reader))
        defer { _ = AppEnvironment.swapForTesting(previousEnv) }
        let session = ConversationSession.makeInMemoryForTesting(id: conversation.id)
        session.refreshContentsFromDatabase(sanitizeInterrupted: true)
        let projection = ConversationTree(data: file.jsonl).projection()
        let directory = FDConv.outputDirectory("parity").appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for configuration in Configuration.all {
            var app: [ChatRequestBody.Message] = []
            await session.buildInitialRequestMessages(&app, configuration.capabilities, contextPlacement: configuration.placement, includeDynamicSystemInfo: configuration.dynamicInfo)
            let renderer = ConversationRequestRenderer(
                placement: configuration.placement,
                includeDynamicSystemInfo: configuration.dynamicInfo,
                files: file.attachments,
                renderAttachments: { await session.makeMessageFromAttachments($0, modelCapabilities: configuration.capabilities) },
                normalizeLegacyCall: { await session.normalizeStoredToolRequest($0) },
            )
            let ours = await renderer.render(projection)
            let appBytes = try ConversationRequestRenderer.encoded(app)
            let fileBytes = try ConversationRequestRenderer.encoded(ours)
            today.append((configuration, appBytes))
            try appBytes.write(to: directory.appendingPathComponent("\(configuration).app.json"))
            try fileBytes.write(to: directory.appendingPathComponent("\(configuration).file.json"))
            guard appBytes != fileBytes else { continue }
            if elements(appBytes, sortingSearchResultKeys: true) == elements(fileBytes, sortingSearchResultKeys: true) {
                keyOrderOnly += 1
                continue
            }
            let a = elements(appBytes)
            let b = elements(fileBytes)
            let index = (0 ..< min(a.count, b.count)).first { a[$0] != b[$0] } ?? min(a.count, b.count)
            mismatches.append(Mismatch(
                configuration: configuration, index: index,
                app: a.indices.contains(index) ? a[index] : "<end, \(a.count) messages>",
                file: b.indices.contains(index) ? b[index] : "<end, \(b.count) messages>",
            ))
        }
        return (mismatches, keyOrderOnly, try #require(converted), today)
    }

    @MainActor
    static func expectSame(_ name: String, _ factory: LegacyFactory, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let result = try await compare(name, factory.snapshot)
        for mismatch in result.mismatches {
            Issue.record("\(name): \(mismatch)", sourceLocation: sourceLocation)
        }
        let identical = Configuration.all.count - result.mismatches.count - result.keyOrderOnly
        FDConv.report("fdconv parity \(name): \(identical)/\(Configuration.all.count) configurations byte-identical, \(result.keyOrderOnly) identical once the app's unsorted search result keys are sorted, \(result.mismatches.count) different")
    }

    // MARK: Tests

    @Test @MainActor
    func `every role and metadata key: the file request equals today's request byte for byte`() async throws {
        try await Self.expectSame("rich", Self.withRenderableImages(LegacyScenarios.rich().factory))
    }

    @Test @MainActor
    func `tool groups, versions and attachments: the file request equals today's request byte for byte`() async throws {
        try await Self.expectSame("tool-group", LegacyScenarios.toolGroup().factory)
        try await Self.expectSame("versions", LegacyScenarios.versions().factory)
        try await Self.expectSame("attachments", Self.withRenderableImages(LegacyScenarios.attachments().factory))
        var deleted = LegacyScenarios.toolGroup()
        deleted.factory.remove(deleted.ids["second"]!, at: deleted.factory.base.addingTimeInterval(300))
        try await Self.expectSame("tool-group-deleted-row", deleted.factory)
        var welcome = LegacyFactory(title: "Welcome")
        welcome.add("assistant", "Welcome to FlowDown.")
        welcome.add("system", "You are FlowDown.")
        welcome.add("user", "Hi", metadata: ["prompt_timestamp": LegacyScenarios.promptTimestamp])
        welcome.add("assistant", "   ", reasoning: "Whitespace only.")
        try await Self.expectSame("welcome", welcome)
    }

    /// Ato 5332: an image and an audio clip of one message with the same creation time, the image inserted first and its
    /// id sorting after the audio's. Today's request sends the image first (`attachment(for:)` leaves ties in database
    /// order); the file keeps that order and its request is today's, byte for byte, in every configuration.
    @Test @MainActor
    func `attachments with the same time: the file and its request keep today's database order, not id order`() async throws {
        // Fresh ids each run (the app database is shared), the image's sorting after the audio's.
        let suffix = String(UUID().uuidString.dropFirst(8))
        let (factory, ids) = LegacyScenarios.tiedAttachments(imageId: "FFFFFFFF" + suffix, audioId: "00000000" + suffix)
        let expected = [ids["image"]!, ids["audio"]!]
        let result = try await Self.compare("tied-attachments", Self.withRenderableImages(factory).snapshot, keepingAttachmentIds: true)
        for mismatch in result.mismatches {
            Issue.record("tied-attachments: \(mismatch)")
        }
        let lines = ConversationFileContents.parse(result.converted.jsonl).lines
        let question = try #require(lines.first { $0.json["message"]?["role"]?.stringValue == "user" })
        let blocks = question.json["message"]?["content"]?.arrayValue ?? []
        #expect(blocks.compactMap { $0["fd"]?["id"]?.stringValue } == expected, "the file: the image, then the audio")
        let projected = ConversationTree(data: result.converted.jsonl).projection().messages.first { $0["role"]?.stringValue == "user" }
        #expect((projected?["content"]?.arrayValue ?? []).compactMap { $0["fd"]?["id"]?.stringValue } == expected, "the projection: the image, then the audio")
        #expect(result.today.count == Configuration.all.count)
        for (configuration, bytes) in result.today {
            let elements = Self.elements(bytes)
            let image = elements.firstIndex { $0.contains("tied-image") }
            let audio = elements.firstIndex { $0.contains("tied-audio") }
            #expect(image != nil && audio != nil && image! < audio!, "\(configuration): today sends the image first (image \(String(describing: image)), audio \(String(describing: audio)))")
        }
        let identical = Configuration.all.count - result.mismatches.count - result.keyOrderOnly
        FDConv.report("fdconv parity tied-attachments: \(identical)/\(Configuration.all.count) configurations byte-identical, \(result.mismatches.count) different; image before audio in today's request and the file")
    }

    /// Ato 5198: today nothing is sent for a tool or web search row without a `tool_request`; the legacy step the file
    /// keeps instead is never sent either, and the rows around it go out as today.
    @Test @MainActor
    func `rows without a call: the file request equals today's request, which sends nothing for them`() async throws {
        try await Self.expectSame("legacy-steps", LegacyScenarios.legacySteps().factory)
        try await Self.expectSame("legacy-steps-kept", LegacyScenarios.legacySteps(removing: false).factory)
        // A placeholder reply right before a step without a call keeps its text: no call follows it.
        var placeholder = LegacyFactory(title: "Placeholder Before Step")
        placeholder.add("user", "Search, please.")
        placeholder.add("assistant", LegacyScenarios.placeholder, reasoning: "Searching first.", metadata: ["placeholder_document": LegacyScenarios.placeholder])
        placeholder.add("webSearch", webSearch: LegacyScenarios.webSearchStatus)
        placeholder.add("assistant", "Found it.")
        try await Self.expectSame("legacy-step-after-placeholder", placeholder)
    }

    /// Review item 1: a deleted reply that called tools. Today the group is replayed from its tool rows (no text); the
    /// file erases the reply with its calls kept, and the request built from it is the same, metadata kept or cleared.
    @Test @MainActor
    func `a deleted reply that called tools: the file request still sends its calls and results, as today`() async throws {
        for clearMetadata in [true, false] {
            var deleted = LegacyScenarios.toolGroup()
            deleted.factory.remove(deleted.ids["owner"]!, at: deleted.factory.base.addingTimeInterval(300), clearMetadata: clearMetadata)
            try await Self.expectSame("tool-group-deleted-reply\(clearMetadata ? "" : "-metadata-kept")", deleted.factory)
        }

        // Deleting the reply in the file (how FlowDown 6 deletes): the rendered request keeps the calls and the results.
        let (factory, ids) = LegacyScenarios.toolGroup()
        let file = try LegacyConversationConverter.convert(factory.snapshot, models: FDConv.models)
        let erased = ConversationErasure.erase(ids: [ids["owner"]!.lowercased()], rev: Int64(Date().timeIntervalSince1970 * 1000), in: file.jsonl)
        let renderer = ConversationRequestRenderer(renderAttachments: { _ in [] }, normalizeLegacyCall: { $0 })
        let messages = await renderer.render(ConversationTree(data: erased).projection())
        let bytes = Self.elements(try ConversationRequestRenderer.encoded(messages))
        #expect(bytes.count == 6, "user, the replayed calls, two results, the answer, the next user message")
        guard messages.count == 6, case let .assistant(content, toolCalls, reasoning) = messages[1] else {
            Issue.record("the erased reply's calls are not sent: \(bytes)")
            return
        }
        #expect(content == nil && reasoning == nil, "the deleted text and reasoning are not sent")
        #expect((toolCalls ?? []).map(\.id) == ["call_1", "call_2"])
        var results: [String] = []
        for message in messages {
            if case let .tool(_, toolCallID) = message { results.append(toolCallID) }
        }
        #expect(results == ["call_1", "call_2"])
        #expect(!bytes.joined().contains("Looking them up."))
    }

    /// Review item 3: providers that reuse `call_0` every turn. Today's request and the file request agree, each turn's
    /// call gets its own turn's result, and erasing one turn's result drops that turn's call only.
    @Test @MainActor
    func `ids reused across turns: each call gets its own turn's result, and an erased result drops only its turn's call`() async throws {
        let (factory, ids) = LegacyScenarios.duplicateCallIds()
        try await Self.expectSame("duplicate-call-ids", factory)

        let file = try LegacyConversationConverter.convert(factory.snapshot, models: FDConv.models)
        let renderer = ConversationRequestRenderer(renderAttachments: { _ in [] }, normalizeLegacyCall: { $0 })
        func toolTexts(_ messages: [ChatRequestBody.Message]) -> [String] {
            messages.compactMap { message in
                guard case let .tool(content, _) = message, case let .text(text) = content else { return nil }
                return text
            }
        }
        func callCounts(_ messages: [ChatRequestBody.Message]) -> [Int] {
            messages.compactMap { message in
                guard case let .assistant(_, toolCalls, _) = message else { return nil }
                return toolCalls?.count ?? 0
            }
        }
        let live = await renderer.render(ConversationTree(data: file.jsonl).projection())
        #expect(toolTexts(live) == ["output 1", "output 2"], "each turn's call gets its own result")

        let erased = ConversationErasure.erase(ids: [ids["call1"]!.lowercased()], rev: Int64(Date().timeIntervalSince1970 * 1000), in: file.jsonl)
        let projection = ConversationTree(data: erased).projection()
        #expect(projection.droppedToolCallIds == ["call_0"] && projection.droppedToolResultIds.isEmpty)
        let messages = await renderer.render(projection)
        #expect(toolTexts(messages) == ["output 2"])
        #expect(callCounts(messages) == [0, 0, 1, 0], "the first turn's reply goes out as text, without its call")
        try FDConv.export("duplicate-call-ids-erased-result", jsonl: erased, conversationId: file.conversationId, creationMilliseconds: file.creationMilliseconds)
    }

    @Test @MainActor
    func `safety net: the renderer never sends a call without its result or a result without its call`() async throws {
        let (factory, ids) = LegacyScenarios.toolGroup()
        let file = try LegacyConversationConverter.convert(factory.snapshot, models: FDConv.models)
        let damaged = ConversationErasure.erase(ids: [ids["second"]!.lowercased()], rev: Int64(Date().timeIntervalSince1970 * 1000), in: file.jsonl)
        let renderer = ConversationRequestRenderer(renderAttachments: { _ in [] }, normalizeLegacyCall: { $0 })
        let messages = await renderer.render(ConversationTree(data: damaged).projection())
        var calls: [String] = []
        var results: [String] = []
        for message in messages {
            switch message {
            case let .assistant(_, toolCalls, _): calls += (toolCalls ?? []).map(\.id)
            case let .tool(_, toolCallID): results.append(toolCallID)
            default: break
            }
        }
        #expect(calls == ["call_1"] && results == ["call_1"])
    }
}
