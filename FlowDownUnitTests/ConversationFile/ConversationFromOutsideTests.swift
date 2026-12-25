import Foundation
@testable import Storage
import Testing

/// Someone else's copy of a conversation that is here, which went on there (`ConversationFromOutside`): what the person sees here
/// stays, and what the other one wrote is to be seen too.
@Suite(.serialized, .globalAppState)
struct ConversationFromOutsideTests {
    typealias F = DataAreaFixtures
    typealias C = AttachmentCleanupTests
    typealias Sandbox = DataAreaSandbox
    typealias Edited = ConversationContextReplacement

    private static func entry(_ id: String, _ parent: String?, _ ms: Int64, _ body: ConversationEntryBody) -> ConversationEntry {
        ConversationEntry(id: id, parentId: parent, timestamp: ConversationTimestamp.string(milliseconds: F.creationMs + ms), body: body)
    }

    static func question(_ id: String, _ parent: String?, _ ms: Int64, _ picture: Data? = nil) -> ConversationEntry {
        let blocks: [PIContentBlock] = [.text(PITextContent(text: id))] + (picture.map { [C.block($0)] } ?? [])
        return entry(id, parent, ms, .message(.user(PIUserMessage(content: .blocks(blocks), timestamp: F.creationMs + ms))))
    }

    static func answer(_ id: String, _ parent: String?, _ ms: Int64, fails: Bool = false) -> ConversationEntry {
        entry(id, parent, ms, .message(.assistant(PIAssistantMessage(
            content: fails ? [] : [.text(PITextContent(text: id))], api: "openai-completions", provider: "host", model: "m",
            stopReason: fails ? "error" : "stop", errorMessage: fails ? "No connection" : nil, timestamp: F.creationMs + ms,
        ))))
    }

    private static func edit(_ id: String, _ parent: String?, _ ms: Int64, of target: String, _ words: String) -> ConversationEntry {
        entry(id, parent, ms, .contextEdit(targetId: target, replacement: Edited(content: .text(words))))
    }

    /// What the conversation shows, message by message.
    static func shown(_ package: URL) throws -> [String] {
        let tree = try ConversationTree(contents: ConvArea.contents(package))
        return tree.shownEntries(on: tree.path(to: tree.activeLeafId)).compactMap(\.message).map { message in
            let content = message["content"]
            let words = content?.arrayValue?.compactMap { $0["text"]?.stringValue }.joined() ?? content?.stringValue ?? ""
            return words.isEmpty ? message["stopReason"]?.stringValue ?? "" : words
        }
    }

    /// The conversation both have, `q` and `a`, here and as a file the friend has.
    private static func both(_ place: C.Place) throws -> C.Place {
        try place.write([question("q", nil, 1, C.one), answer("a", "q", 2)], [C.one])
        let friend = place.area.rootURL.appendingPathComponent("friend.fdconv", isDirectory: true)
        try FileManager.default.copyItem(at: place.package, to: friend)
        return C.Place(area: place.area, versions: place.versions, id: place.id, package: friend)
    }

    private static func with(_ label: String, _ body: (_ here: C.Place, _ friend: C.Place) throws -> Void) throws {
        try C.withLocal(label) { place in try body(place, both(place)) }
    }

    @discardableResult
    private static func open(_ friend: C.Place) throws -> FilesConversationChange.Import {
        guard case let .imported(imported) = try FilesConversationChange.importPackage(friend.package, into: friend.area) else { throw CocoaError(.fileReadUnknown) }
        return imported
    }

    private static func count(_ place: C.Place) -> Int { FDConvStore.packages(root: place.area.conversationsURL).count }

    // MARK: Into One Of Its Own

    enum Case: CaseIterable, Sendable {
        case friendFailed, answerDeletedHere, bothRetried, friendRetriedInTheMiddle, friendEdited
    }

