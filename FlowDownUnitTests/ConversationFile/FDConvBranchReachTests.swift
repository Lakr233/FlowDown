@preconcurrency @testable import FlowDown
import Foundation
import ListViewKit
import Litext
import MarkdownView
@testable import Storage
import Testing
import UIKit

/// A person writes in one conversation on two or more of their devices while one of them is offline. After the sync every
/// branch is in the file; each message they wrote can be reached with the button for the previous versions, whatever the
/// turns beside the split end with, and also where an answer at the split was deleted on one side.
@Suite(.serialized, .globalAppState)
struct FDConvBranchReachTests {
    init() async throws { try await FlowDownTestContext.shared.ensureBootstrappedEnvironment() }

    typealias S = FDConvSessionTests
    typealias Script = FDConvSessionTests.Script
    typealias Store = FDConvStoreTests
    typealias M = ConversationMergeTests
    typealias T = ConversationTreeTests
    typealias E = FDConvReviewElevenTests
    typealias R10 = FDConvReviewTenTests

    // MARK: Devices

    /// What a turn ends with.
    enum Ending: String, CaseIterable, Sendable {
        case answer, nothing, stopped, thinking, steps, error, stepsThenError
    }

    /// One device's copy of the conversation, with its own clock.
    final class Device {
        let root: URL
        let conversationId: String
        let creation: Date
        let clock: Store.Clock
        var store: FDConvStore

        init(_ data: Data? = nil, conversationId: String = Store.conversationId, creation: Date = Store.creation) throws {
            root = try Store.temporaryRoot()
            self.conversationId = conversationId
            self.creation = creation
            let clock = Store.Clock(creation.addingTimeInterval(1))
            self.clock = clock
            store = try FDConvStore.open(conversationId: conversationId, creation: creation, root: root, now: { clock.date })
            if let data { try take(data) }
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        var data: Data { get throws { try Data(contentsOf: store.jsonlURL) } }

        /// The file comes from another device, and the app opens it again.
        func take(_ data: Data) throws {
            store.close()
            try data.write(to: store.jsonlURL)
            try relaunch()
        }

        func relaunch() throws {
            store.close()
            store = try FDConvStore.open(conversationId: conversationId, creation: creation, root: root, now: { [clock] in clock.date })
        }

        var step: TimeInterval = 1
        func tick() { clock.date = clock.date.addingTimeInterval(step) }

        func add(_ record: FDConvStore.Record) throws {
            tick()
            try store.append(record)
        }

        /// A message, and the turn below it as the app writes it.
        func send(_ name: String, _ ending: Ending, retrying message: String? = nil) throws {
            let id = message.map { "\($0).\(name)" } ?? name
            if message == nil { try add(Store.record(M.message(name, parent: store.activeLeafId, ms: 0, text: "Message \(name)"))) }
            let parent = message ?? name
            func reply(_ id: String, parent: String, _ content: [PIContentBlock], _ stopReason: String, placeholder: String? = nil) -> FDConvStore.Record {
                .init(id: id, parentId: parent, body: .message(.assistant(PIAssistantMessage(
                    content: content, api: "", provider: "", model: "", stopReason: stopReason, timestamp: 0, fd: placeholder.map { MessageFD(placeholder: $0) },
                ))))
            }
            func steps() throws {
                try add(E.calls("\(id).call", parent: parent, "call-\(id)"))
                try add(Store.record(T.result("\(id).result", parent: "\(id).call", ms: 0, call: "call-\(id)")))
            }
            let error: [PIContentBlock] = [.text(PITextContent(text: ReplyErrorDocument.document(for: "No network")))]
            switch ending {
            case .answer: try add(reply("\(id).reply", parent: parent, [.text(PITextContent(text: "Answer \(id)"))], "stop"))
            case .nothing: break
            case .stopped: try add(R10.hint("\(id).hint", parent: parent, "Stopped \(id)"))
            case .thinking: try add(reply("\(id).reply", parent: parent, [.thinking(PIThinkingContent(thinking: "Hmm."))], "stop", placeholder: "Empty message."))
            case .steps: try steps()
            case .error: try add(reply("\(id).reply", parent: parent, error, "error"))
            case .stepsThenError:
                try steps()
                try add(reply("\(id).reply", parent: "\(id).result", error, "error"))
            }
        }
    }

