@testable import ChatClientKit
@preconcurrency @testable import FlowDown
import Foundation
import ImageIO
import ObjectiveC.runtime
import Storage
import Testing
import UIKit
import UniformTypeIdentifiers

/// Pure prompt-cache invariants that remain independent of 6.0's `FDConvSession` suite (`FDConvPromptCacheTests`):
/// language-independent legacy replay, deterministic audio transcoding, and thread-safe token estimation.
@Suite(.serialized, .globalAppState)
struct PromptCacheTests {
    @Test @MainActor
    func `rows written before tool output was stored replay the same English text in any app language`() async throws {
        let session = ConversationSession.makeInMemoryForTesting()
        defer { AppLanguage.use(nil) }
        let tool = ConvTest.append(session, .toolHint)
        session.encodeToolRequestAndAttachToToolMessage(ToolRequest(id: "call_old", name: "ping", args: "{}"), message: tool)
        tool.update(\.toolStatus, to: .init(name: "ping", state: ToolCallState.succeeded, message: ""))
        let search = ConvTest.append(session, .webSearch)
        session.encodeToolRequestAndAttachToToolMessage(ToolRequest(id: "call_search", name: "web_search", args: #"{"query":"tea"}"#), message: search)
        let user = ConvTest.append(session, .user, "Listen to this.")
        session.addAttachments([.init(type: .audio, name: "clip.m4a", previewImage: .init(), imageRepresentation: Data([1, 2, 3]), textRepresentation: "", storageSuffix: UUID().uuidString)], to: user)

        let english = Self.encoded(await ConvTest.replay(session))
        AppLanguage.use("zh-Hans")
        #expect(PromptCacheResetReason.other.hintText == "推理缓存已失效。", "the language switch did not take effect: \(AppLanguage.diagnostics)")
        let chinese = Self.encoded(await ConvTest.replay(session))
        #expect(english == chinese)
        let text = String(decoding: Data(english.joined()), as: UTF8.self)
        #expect(text.contains("Tool executed successfully with no output") && text.contains("Search completed with no results"))
        #expect(text.contains(#"Audio attachment \"clip.m4a\" was skipped because the active model does not support audio input."#))
    }

    @Test @MainActor
    func `an audio clip is converted to the same bytes every turn`() async throws {
        let clip = try Data(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/sample.m4a"))
        var sizes: [Int] = []
        var converted: Set<Data> = []
        for _ in 0 ..< 10 {
            let result = try await AudioTranscoder.transcode(data: clip, fileExtension: "m4a", output: .compressedQualityWAV)
            #expect(result.format == "wav" && result.duration > 0)
            sizes.append(result.data.count)
            converted.insert(result.data)
        }
        NSLog("PROMPT_CACHE_AUDIO clip=%ld bytes, 10 conversions: wav sizes %@, distinct results %ld", clip.count, sizes.map { String($0) }.joined(separator: ","), converted.count)
        #expect(converted.count == 1, "converting the same clip gave different bytes: \(sizes)")
    }

    @Test
    func `token counts are the same from many tasks at once and from the kept per-message counts`() async throws {
        let call = ChatRequestBody.Message.ToolCall(id: "call_1", function: .init(name: "web_scraper", arguments: #"{"url":"https://example.com/kyoto"}"#), extraFields: nil)
        let messages: [ChatRequestBody.Message] = [
            .system(content: .text("You are FlowDown.")),
            .user(content: .text(Self.prose(seed: 7, characters: 3000))),
            .user(content: .parts([.imageURL(try #require(URL(string: "data:image/png;base64,iVBORw0KGgo="))), .text("What is in this picture?")])),
            .assistant(content: .text("Let me check the weather."), toolCalls: [call], reasoning: String(repeating: "thinking about the route. ", count: 40)),
            .tool(content: .text("Sunny, 18°C"), toolCallID: "call_1"),
            .user(content: .text("日本語のテキストと emoji 🎉 mixed, with numbers 12345 and symbols {}[]")),
        ]
        for includingReasoning in [true, false] {
            let expected = try await ConvTest.runOffMain {
                messages.map { ModelManager.shared.calculateEstimateTokensUsingCommonEncoder(input: [$0], tools: [], includingReasoning: includingReasoning) }
            }
            let concurrent = try await withThrowingTaskGroup(of: [Int].self) { group in
                for _ in 0 ..< 8 {
                    group.addTask {
                        try await ConvTest.runOffMain {
                            messages.map { ModelManager.shared.calculateEstimateTokensUsingCommonEncoder(input: [$0], tools: [], includingReasoning: includingReasoning) }
                        }
                    }
                }
                var results: [[Int]] = []
                for try await result in group { results.append(result) }
                return results
            }
            #expect(concurrent.count == 8 && concurrent.allSatisfy { $0 == expected })
            let kept = try await ConvTest.runOffMain {
                let encoder = CommonTokenEncoder.digestEncoder()
                return (0 ..< 2).map { _ in messages.map { ModelManager.shared.estimateTokensUsingCommonEncoder(message: $0, includingReasoning: includingReasoning, digestEncoder: encoder) } }
            }
            #expect(kept == [expected, expected])
        }
        let withReasoning = try await ConvTest.runOffMain {
            ModelManager.shared.estimateTokensUsingCommonEncoder(message: messages[3], includingReasoning: true, digestEncoder: CommonTokenEncoder.digestEncoder())
        }
        let withoutReasoning = try await ConvTest.runOffMain {
            ModelManager.shared.estimateTokensUsingCommonEncoder(message: messages[3], includingReasoning: false, digestEncoder: CommonTokenEncoder.digestEncoder())
        }
        #expect(withReasoning > withoutReasoning + 100, "a count kept without reasoning must not answer for one with reasoning")
    }

    private static func encoded(_ messages: [ChatRequestBody.Message]) -> [Data] {
        let encoder = PromptCacheSnapshot.encoder(preservesReasoning: true)
        return messages.map { (try? encoder.encode($0)) ?? Data() }
    }

    private static func prose(seed: Int, characters: Int) -> String {
        let words = ["the", "model", "plan", "Kyoto", "temple", "garden", "weather", "morning", "train", "ticket", "lunch", "river", "walk", "museum", "evening",
                     "market", "photo", "tea", "quiet", "street", "visit", "route", "station", "hours", "open", "price", "minutes", "north", "bridge", "shrine",
                     "maple", "autumn", "crowd", "early", "we", "can", "take", "a", "to", "and", "is", "in", "for", "with", "after", "before", "about", "then"]
        var state = UInt64(truncatingIfNeeded: seed) &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        var text = ""
        var inSentence = 0
        while text.utf8.count < characters {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            let word = words[Int(state >> 33) % words.count]
            if inSentence == 0 {
                if !text.isEmpty { text += " " }
                text += word.prefix(1).uppercased()
                text += word.dropFirst()
            } else {
                text += " " + word
            }
            inSentence += 1
            if inSentence > 6 + Int(state >> 61) * 3 {
                text += "."
                inSentence = 0
            }
        }
        return text
    }
}

// MARK: - Tools

/// Tools the scripted model calls: plain text, empty output, an image, one that needs approval, and one that fails.
enum PromptCacheTools {
    final class StubTool: ModelTool, @unchecked Sendable {
        let name: String
        let access: ModelToolAccess
        /// The definition's `strict`: nil leaves it out; the app's own tools all say false.
        let strict: Bool?
        let run: @Sendable (ModelToolArguments) async throws -> ModelToolOutput

        init(_ name: String, access: ModelToolAccess = .general, strict: Bool? = nil, run: @escaping @Sendable (ModelToolArguments) async throws -> ModelToolOutput) {
            self.name = name
            self.access = access
            self.strict = strict
            self.run = run
        }

        var definition: ChatRequestBody.Tool {
            .function(name: name, description: "Unit test tool \(name).", parameters: ["type": "object", "properties": ["query": ["type": "string"]], "additionalProperties": false], strict: strict)
        }

        var interfaceName: String { name }
        var interfaceIcon: String { "hammer" }
        func execute(_ arguments: ModelToolArguments, context _: ModelToolContext) async throws -> ModelToolOutput { try await run(arguments) }
    }

    /// A 3000 by 40 opaque PNG of noise, so the stored JPEG at 2048 pixels is smaller than the original.
    static let wideImage: Data = {
        let width = 3000, height = 40
        var state: UInt32 = 0x1234_5678
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for index in stride(from: 0, to: pixels.count, by: 4) {
            for channel in 0 ..< 3 {
                state = state &* 1_664_525 &+ 1_013_904_223
                pixels[index + channel] = UInt8(truncatingIfNeeded: state >> 24)
            }
        }
        let output = NSMutableData()
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let image = CGImage(
                  width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent,
              ),
              let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil)
        else { return Data() }
        CGImageDestinationAddImage(destination, image, nil)
        CGImageDestinationFinalize(destination)
        return output as Data
    }()

    static let lookup = StubTool("lookup") { .init(text: "Result for \($0.string("query") ?? "nothing").") }
    static let ping = StubTool("ping") { _ in .init(text: "") }
    static let snapshot = StubTool("snapshot") { _ in .init(text: "", images: [.init(name: "snapshot.png", data: wideImage, mimeType: "image/png")]) }
    static let privateNotes = StubTool("private_notes", access: .privateData) { _ in .init(text: "Secret notes.") }
    static let report = StubTool("report") { _ in .init(text: "Full report.\n" + String(repeating: "word ", count: 3000)) }
    static let hugeReport = StubTool("huge_report") { _ in .init(text: "Full report.\n" + String(repeating: "word ", count: 5000)) }
    static let broken = StubTool("broken") { _ in throw NSError(domain: "UnitTest", code: 1, userInfo: [NSLocalizedDescriptionKey: "Disk is full."]) }
    static var all: [any ModelTool] { [lookup, ping, snapshot, privateNotes, broken] }
}

// MARK: - Wire bytes

/// Cuts exact byte ranges out of an encoded request body. The body is written with sorted keys, so it reads
/// `{"messages":[…],"model":…,"stream":true,"tools":[…]}`: the keys after "messages" follow the array, which is why a
/// request can only continue an earlier one inside the "messages" array, never as a prefix of the whole body.
enum WireJSON {
    struct Missing: Error {}

    /// The bytes of the top-level array `key`, brackets included.
    static func array(_ key: String, in body: Data) throws -> Data { try scan(key, in: body).array }

    /// The bytes of each element of the top-level array `key`.
    static func elements(_ key: String, in body: Data) throws -> [Data] { try scan(key, in: body).elements }

    /// Whether `earlier`'s messages start `later`'s, byte for byte: the earlier array without its closing bracket
    /// begins the later one and is followed by a comma. Every message is encoded on its own with sorted keys,
    /// so the same message always yields the same bytes, and a changed one shows up as a mismatch.
    static func continues(_ earlier: Data, into later: Data) throws -> Bool {
        let head = try array("messages", in: earlier).dropLast()
        let tail = try array("messages", in: later)
        return tail.count > head.count + 1 && tail.starts(with: head) && tail[tail.startIndex + head.count] == UInt8(ascii: ",")
    }

    static func imageURLs(in body: Data) throws -> [String] {
        let messages = try #require(ConvTest.jsonObject(body)["messages"] as? [[String: Any]])
        return messages.flatMap { message -> [String] in
            guard let parts = message["content"] as? [[String: Any]] else { return [] }
            return parts.compactMap { ($0["image_url"] as? [String: Any])?["url"] as? String }
        }
    }

    private static func scan(_ key: String, in body: Data) throws -> (array: Data, elements: [Data]) {
        let bytes = [UInt8](body)
        let marker = Array("\"\(key)\":[".utf8)
        var depth = 0
        var inString = false
        var escaped = false
        var arrayStart: Int?
        var elementStart = 0
        var elements: [Data] = []
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            if inString {
                if escaped {
                    escaped = false
                } else if byte == UInt8(ascii: "\\") {
                    escaped = true
                } else if byte == UInt8(ascii: "\"") {
                    inString = false
                }
                index += 1
                continue
            }
            if arrayStart == nil, depth == 1, bytes[index...].starts(with: marker) {
                index += marker.count
                arrayStart = index - 1
                elementStart = index
                depth = 2
                continue
            }
            switch byte {
            case UInt8(ascii: "\""):
                inString = true
            case UInt8(ascii: "{"), UInt8(ascii: "["):
                depth += 1
            case UInt8(ascii: "}"), UInt8(ascii: "]"):
                depth -= 1
                if let start = arrayStart, depth == 1 {
                    if index > elementStart { elements.append(Data(bytes[elementStart ..< index])) }
                    return (Data(bytes[start ... index]), elements)
                }
            case UInt8(ascii: ","):
                if arrayStart != nil, depth == 2 {
                    elements.append(Data(bytes[elementStart ..< index]))
                    elementStart = index + 1
                }
            default:
                break
            }
            index += 1
        }
        throw Missing()
    }
}

// MARK: - App language

/// Makes the app's string lookups answer from another language's table, as they do after the app is relaunched in that
/// language. Every `NSBundle` lookup by key for the app bundle is redirected, whichever entry point Foundation uses.
enum AppLanguage {
    nonisolated(unsafe) private static var table: [String: String]?
    nonisolated(unsafe) private static var redirected: [String] = []
    nonisolated(unsafe) private static var hits: [String: Int] = [:]
    private static let lock = NSLock()

    /// Switches to `language` (an .lproj name); nil switches back.
    static func use(_ language: String?) {
        installIfNeeded()
        let url = language.flatMap { Bundle.main.url(forResource: "Localizable", withExtension: "strings", subdirectory: nil, localization: $0) }
        let loaded = url.flatMap { NSDictionary(contentsOf: $0) as? [String: String] }
        lock.withLock { table = loaded }
    }

    /// What the switch found, for a failed expectation.
    static var diagnostics: String {
        lock.withLock { "table entries: \(table?.count ?? -1), redirected: \(redirected), hits: \(hits)" }
    }

    private static func override(_ bundle: AnyObject, _ arguments: [AnyObject?], tableIndex: Int, selector: String, appPath: String) -> AnyObject? {
        guard let key = arguments.first.flatMap({ $0 as? String }), (bundle as? Bundle)?.bundlePath == appPath else { return nil }
        let tableName = arguments[tableIndex] as? String
        guard tableName == nil || tableName == "Localizable" else { return nil }
        return lock.withLock {
            guard let table else { return nil }
            hits[selector, default: 0] += 1
            return table[key].map { $0 as NSString }
        }
    }

    private static func installIfNeeded() {
        guard lock.withLock({ redirected.isEmpty }) else { return }
        let appPath = Bundle.main.bundlePath
        var count: UInt32 = 0
        guard let methods = class_copyMethodList(Bundle.self, &count) else { return }
        defer { free(methods) }
        for index in 0 ..< Int(count) {
            let method = methods[index]
            let name = NSStringFromSelector(method_getName(method))
            guard name.hasPrefix("localizedStringForKey:") || name.hasPrefix("_localizedStringForKey:"),
                  let tableIndex = name.split(separator: ":").firstIndex(of: "table"),
                  let encoding = method_getTypeEncoding(method),
                  redirect(method, name: name, types: String(cString: encoding).filter { !$0.isNumber }, tableIndex: tableIndex, appPath: appPath)
            else { continue }
            lock.withLock { redirected.append(name) }
        }
    }

    /// Replaces one lookup whose arguments are objects (and an optional trailing BOOL); other shapes are left alone.
    private static func redirect(_ method: Method, name: String, types: String, tableIndex: Int, appPath: String) -> Bool {
        let selector = method_getName(method)
        let implementation = method_getImplementation(method)
        let replacement: Any
        switch types {
        case "@@:@@@":
            typealias Original = @convention(c) (AnyObject, Selector, AnyObject?, AnyObject?, AnyObject?) -> AnyObject?
            let original = unsafeBitCast(implementation, to: Original.self)
            let block: @convention(block) (AnyObject, AnyObject?, AnyObject?, AnyObject?) -> AnyObject? = { bundle, a, b, c in
                override(bundle, [a, b, c], tableIndex: tableIndex, selector: name, appPath: appPath) ?? original(bundle, selector, a, b, c)
            }
            replacement = block
        case "@@:@@@@":
            typealias Original = @convention(c) (AnyObject, Selector, AnyObject?, AnyObject?, AnyObject?, AnyObject?) -> AnyObject?
            let original = unsafeBitCast(implementation, to: Original.self)
            let block: @convention(block) (AnyObject, AnyObject?, AnyObject?, AnyObject?, AnyObject?) -> AnyObject? = { bundle, a, b, c, d in
                override(bundle, [a, b, c, d], tableIndex: tableIndex, selector: name, appPath: appPath) ?? original(bundle, selector, a, b, c, d)
            }
            replacement = block
        case "@@:@@@@@":
            typealias Original = @convention(c) (AnyObject, Selector, AnyObject?, AnyObject?, AnyObject?, AnyObject?, AnyObject?) -> AnyObject?
            let original = unsafeBitCast(implementation, to: Original.self)
            let block: @convention(block) (AnyObject, AnyObject?, AnyObject?, AnyObject?, AnyObject?, AnyObject?) -> AnyObject? = { bundle, a, b, c, d, e in
                override(bundle, [a, b, c, d, e], tableIndex: tableIndex, selector: name, appPath: appPath) ?? original(bundle, selector, a, b, c, d, e)
            }
            replacement = block
        case "@@:@@@@@B":
            typealias Original = @convention(c) (AnyObject, Selector, AnyObject?, AnyObject?, AnyObject?, AnyObject?, AnyObject?, Bool) -> AnyObject?
            let original = unsafeBitCast(implementation, to: Original.self)
            let block: @convention(block) (AnyObject, AnyObject?, AnyObject?, AnyObject?, AnyObject?, AnyObject?, Bool) -> AnyObject? = { bundle, a, b, c, d, e, flag in
                override(bundle, [a, b, c, d, e], tableIndex: tableIndex, selector: name, appPath: appPath) ?? original(bundle, selector, a, b, c, d, e, flag)
            }
            replacement = block
        default:
            return false
        }
        method_setImplementation(method, imp_implementationWithBlock(replacement))
        return true
    }
}