    /// Whoever wrote last.
    @Test(arguments: Case.allCases, [true, false])
    func `a copy that went on differently is a conversation of its own, and the one here is not touched`(_ what: Case, friendIsLater: Bool) throws {
        try Self.with("outside-differs") { here, friend in
            let mine: Int64 = friendIsLater ? 10 : 100, theirs: Int64 = 50
            var (expected, last) = (["q", "a", "their question", "their answer"], "a")
            switch what {
            case .answerDeletedHere:
                try here.erase(["a"], at: C.now())
                (expected, last) = (["q", "their question", "their answer"], "q")
                fallthrough
            case .friendFailed:
                try friend.write([Self.question("their question", "a", theirs, C.two), Self.answer("their answer", "their question", theirs + 1, fails: what == .friendFailed)], [C.two])
                if what == .friendFailed { expected[3] = "error" }
            case .bothRetried, .friendRetriedInTheMiddle:
                try friend.write([Self.answer("their answer", "q", theirs)])
                expected = ["q", "their answer"]
                if what == .bothRetried { last = "q" }
            case .friendEdited:
                try friend.write([Self.edit("edit", "a", theirs, of: "q", "their words")])
                expected = ["their words", "a"]
            }
            try here.write([Self.question("my question", last, mine), Self.answer("my answer", "my question", mine + 1)])
            try here.write([Self.entry("title", "my answer", mine + 2, .sessionInfo(name: "Mine"))])
            try friend.write([Self.entry("their title", "a", 200, .sessionInfo(name: "Theirs"))])

            let before = Sandbox.snapshot(of: here.package)
            let imported = try Self.open(friend)
            #expect(imported.conversationId != here.id && imported.title == "Theirs")
            #expect(Sandbox.snapshot(of: here.package) == before)
            let (there, files) = try (Self.shown(imported.package), Set(ConversationConflictTests.attachments(imported.package)))
            #expect(there == expected)
            #expect(files == friend.files)

            let all = Sandbox.snapshot(of: here.area.rootURL)
            #expect(try Self.open(friend).package == imported.package)
            #expect(Sandbox.snapshot(of: here.area.rootURL) == all, "opened twice")
        }
    }

    @Test
    func `one that only went on goes into the one here, also below what was deleted on either side`() throws {
        try Self.with("outside-goes-on") { here, friend in
            for place in [here, friend] {
                try place.write([Self.question("b", "a", 3), Self.answer("c", "b", 4), Self.question("d", "c", 5), Self.answer("e", "d", 6)])
            }
            try here.erase(["e"], at: C.now())
            try friend.erase(["b"], at: C.now())
            try friend.write([Self.question("f", "e", 7), Self.answer("g", "f", 8)])
            for _ in 0 ..< 2 {
                #expect(try Self.open(friend).conversationId == here.id)
                #expect(try Self.shown(here.package) == ["q", "a", "b", "c", "d", "f", "g"])
                #expect(Self.count(here) == 1)
            }
        }
    }

    @Test
    func `an old file of one's own only opens the conversation here`() throws {
        try Self.with("outside-old") { here, old in
            try old.write([Self.question("b", "a", 3), Self.answer("c", "b", 4)])
            // The rest was written, deleted, retried and renamed since.
            try here.write([Self.question("b", "a", 3), Self.answer("c", "b", 4), Self.answer("again", "q", 5), Self.question("next", "again", 6), Self.answer("last", "next", 7)])
            try here.write([Self.entry("title", "last", 8, .sessionInfo(name: "Mine")), Self.edit("edit", "last", 9, of: "next", "new words")])
            try here.erase(["b", "last"], at: C.now())
            let before = Sandbox.snapshot(of: here.area.rootURL)
            let imported = try Self.open(old)
            #expect(imported.conversationId == here.id && imported.package.path == here.package.path)
            #expect(Sandbox.snapshot(of: here.area.rootURL) == before)
        }
    }