    /// All devices take all files, whatever the order they come in.
    static func sync(_ devices: [Device]) throws -> Data {
        let files = try devices.map { try $0.data }
        let merged = try ConversationMerge.merge(files).data
        #expect(try ConversationMerge.merge(files.reversed()).data == merged)
        for device in devices { try device.take(merged) }
        return merged
    }

    // MARK: Reaching

    static func messages(_ entries: [ConversationEntry]) -> Set<String> {
        Set(entries.filter { !$0.isErased && FDConvDisplayRows.isUserMessage($0) }.map(\.id))
    }

    static func rows(_ tree: ConversationTree, at leaf: String) -> Set<String> {
        Set(FDConvDisplayRows.rows(of: tree, conversationId: "", leafId: leaf, attachmentData: { _ in nil }).messages.map(\.objectId))
    }

    /// The versions a branch offers, each on a row the list has.
    static func offered(_ tree: ConversationTree, at leaf: String, _ what: String) -> [[String: Any]] {
        let rows = rows(tree, at: leaf)
        return FDConvDisplayRows.branchVersions(of: tree, leafId: leaf).flatMap { row, versions -> [[String: Any]] in
            #expect(rows.contains(row), "\(what): the button is on \(row), which \(leaf) does not show")
            return versions
        }
    }

    /// Going from version to version, every message of the user comes up, and each step can be taken back.
    @discardableResult
    static func expectAllReached(_ tree: ConversationTree, _ what: String) throws -> Int {
        let start = try #require(tree.activeLeafId)
        var steps: [String: Set<String>] = [:]
        var waiting = [start]
        while let leaf = waiting.popLast() {
            guard steps[leaf] == nil else { continue }
            let versions = offered(tree, at: leaf, what)
            let ids = versions.compactMap { $0["id"] as? String }
            #expect(Set(ids).count == ids.count, "\(what): twice in the list of \(leaf): \(ids)")
            #expect(versions.allSatisfy { ($0["document"] as? String)?.isEmpty == false }, "\(what): a version that says nothing: \(versions)")
            #expect(ids.allSatisfy { !rows(tree, at: $0).subtracting(rows(tree, at: leaf)).isEmpty }, "\(what): a version with nothing else: \(versions)")
            steps[leaf] = Set(ids)
            waiting += ids
        }
        let reached = steps.keys.reduce(into: Set<String>()) { $0.formUnion(messages(tree.path(to: $1))) }
        let written = messages(tree.entries)
        #expect(reached == written, "\(what): never shown: \(written.subtracting(reached).sorted())")
        for (leaf, others) in steps {
            for other in others {
                // Where the two part, the way back is to the branch come from, if that shows anything the other does not.
                let from = tree.path(to: leaf).map(\.id), to = tree.path(to: other).map(\.id)
                let parting = zip(from, to).prefix { $0 == $1 }.count
                guard !rows(tree, at: leaf).isDisjoint(with: from[parting...]) else { continue }
                let leadsBack = steps[other]?.contains { back in tree.path(to: back).contains { $0.id == from[parting] } } == true
                #expect(leadsBack, "\(what): \(other) does not lead back to \(leaf)")
            }
        }
        return steps.count
    }

    /// What the split hangs below.
    enum Split: CaseIterable {
        case answer, answerDeletedFirst, answerDeletedLast
    }

    /// Two devices, the second one writing last: its branch is shown.
    static func twoDevices(_ first: Ending, _ last: Ending, _ split: Split, goesOn: Bool) throws -> (devices: [Device], what: String) {
        let start = try Device()
        try start.send("u1", .answer)
        let devices = try [Device(start.data), Device(start.data)]
        devices[0].clock.date = start.clock.date.addingTimeInterval(60)
        devices[1].clock.date = start.clock.date.addingTimeInterval(120)
        if split != .answer {
            let device = devices[split == .answerDeletedFirst ? 0 : 1]
            device.tick()
            _ = try device.store.erase(deleting: ["u1.reply"])
            #expect(device.store.tree.activePath.allSatisfy { $0.id != "u1.reply" })
        }
        try devices[0].send("a2", first)
        try devices[1].send("b2", last)
        if goesOn {
            try devices[0].send("a3", .answer)
            try devices[1].send("b3", .answer)
        }
        return (devices, "\(first), then \(last), \(split)\(goesOn ? ", both went on" : "")")
    }

    @Test
    func `what was written on two devices can be reached, whatever the turns end with`() throws {
        for first in Ending.allCases {
            for last in Ending.allCases {
                for split in Split.allCases {
                    for goesOn in [false, true] {
                        let (devices, what) = try Self.twoDevices(first, last, split, goesOn: goesOn)
                        let tree = try ConversationTree(data: Self.sync(devices))
                        #expect(Self.messages(tree.activePath) == (goesOn ? ["u1", "b2", "b3"] : ["u1", "b2"]), "\(what)")
                        #expect(try Self.expectAllReached(tree, what) == 2, "\(what)")
                    }
                }
            }
        }
    }

    /// The card shows the answer of the turn, or the message when it has none; the button is on the turn beside it.
    @Test
    func `a version shows the message where there is no answer`() throws {
        for ending in Ending.allCases {
            for split in Split.allCases {
                for goesOn in [false, true] {
                    let (devices, what) = try Self.twoDevices(ending, .answer, split, goesOn: goesOn)
                    let tree = try ConversationTree(data: Self.sync(devices))
                    let versions = FDConvDisplayRows.branchVersions(of: tree)
                    #expect(Array(versions.keys) == ["b2.reply"], "\(what): \(versions)")
                    #expect(versions["b2.reply"]?.map { $0["document"] as? String } == [ending == .answer ? "Answer a2" : "Message a2"], "\(what): \(versions)")
                    let back = FDConvDisplayRows.branchVersions(of: tree, leafId: versions["b2.reply"]?.first?["id"] as? String)
                    let hasReply = [.answer, .thinking, .error, .stepsThenError].contains(ending)
                    #expect(Array(back.keys) == [hasReply ? "a2.reply" : "a2"], "\(what): \(back)")
                    #expect(back.values.first?.map { $0["document"] as? String } == ["Answer b2"], "\(what): \(back)")
                }
            }
        }
    }

    /// "Use This Version" is kept in the file: the other branch opens, after a relaunch too, and the way back the same.
    @Test
    func `a version chosen stays open after a relaunch, and leads back`() throws {
        for ending in Ending.allCases {
            for split in Split.allCases {
                let (devices, what) = try Self.twoDevices(ending, ending, split, goesOn: false)
                _ = try Self.sync(devices)
                let device = devices[0]
                device.clock.date = devices[1].clock.date
                for message in ["a2", "b2", "a2"] {
                    let version = try #require(FDConvDisplayRows.branchVersions(of: device.store.tree).values.first?.first?["id"] as? String, "\(what)")
                    device.tick()
                    try device.store.select(leaf: version)
                    for relaunched in [false, true] {
                        if relaunched { try device.relaunch() }
                        #expect(Self.messages(device.store.tree.activePath) == ["u1", message], "\(what), relaunched: \(relaunched)")
                        #expect(FDConvDisplayRows.branchVersions(of: device.store.tree).values.map(\.count) == [1], "\(what), relaunched: \(relaunched)")
                    }
                }
                // The other device follows, and shows the way back too.
                let tree = try ConversationTree(data: Self.sync(devices))
                #expect(Self.messages(tree.activePath) == ["u1", "a2"], "\(what)")
                try Self.expectAllReached(tree, what)
            }
        }
    }