    private static func meta(_ id: String, _ parent: String?, _ ms: Int64, _ info: ConversationInfo) throws -> ConversationEntry {
        try entry(id, parent, ms, #require(info.records(parentId: parent).first).body)
    }

    @Test
    func `a friend's title, icon, favourite and auto-rename do not change those of the conversation here`() throws {
        try Self.with("outside-title") { here, friend in
            try here.write([Self.entry("title", "a", 3, .sessionInfo(name: "Mine"))])
            try here.write([Self.meta("meta", "a", 4, ConversationInfo(icon: .emoji("🌱"), isFavorite: true, autoRename: true, modelId: "my model"))])
            try friend.write([Self.entry("their title", "a", 200, .sessionInfo(name: "Theirs"))])
            try friend.write([Self.meta("their meta", "their title", 201, ConversationInfo(icon: .emoji("🔥"), isFavorite: false, autoRename: false, modelId: "their model"))])
            // As pi writes on: below the last line, whatever it is.
            try friend.write([Self.question("b", "their meta", 202), Self.answer("c", "b", 203)])
            let before = try ConversationInfo(contents: here.contents())
            for _ in 0 ..< 2 {
                let imported = try Self.open(friend)
                #expect(imported.conversationId == here.id && imported.title == "Mine")
                #expect(try ConversationInfo(contents: here.contents()) == before)
                #expect(try Self.shown(here.package) == ["q", "a", "b", "c"])
                #expect(Self.count(here) == 1)
            }
        }
    }

    @Test(arguments: [true, false], [true, false])
    func `a title or an icon the conversation here does not have comes from the file, and nothing else about it`(hasTitle: Bool, hasIcon: Bool) throws {
        try Self.with("outside-title-missing-\(hasTitle)-\(hasIcon)") { here, friend in
            let mine = ConversationInfo(title: hasTitle ? "Mine" : nil, icon: hasIcon ? .emoji("🌱") : nil, autoRename: true)
            if let title = mine.title { try here.write([Self.entry("title", "a", 3, .sessionInfo(name: title))]) }
            try here.write([Self.meta("meta", "a", 4, ConversationInfo(icon: mine.icon, autoRename: true))])
            try friend.write([Self.entry("their title", "a", 200, .sessionInfo(name: "Theirs"))])
            try friend.write([Self.meta("their meta", "their title", 201, ConversationInfo(icon: .emoji("🔥"), isFavorite: true, autoRename: false, modelId: "their model"))])
            try friend.write([Self.question("b", "their meta", 202), Self.answer("c", "b", 203)])
            let expected = ConversationInfo(title: mine.title ?? "Theirs", icon: mine.icon ?? .emoji("🔥"), autoRename: true)
            for _ in 0 ..< 2 {
                #expect(try Self.open(friend).conversationId == here.id)
                #expect(try ConversationInfo(contents: here.contents()) == expected)
                #expect(try Self.shown(here.package) == ["q", "a", "b", "c"])
            }
            // From now on it has its own.
            try friend.write([Self.entry("title 2", "c", 300, .sessionInfo(name: "Two")), Self.meta("meta 2", "c", 301, ConversationInfo(icon: .emoji("❄️")))])
            #expect(try Self.open(friend).conversationId == here.id)
            #expect(try ConversationInfo(contents: here.contents()) == expected)
        }
    }

    @Test
    func `the title and the icon of a conversation made from a file follow the file until others are chosen here`() throws {
        try Self.with("outside-title-follows") { here, friend in
            try here.write([Self.question("mine", "a", 10)])
            try friend.write([Self.question("theirs", "a", 50), Self.entry("title 1", "theirs", 51, .sessionInfo(name: "One"))])
            let first = try Self.open(friend)
            let new = C.Place(area: here.area, versions: here.versions, id: first.conversationId, package: first.package)
            func info() throws -> ConversationInfo { try ConversationInfo(contents: new.contents()) }
            #expect(try info().title == "One")

            try friend.write([Self.entry("title 2", "theirs", 60, .sessionInfo(name: "Two")), Self.meta("meta 2", "theirs", 61, ConversationInfo(icon: .emoji("🌱")))])
            #expect(try Self.open(friend).package == first.package)
            #expect(try info() == ConversationInfo(title: "Two", icon: .emoji("🌱")))

            let leaf = try ConversationTree(contents: new.contents()).activeLeafId
            try new.write([Self.entry("chosen here", leaf, 70, .sessionInfo(name: "Mine"))])
            try friend.write([Self.entry("title 3", "theirs", 80, .sessionInfo(name: "Three")), Self.meta("meta 3", "theirs", 81, ConversationInfo(icon: .emoji("🔥")))])
            try friend.write([Self.answer("their answer", "theirs", 82)])
            let later = try Self.open(friend)
            #expect(later.package == first.package && later.title == "Mine")
            #expect(try info() == ConversationInfo(title: "Mine", icon: .emoji("🔥")))
            #expect(try Self.shown(first.package) == ["q", "a", "theirs", "their answer"])
        }
    }

    // MARK: The Same One Again

    @Test
    func `a later copy goes on in the same new one, wherever it differs, and it shows what the friend has`() throws {
        try Self.with("outside-later") { here, friend in
            try here.write([Self.question("mine", "a", 10)])
            try friend.write([Self.question("their first", "a", 50, C.two)], [C.two])
            let first = try Self.open(friend), before = Sandbox.snapshot(of: here.package)
            func check(_ expected: [String], _ comment: Comment) throws {
                #expect(try Self.open(friend).package == first.package, comment)
                let (there, theirs) = try (Self.shown(first.package), Self.shown(friend.package))
                #expect(there == expected && theirs == expected, comment)
                #expect(Self.count(here) == 2, comment)
            }
            try friend.write([Self.answer("their second", "their first", 60)])
            try check(["q", "a", "their first", "their second"], "written on")

            // From another device of the friend, earlier than all that is known here.
            try friend.write([Self.answer("other answer", "q", 3), Self.question("other question", "other answer", 70)])
            try ConversationMerge.normalize(Data(contentsOf: friend.jsonl)).write(to: friend.jsonl)
            #expect(try friend.contents().lines.firstIndex { $0.id == "other answer" } == 2)
            try check(["q", "other answer", "other question"], "differs earlier")

            try friend.write([Self.edit("edit", "other question", 80, of: "q", "their words")])
            try friend.erase(["other answer"], at: C.now())
            try check(["their words", "other question"], "edited and deleted")

            // The person takes theirs away, so it would fit here now.
            try here.erase(["mine"], at: C.now())
            let now = Sandbox.snapshot(of: here.package)
            try friend.write([Self.answer("their third", "edit", 90)])
            try check(["their words", "other question", "their third"], "fits again")
            #expect(before != now && Sandbox.snapshot(of: here.package) == now)
        }
    }

    @Test
    func `what the person writes or deletes in the new one is safe from a later copy too`() throws {
        try Self.with("outside-own-words") { here, friend in
            try here.erase(["a"], at: C.now())
            try here.write([Self.question("mine", "q", 10)])
            try friend.write([Self.question("theirs", "a", 50), Self.answer("their answer", "theirs", 51)])
            let first = try Self.open(friend)
            let new = C.Place(area: here.area, versions: here.versions, id: first.conversationId, package: first.package)
            let ids = try Dictionary(uniqueKeysWithValues: zip(friend.contents().lines.compactMap(\.id), new.contents().lines.compactMap(\.id)))

            // Something deleted here only now stays there.
            try here.erase(["q"], at: C.now())
            try new.erase([#require(ids["their answer"])], at: C.now())
            try friend.write([Self.question("theirs too", "their answer", 60)])
            #expect(try Self.open(friend).package == first.package)
            #expect(try Self.shown(first.package) == ["q", "theirs", "theirs too"])

            let leaf = try ConversationTree(contents: new.contents()).activeLeafId
            try new.write([Self.question("mine again", leaf, 70)])
            try friend.write([Self.answer("their last", "theirs too", 80)])
            let before = Sandbox.snapshot(of: first.package)
            let second = try Self.open(friend)
            #expect(second.package != first.package && Sandbox.snapshot(of: first.package) == before)
            #expect(try Self.shown(second.package) == ["q", "theirs", "theirs too", "their last"])
            try friend.write([Self.question("one more", "their last", 90)])
            #expect(try Self.open(friend).package == second.package)
            #expect(try Self.shown(second.package) == ["q", "theirs", "theirs too", "their last", "one more"])
            #expect(Self.count(here) == 3)
        }
    }

    @Test
    func `the new one comes back once when it was deleted, and goes on when the one here was`() throws {
        try Self.with("outside-deleted") { here, friend in
            let root = here.area.conversationsURL
            try here.write([Self.question("mine", "a", 10)])
            try friend.write([Self.question("theirs", "a", 50)])
            let first = try Self.open(friend)
            try ConversationDeletion.delete(conversationId: first.conversationId, package: first.package, root: root, deletedAt: C.now())
            let back = try Self.open(friend)
            #expect(back.conversationId != first.conversationId && back.conversationId != here.id)
            #expect(try Self.open(friend).package == back.package)
            #expect(Self.count(here) == 2)

            try ConversationDeletion.delete(conversationId: here.id, package: here.package, root: root, deletedAt: C.now())
            try friend.write([Self.answer("their answer", "theirs", 60)])
            #expect(try Self.open(friend).package == back.package)
            #expect(try Self.shown(back.package) == ["q", "a", "theirs", "their answer"])
            #expect(Self.count(here) == 1)
        }
    }

    @Test
    func `while the one here has not come yet, a later copy goes on in the new one and does not take its place`() throws {
        try Self.with("outside-not-here-yet") { here, friend in
            try here.write([Self.question("mine", "a", 10)])
            try friend.write([Self.question("theirs", "a", 50)])
            let first = try Self.open(friend), away = here.area.rootURL.appendingPathComponent("away.fdconv")
            try FileManager.default.moveItem(at: here.package, to: away)
            try friend.write([Self.answer("their answer", "theirs", 60)])
            let later = try Self.open(friend)
            #expect(later.package == first.package)
            // Or a deletion of the one here, made in Files meanwhile, would go to the new one.
            #expect(later.leavesOwn)
            #expect(!F.exists(here.package))
            #expect(try Self.shown(first.package) == ["q", "a", "theirs", "their answer"])
        }
    }

    @Test
    func `an edit of what was deleted here does not bring its words back`() throws {
        func edited(_ friend: C.Place, _ target: String, _ ms: Int64) throws {
            try friend.write([Self.edit("edit \(ms)", target, ms, of: target, "secret"), Self.question("after \(ms)", "edit \(ms)", ms + 1)])
        }
        func words(_ package: URL) throws -> String { try String(decoding: Data(contentsOf: ConversationPackage.jsonlURL(package: package)), as: UTF8.self) }
        try Self.with("outside-edit-deleted") { here, friend in
            try here.erase(["a"], at: C.now())
            try edited(friend, "a", 20)
            #expect(try Self.open(friend).conversationId == here.id)
            #expect(try Self.shown(here.package) == ["q", "after 20"])
            #expect(try !words(here.package).contains("secret"))

            // Into a new one, and into that one again.
            try here.write([Self.question("mine", "after 20", 30)])
            try friend.write([Self.answer("theirs", "after 20", 40)])
            let first = try Self.open(friend)
            #expect(first.conversationId != here.id)
            #expect(try !words(first.package).contains("secret"))
            let new = C.Place(area: here.area, versions: here.versions, id: first.conversationId, package: first.package)
            try new.erase([#require(ConversationTree(contents: new.contents()).activeLeafId)], at: C.now())
            try edited(friend, "theirs", 50)
            #expect(try Self.open(friend).package == first.package)
            #expect(try Self.shown(first.package) == ["q", "after 20", "after 50"])
            #expect(try !words(first.package).contains("secret"))
        }
    }

    @Test
    func `in iCloud the new one is downloaded first, and nothing is written before that`() throws {
        try C.withICloud("outside-cloud") { _, here in
            let friend = try Self.both(here)
            try here.write([Self.question("mine", "a", 10)])
            try friend.write([Self.question("theirs", "a", 50)])
            let first = try Self.open(friend)
            #expect(first.conversationId != here.id)
            try FileManager.default.removeItem(at: first.package)
            try F.placeholder(for: first.package)
            let before = Sandbox.snapshot(of: here.area.rootURL)
            guard case let .notDownloaded(url) = try FilesConversationChange.importPackage(friend.package, into: here.area) else {
                return #expect(Bool(false), "taken in")
            }
            #expect(url.lastPathComponent == first.package.lastPathComponent)
            #expect(Sandbox.snapshot(of: here.area.rootURL) == before)
        }
    }
}