    @Test
    func `more than two branches: all in one list, or one below the other`() throws {
        for ending in Ending.allCases {
            for deleting in [nil, 0, 1, 2] {
                let what = "\(ending), the answer deleted on \(deleting.map(String.init) ?? "none")"
                let start = try Device()
                try start.send("u1", .answer)
                let devices = try (0 ..< 3).map { _ in try Device(start.data) }
                for (index, device) in devices.enumerated() {
                    device.clock.date = start.clock.date.addingTimeInterval(Double(60 * (index + 1)))
                    if index == deleting { _ = try device.store.erase(deleting: ["u1.reply"]) }
                    try device.send("d\(index)", index == 1 ? .answer : ending)
                }
                let tree = try ConversationTree(data: Self.sync(devices))
                #expect(Self.messages(tree.activePath) == ["u1", "d2"], "\(what)")
                #expect(try Self.expectAllReached(tree, what) == 3, "\(what)")

                // Two of them go on apart again, on the branch they both show.
                for (index, device) in devices.prefix(2).enumerated() {
                    device.clock.date = devices[2].clock.date.addingTimeInterval(Double(60 * (index + 1)))
                    try device.send("e\(index)", ending)
                }
                let later = try ConversationTree(data: Self.sync(devices))
                #expect(Self.messages(later.activePath) == ["u1", "d2", "e1"], "\(what)")
                #expect(try Self.expectAllReached(later, what) == 4, "\(what)")
            }
        }
    }

    /// The answer both go on below is deleted on one device, and a third one opened it last, without writing: that branch
    /// is the newest there and shows nothing of its own, but the message below the answer is still offered.
    @Test
    func `a version opened below a deleted answer does not hide what was written there`() throws {
        for ending in Ending.allCases {
            let start = try Device()
            try start.send("u1", .answer)
            let devices = try (0 ..< 3).map { _ in try Device(start.data) }
            for (index, device) in devices.enumerated() { device.clock.date = start.clock.date.addingTimeInterval(Double(60 * (index + 1))) }
            try devices[0].send("a2", ending)
            try devices[1].send("again", .answer, retrying: "u1")
            devices[1].tick()
            try devices[1].store.select(leaf: "u1.reply")
            devices[2].tick()
            _ = try devices[2].store.erase(deleting: ["u1.reply"])
            try devices[2].send("c2", .answer)
            let tree = try ConversationTree(data: Self.sync(devices))
            #expect(Self.messages(tree.activePath) == ["u1", "c2"], "\(ending)")
            #expect(try Self.expectAllReached(tree, "\(ending)") == 3, "\(ending)")
        }
    }

    /// A message deleted, and its step without the result on the branch opened last: nothing is left to go to.
    @Test
    func `a branch that shows nothing is no version`() throws {
        let start = try Device()
        try start.send("u1", .answer)
        let devices = try [Device(start.data), Device(start.data)]
        try devices[0].send("a2", .steps)
        _ = try devices[0].store.erase(deleting: ["a2", "a2.call"])
        try devices[0].add(FDConvStore.select(under: "a2.call"))
        devices[1].clock.date = start.clock.date.addingTimeInterval(60)
        try devices[1].send("b2", .answer)
        let tree = try ConversationTree(data: Self.sync(devices))
        #expect(tree.branches(at: "u1.reply").count == 2)
        #expect(FDConvDisplayRows.branchVersions(of: tree).isEmpty, "\(FDConvDisplayRows.branchVersions(of: tree))")
    }

    /// A photo sent without words: the version shows the photo.
    @Test
    func `a version without an answer shows the files of the message`() throws {
        let photo = PIContentBlock.image(PIImageContent(data: "", mimeType: "image/png", fd: BlockFD(file: "photo.png", name: "Photo", id: "7F0B1E7C-0000-4000-8000-000000000001")))
        let start = try Device()
        try start.send("u1", .answer)
        let devices = try [Device(start.data), Device(start.data)]
        devices[1].clock.date = start.clock.date.addingTimeInterval(60)
        try devices[0].add(.init(id: "a2", parentId: "u1.reply", body: .message(.user(PIUserMessage(content: .blocks([photo]), timestamp: 0)))))
        try devices[1].send("b2", .error)
        let tree = try ConversationTree(data: Self.sync(devices))
        let shown = FDConvDisplayRows.versionAttachments(of: tree, forMessage: "b2.reply") { _ in Data([1]) }
        #expect(shown.mapValues { $0.map(\.name) } == ["a2": ["Photo"]], "\(shown)")
    }

    /// A file the model wrote in a turn that then has no answer: the chat shows it below the turn, and so does the version,
    /// also with the message deleted. Not the file of the turn above the split.
    @Test(arguments: [Ending.error, .nothing, .thinking], [false, true])
    func `a version without an answer shows the files the model wrote`(_ ending: Ending, messageDeleted: Bool) throws {
        func written(_ name: String, parent: String) -> FDConvStore.Record {
            .init(id: "\(name).result", parentId: parent, body: .message(.toolResult(PIToolResultMessage(
                toolCallId: "call-\(name)", toolName: "tool",
                content: [.text(PITextContent(text: "", fd: BlockFD(kind: "document", file: "\(name).txt", name: "\(name).html", id: UUID().uuidString)))],
                isError: false, timestamp: 0,
            ))))
        }
        let start = try Device()
        try start.add(Store.record(M.message("u1", parent: nil, ms: 0, text: "Message u1")))
        try start.add(E.calls("one.call", parent: "u1", "call-one"))
        try start.add(written("one", parent: "one.call"))
        try start.add(Store.record(M.message("u1.reply", parent: "one.result", ms: 0, text: "Answer u1", role: "assistant")))
        let devices = try [Device(start.data), Device(start.data)]
        devices[1].clock.date = start.clock.date.addingTimeInterval(60)
        try devices[0].send("a2", .nothing)
        try devices[0].add(E.calls("two.call", parent: "a2", "call-two"))
        try devices[0].add(written("two", parent: "two.call"))
        if ending != .nothing {
            let content: [PIContentBlock] = ending == .error ? [.text(PITextContent(text: ReplyErrorDocument.document(for: "No network")))] : [.thinking(PIThinkingContent(thinking: "Hmm."))]
            try devices[0].add(.init(id: "a2.reply", parentId: "two.result", body: .message(.assistant(PIAssistantMessage(
                content: content, api: "", provider: "", model: "", stopReason: ending == .error ? "error" : "stop", timestamp: 0,
                fd: ending == .error ? nil : MessageFD(placeholder: "Empty message."),
            )))))
        }
        if messageDeleted { _ = try devices[0].store.erase(deleting: ["a2"]) }
        try devices[1].send("b2", .answer)
        let tree = try ConversationTree(data: Self.sync(devices))
        let shown = FDConvDisplayRows.versionAttachments(of: tree, forMessage: "b2.reply") { _ in Data([1]) }
        #expect(shown.values.map { $0.map(\.name) } == [["two.html"]], "\(shown)")
        #expect(shown.values.joined().map(\.messageId) == ["two.result"], "\(shown)")
    }

    /// Devices that write, retry, delete, open other versions and sync in any order: nothing the user wrote is out of
    /// reach, and every button leads back.
    @Test
    func `every message can be reached after any mix of writing, deleting and syncing`() throws {
        var random = Random(state: 710)
        for round in 0 ..< 100 {
            let start = try Device()
            try start.send("u", .answer)
            let devices = try (0 ..< 3).map { _ in try Device(start.data) }
            var log: [String] = [], count = 0, now = start.clock.date
            for _ in 0 ..< 14 {
                let index = Int.random(in: 0 ..< 3, using: &random), device = devices[index]
                now = now.addingTimeInterval(10)
                device.clock.date = now
                let ending = try #require(Ending.allCases.randomElement(using: &random))
                let path = device.store.tree.activePath.filter { !$0.isErased }
                let user = path.last { FDConvDisplayRows.isUserMessage($0) }
                count += 1
                switch Int.random(in: 0 ..< 10, using: &random) {
                case 0 ... 3:
                    try device.send("m\(count)", ending)
                    log.append("\(index) m\(count) \(ending)")
                case 4:
                    guard let user else { continue }
                    try device.send("m\(count)", ending, retrying: user.id)
                    log.append("\(index) retry \(user.id) \(ending)")
                case 5, 6:
                    guard let reply = path.last(where: { if case .message(.assistant) = $0.body { true } else { false } }) else { continue }
                    _ = try device.store.erase(deleting: [reply.id])
                    log.append("\(index) delete \(reply.id)")
                case 7:
                    guard let user, user.id != "u" else { continue }
                    if Bool.random(using: &random) { _ = try device.store.erase(deleting: [user.id]) } else { try device.store.eraseSubtree(from: user.id) }
                    log.append("\(index) delete \(user.id)")
                case 8:
                    let versions = FDConvDisplayRows.branchVersions(of: device.store.tree).values.flatMap(\.self).compactMap { $0["id"] as? String }.sorted()
                    guard let version = versions.randomElement(using: &random) else { continue }
                    try device.store.select(leaf: version)
                    log.append("\(index) open \(version)")
                default:
                    _ = try Self.sync(devices)
                    log.append("sync")
                }
            }
            let tree = try ConversationTree(data: Self.sync(devices))
            try Self.expectAllReached(tree, "round \(round): \(log.joined(separator: ", "))")
        }
    }

    struct Random: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    // MARK: Retry

    /// Versions made by Retry alone are as they were: no button where a turn has no answer, whatever it ended with.
    @Test
    func `replies made by Retry alone have the button only below an answer`() throws {
        for ending in Ending.allCases where ending != .nothing {
            let device = try Device()
            try device.send("u1", .answer)
            try device.send("again", ending, retrying: "u1")
            let versions = FDConvDisplayRows.branchVersions(of: device.store.tree)
            let hasReply = [.answer, .thinking, .error, .stepsThenError].contains(ending)
            #expect(Array(versions.keys) == (hasReply ? ["u1.again.reply"] : []), "\(ending): \(versions)")
            #expect(versions.values.flatMap(\.self).allSatisfy { $0["holds_messages"] == nil && $0["document"] as? String == "Answer u1" }, "\(ending): \(versions)")
        }
    }

    // MARK: In the Chat

    /// The rows of the list, each as its kind, with the button where it is.
    @MainActor
    static func list(_ h: S.Harness) -> [String] {
        h.session.nonHintEntries().map { entry in
            if entry.id.hasPrefix("PreviousVersions.") { return "button" }
            return switch entry {
            case let .userContent(_, message, _): "user \(message.content)"
            case let .aiContent(_, message, _): "reply \(message.content)\(message.previousVersionCount > 0 ? " + button" : "")"
            case .activity: "activity"
            case .error: "error"
            default: "other"
            }
        }
    }

    /// The file now, and another device that has the same: it writes before what comes next here.
    @MainActor
    static func otherDevice(_ h: S.Harness) async throws -> Device {
        try await h.settle()
        let other = try Device(Data(contentsOf: h.store.jsonlURL), conversationId: h.conversation.id, creation: h.conversation.creation)
        other.clock.date = Date()
        other.step = 0.1
        try await Task.sleep(for: .milliseconds(1100))
        return other
    }

    /// The files of both devices meet, and the app opens the conversation again.
    @MainActor
    static func sync(_ h: S.Harness, _ other: Device) async throws {
        try await h.settle()
        try ConversationMerge.merge([Data(contentsOf: h.store.jsonlURL), other.data]).data.write(to: h.store.jsonlURL)
        await h.reopen()
    }

    @MainActor
    static func versionsList(in controller: UIViewController) -> PreviousVersionsController? {
        controller as? PreviousVersionsController ?? controller.children.lazy.compactMap { versionsList(in: $0) }.first
    }

    static let failure = Script.Reply.status(400, #"{"error":{"message":"Bad request from the scripted model."}}"#)

    /// On an iPhone: the turn after the split failed here. The button is there, a tap opens the list with what was written
    /// on the other device, "Use This Version" opens it, and its button leads back.
    @Test @MainActor
    func `the button shows where the turn has no answer, and opens what was written on the other device`() async throws {
        try await S.run(script: Script([.stream(Script.text("One.")), Self.failure, .stream(Script.text("Three."))])) { h in
            try await h.sendAndWait("First.")
            let other = try await Self.otherDevice(h)
            try other.send("other", .nothing)
            try await h.sendAndWait("Here.")
            #expect(Self.list(h) == ["user First.", "reply One.", "user Here.", "error"], "\(Self.list(h))")
            try await Self.sync(h, other)
            let here = ["user First.", "reply One.", "user Here.", "error", "button"]
            #expect(Self.list(h) == here, "\(Self.list(h))")

            func open(from rows: [String], showing text: String) async throws {
                try await withAsyncWindow(size: CGSize(width: 390, height: 844), makeKey: true) { window, controller in
                    window.windowScene = try #require(UIApplication.shared.connectedScenes.first { $0 is UIWindowScene } as? UIWindowScene)
                    let list = MessageListView()
                    list.frame = controller.view.bounds
                    controller.view.addSubview(list)
                    list.session = h.session
                    func button() -> UIButton? {
                        list.layoutIfNeeded()
                        return list.listView.visibleRowViews.lazy.compactMap { $0 as? AiMessageView }
                            .flatMap { $0.contentView.subviews.compactMap { $0 as? UIButton } }.first { !$0.isHidden && $0.bounds.height > 0 }
                    }
                    try await ConvTest.waitUntil(timeout: .seconds(15)) { button() != nil }
                    try await Task.sleep(for: .milliseconds(500))
                    let shown = try #require(button())
                    #expect(shown.accessibilityLabel == AiMessageView.previousVersionsTitle(count: 1))
                    let row = try #require(shown.superview?.superview)
                    #expect(row.bounds.contains(shown.convert(shown.bounds, to: row)), "cut off: \(shown.frame) in \(row.bounds)")
                    shown.sendActions(for: .touchUpInside)
                    let presented = try #require(controller.presentedViewController)
                    let versions = try #require(Self.versionsList(in: presented))
                    try await ConvTest.waitUntil { versions.viewIfLoaded?.window != nil && !presented.isBeingPresented }
                    var labels: [String] = [], use: UIButton?
                    versions.view.walkDescendants { view in
                        if let label = view as? UILabel, let text = label.text { labels.append(text) }
                        if let button = view as? UIButton, button.configuration?.title == String(localized: "Use This Version") { use = button }
                        if let card = view as? ChatMarkdownView { labels.append(card.textLabelView.attributedText.string) }
                        return false
                    }
                    #expect(labels.contains { $0.contains(text) }, "\(labels)")
                    try #require(use).sendActions(for: .touchUpInside)
                    try await ConvTest.waitUntil(timeout: .seconds(15)) { Self.list(h) != rows }
                    try await ConvTest.waitUntil(timeout: .seconds(15)) { controller.presentedViewController == nil }
                }
            }

            try await open(from: here, showing: "Message other")
            let there = ["user First.", "reply One.", "user Message other", "button"]
            #expect(Self.list(h) == there, "\(Self.list(h))")
            await h.reopen()
            #expect(Self.list(h) == there, "\(Self.list(h))")
            try await open(from: there, showing: "Here.")
            #expect(Self.list(h) == here, "\(Self.list(h))")
            await h.reopen()
            #expect(Self.list(h) == here, "\(Self.list(h))")

            // The chat goes on; the button stays with its turn.
            try await h.sendAndWait("Again.")
            #expect(Self.list(h) == here + ["user Again.", "reply Three."], "\(Self.list(h))")
        }
    }

    /// The answer above the split deleted here, and deleted there.
    @Test(arguments: [true, false]) @MainActor
    func `the button shows where the answer above was deleted on one device`(deletedHere: Bool) async throws {
        try await S.run(script: Script([.stream(Script.text("One.")), .stream(Script.text("Two."))])) { h in
            try await h.sendAndWait("First.")
            let other = try await Self.otherDevice(h)
            let answer = try #require(h.session.messages.last?.objectId)
            if !deletedHere { _ = try other.store.erase(deleting: [answer]) }
            try other.send("other", .answer)
            if deletedHere {
                h.session.delete(messageIdentifier: answer)
                try await ConvTest.waitUntil { h.session.messages.count == 1 }
            }
            try await h.sendAndWait("Here.")
            try await Self.sync(h, other)
            #expect(Self.list(h) == ["user First.", "user Here.", "reply Two. + button"], "\(Self.list(h))")
            let row = try #require(h.session.messages.last)
            let version = try #require(h.session.previousVersions(of: row).first)
            #expect(version.document == "Answer other")
            h.session.restorePreviousVersion(id: version.id, for: row.objectId)
            try await ConvTest.waitUntil { Self.list(h).last?.hasPrefix("reply Answer other") == true }
            #expect(Self.list(h) == ["user First.", "user Message other", "reply Answer other + button"], "\(Self.list(h))")
            await h.reopen()
            #expect(try h.session.previousVersions(of: #require(h.session.messages.last)).map(\.document) == ["Two."])
        }
    }
}
