@testable import FlowDown
import Foundation
import ScriptRuntime
import Storage
import Testing

/// Read-only `Chat.*` conversation folder functions (`ScriptChatFolderAPI`) and their integration with `MTFlowDownScriptTool`.
@Suite(.serialized)
struct ScriptChatFolderAPITests {
    private typealias F = ScriptFileFixtures

    private static func makePackage() throws -> (base: URL, package: URL, files: URL) {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("ScriptChatFolderTests-\(UUID().uuidString)", isDirectory: true)
        let package = base.appendingPathComponent("12-00-00-abcd1234.fdconv", isDirectory: true)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        try Data("{\"type\":\"session\",\"id\":\"abcd1234\"}\n".utf8).write(to: package.appendingPathComponent("conversation.jsonl"))
        let files = ConversationPackage.filesURL(package: package)
        return (base, package, files)
    }

    private static func run(
        _ script: String,
        sharedFolder: URL? = nil,
        conversationFolder: URL?,
        timeout: Int = 10,
        downloadTimeout: TimeInterval = 2,
    ) async throws -> ModelToolOutput {
        let tool = MTFlowDownScriptTool(
            sharedFolder: { sharedFolder },
            conversationFolder: { conversationFolder },
            conversationDownloadTimeout: downloadTimeout,
        )
        return try await tool.execute(ModelToolArguments(object: ["script": script, "timeout": timeout]), context: .headless)
    }

    // MARK: Listing & On-Demand `files/`

    @Test
    func `listFiles returns empty on nonexistent files folder and rejects invalid paths strictly`() throws {
        let fixture = try Self.makePackage()
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        #expect(!FileManager.default.fileExists(atPath: fixture.files.path))
        let api = ScriptChatFolderAPI(root: { fixture.files })

        for rootArg in [nil, "", ".", "./", NSNull()] as [Any?] {
            let args: [Any] = rootArg.map { [$0] } ?? []
            #expect(try api.listFiles(args).isEmpty)
        }
        #expect(F.message { try api.listFiles(["sub"]) } == "Nothing exists at sub in the conversation folder.")
        #expect(F.message { try api.readFile(["missing.txt"]) } == "Nothing exists at missing.txt in the conversation folder.")
        #expect(F.message { try api.readDocument(["missing.pdf"]) } == "Nothing exists at missing.pdf in the conversation folder.")
        #expect(F.message { try api.readImage(["missing.png"]) } == "Nothing exists at missing.png in the conversation folder.")

        // Path syntax is still strictly validated even before `files/` is created.
        for bad in ["/etc/passwd", "../conversation.jsonl", "..", "~", "~/notes", "a\u{0}b", "../\u{301}x"] {
            #expect(F.message { try api.listFiles([bad]) } == ScriptChatFolderAPI.relativePathMessage, "\(bad)")
            #expect(F.message { try api.readFile([bad]) } == ScriptChatFolderAPI.relativePathMessage, "\(bad)")
        }
        for hidden in [".hidden", ".DS_Store", "sub/.secret", ".foo.txt.icloud", "..."] {
            #expect(F.message { try api.listFiles([hidden]) } == ScriptChatFolderAPI.hiddenNameMessage, "\(hidden)")
            #expect(F.message { try api.readFile([hidden]) } == ScriptChatFolderAPI.hiddenNameMessage, "\(hidden)")
        }
        #expect(F.message { try api.listFiles([42]) } == "path must be a string, such as 'notes/a.txt'.")
        #expect(F.message { try api.readFile([""]) } == "path must name a file inside the conversation folder, such as 'notes/a.txt'.")
        #expect(F.message { try api.readFile(["missing.txt", ["start": 1]]) } == "readFile has no option \"start\". Use any of: startLine, lineCount.")
    }

    @Test
    func `listFiles lists nested folders, hides dot files, and shows iCloud placeholders under their real name`() throws {
        let fixture = try Self.makePackage()
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        try FileManager.default.createDirectory(at: fixture.files, withIntermediateDirectories: true)
        try F.write("one\ntwo\n", to: "b.txt", in: fixture.files)
        try F.write("nine", to: "A9.txt", in: fixture.files)
        try F.write("ten", to: "A10.txt", in: fixture.files)
        try F.write("hidden", to: ".secret", in: fixture.files)
        try F.write("hidden placeholder", to: "..hidden.icloud", in: fixture.files)
        try F.write("placeholder", to: ".remote.txt.icloud", in: fixture.files)
        try F.write("draft", to: "notes/old/draft.md", in: fixture.files)
        try F.write("placeholder", to: "notes/.cloud.pdf.icloud", in: fixture.files)
        let api = ScriptChatFolderAPI(root: { fixture.files })

        let top = try api.listFiles([])
        #expect(top.map { $0["name"] as? String } == ["A9.txt", "A10.txt", "b.txt", "notes", "remote.txt"])
        let bFile = try #require(top.first { $0["name"] as? String == "b.txt" })
        #expect(bFile["type"] as? String == "file" && bFile["size"] as? Int == 8 && bFile["path"] as? String == "b.txt" && bFile["modified"] is String)
        let notesFolder = try #require(top.first { $0["name"] as? String == "notes" })
        #expect(notesFolder["type"] as? String == "folder" && notesFolder["size"] == nil && notesFolder["path"] as? String == "notes")
        let remotePlaceholder = try #require(top.first { $0["name"] as? String == "remote.txt" })
        #expect(remotePlaceholder["type"] as? String == "file" && remotePlaceholder["path"] as? String == "remote.txt")

        let nested = try api.listFiles(["notes"])
        #expect(nested.map { $0["path"] as? String } == ["notes/cloud.pdf", "notes/old"])
        #expect(try api.listFiles(["notes/old/"]).map { $0["path"] as? String } == ["notes/old/draft.md"])
        #expect(F.message { try api.listFiles(["b.txt"]) } == "b.txt is a file, not a folder.")
    }

    // MARK: Reading Large Files, Encodings & Limits

    @Test
    func `readFile paginates a 30000-line file over 1M chars in a single script run to find a middle needle`() async throws {
        let fixture = try Self.makePackage()
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        try FileManager.default.createDirectory(at: fixture.files, withIntermediateDirectories: true)

        var lines: [String] = []
        lines.reserveCapacity(30_000)
        for index in 1 ... 30_000 {
            if index == 17_421 {
                lines.append("2026-12-27 INFO line \(index) NEEDLE_TOKEN_FD605 payload padding padding")
            } else {
                lines.append("2026-12-27 INFO line \(index) routine service event padding padding")
            }
        }
        let body = lines.joined(separator: "\n") + "\n"
        #expect(body.count > 1_000_000)
        try F.write(body, to: "huge.log", in: fixture.files)

        let script = """
        var start = 1, pages = 0, foundLine = -1, foundText = '', totalLines = 0;
        while (start) {
          var part = Chat.readFile('huge.log', {startLine: start});
          pages++;
          totalLines = part.totalLines;
          var rows = part.text.split('\\n');
          for (var i = 0; i < rows.length; i++) {
            if (rows[i].indexOf('NEEDLE_TOKEN_FD605') >= 0) {
              foundLine = part.startLine + i;
              foundText = rows[i];
            }
          }
          start = part.nextStartLine;
        }
        JSON.stringify({pages: pages, foundLine: foundLine, foundText: foundText, totalLines: totalLines})
        """
        let output = try await Self.run(script, conversationFolder: fixture.files, timeout: 30)
        let payload = try #require(JSONSerialization.jsonObject(with: Data(output.text.dropFirst("Result: ".count).utf8)) as? [String: Any])
        #expect((payload["pages"] as? Int ?? 0) > 10)
        #expect(payload["totalLines"] as? Int == 30_000)
        #expect(payload["foundLine"] as? Int == 17_421)
        #expect((payload["foundText"] as? String)?.contains("NEEDLE_TOKEN_FD605") == true)
    }

    @Test
    func `readFile handles UTF-8, BOM, UTF-16, 58KB budget, 32MB limit, and refuses binary or unknown encodings`() throws {
        let fixture = try Self.makePackage()
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        try FileManager.default.createDirectory(at: fixture.files, withIntermediateDirectories: true)
        try F.write("alpha\r\nbeta\r\ngamma\n", to: "win.txt", in: fixture.files)
        try F.write(Data([0xEF, 0xBB, 0xBF]) + Data("bom1\nbom2".utf8), to: "bom.txt", in: fixture.files)
        let utf16Bytes: [UInt8] = [0xFE, 0xFF] + "u16-a\nu16-b".utf16.flatMap { [UInt8($0 >> 8), UInt8($0 & 0xFF)] }
        try F.write(Data(utf16Bytes), to: "utf16.txt", in: fixture.files)
        try F.write("", to: "empty.txt", in: fixture.files)
        try F.write(String(repeating: "z", count: 100_000) + "\nnext\n", to: "wide.txt", in: fixture.files)
        try F.write(F.png(width: 8, height: 8), to: "photo.png", in: fixture.files)
        try F.write(Data([0xB5, 0xDA, 0xD2, 0xBB, 0x0A]), to: "gb.txt", in: fixture.files)
        try F.sparseFile("oversize.txt", size: ScriptFileAPI.maxTextBytes + 1, in: fixture.files)
        let pipe = fixture.files.appendingPathComponent("pipe.txt")
        try #require(mkfifo(pipe.path, 0o644) == 0)

        let api = ScriptChatFolderAPI(root: { fixture.files })
        let win = try api.readFile(["win.txt", ["startLine": 2, "lineCount": 1]])
        #expect(win["text"] as? String == "beta" && win["startLine"] as? Int == 2 && win["endLine"] as? Int == 2 && win["totalLines"] as? Int == 3 && win["nextStartLine"] as? Int == 3)
        #expect(try api.readFile(["bom.txt"])["text"] as? String == "bom1\nbom2")
        #expect(try api.readFile(["utf16.txt"])["text"] as? String == "u16-a\nu16-b")
        let empty = try api.readFile(["empty.txt"])
        #expect(empty["text"] as? String == "" && empty["totalLines"] as? Int == 0 && empty["nextStartLine"] is NSNull)

        let wide = try api.readFile(["wide.txt"])
        #expect((wide["text"] as? String)?.count == ScriptFileAPI.textBudget && wide["nextStartLine"] as? Int == 2)
        #expect(wide["note"] as? String == "Line 1 of wide.txt is too long to show whole, so only its start is included.")
        #expect(api.notes == ["Line 1 of wide.txt is too long to show whole, so only its start is included."])

        #expect(F.message { try api.readFile(["photo.png"]) } == "photo.png is not a plain text file. Read a PDF with Chat.readDocument and a picture with Chat.readImage.")
        #expect(F.message { try api.readFile(["gb.txt"]) } == "gb.txt is not UTF-8 or UTF-16 text, so it cannot be read as text.")
        #expect(F.message { try api.readFile(["oversize.txt"]) } == "oversize.txt is larger than 32 MB, too large to read as text.")
        #expect(F.message { try api.readFile(["pipe.txt"]) } == "pipe.txt is not a regular file.")
        #expect(F.message { try api.readFile(["win.txt", ["startLine": 4]]) } == "startLine 4 is past the end of win.txt, which has 3 lines.")
        #expect(F.message { try api.readFile(["win.txt", ["startLine": 0]]) } == "startLine must be a whole number of 1 or more.")
    }

    // MARK: Documents & Images

    @Test
    func `readDocument and readImage read PDFs, CSV, PNG, rotated JPEG and enforce format and size caps`() throws {
        let fixture = try Self.makePackage()
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        try FileManager.default.createDirectory(at: fixture.files, withIntermediateDirectories: true)

        let png = F.png(width: 300, height: 200, alpha: true)
        let jpeg = F.rotatedJPEG(width: 120, height: 80)
        try F.write(png, to: "img/chart.png", in: fixture.files)
        try F.write(jpeg, to: "img/sideways.jpg", in: fixture.files)
        try F.write(F.flatPNG(width: 10_001, height: 10_001), to: "img/huge-px.png", in: fixture.files)
        try F.sparseFile("img/huge-bytes.png", size: ScriptFileAPI.maxPictureBytes + 1, in: fixture.files)
        try F.write(F.textPDF(["Quarterly Summary", "Growth 42%"]), to: "docs/report.pdf", in: fixture.files)
        try F.write(F.scannedPDF(pages: 2), to: "docs/scan.pdf", in: fixture.files)
        try F.write("name,value\nalpha,1\n", to: "docs/table.csv", in: fixture.files)
        try F.write(Data([0x50, 0x4B, 0x03, 0x04, 0x14, 0x00]), to: "docs/word.docx", in: fixture.files)
        try F.write(Data("PK zip".utf8), to: "docs/archive.zip", in: fixture.files)

        let api = ScriptChatFolderAPI(root: { fixture.files })
        #expect(try api.readImage(["img/chart.png"]) as NSDictionary == ["path": "img/chart.png", "width": 300, "height": 200])
        #expect(try api.readImage(["img/sideways.jpg"]) as NSDictionary == ["path": "img/sideways.jpg", "width": 80, "height": 120])
        #expect(api.images.map(\.name) == ["chart.png", "sideways.jpg"])
        #expect(api.images.map(\.data) == [png, jpeg])

        #expect(F.message { try api.readImage(["img/huge-px.png"]) } == "img/huge-px.png is 10001 by 10001 pixels, too large to attach as a picture.")
        #expect(F.message { try api.readImage(["img/huge-bytes.png"]) } == "img/huge-bytes.png is larger than 32 MB, too large to attach as a picture.")

        let textPDF = try api.readDocument(["docs/report.pdf"])
        #expect((textPDF["text"] as? String)?.contains("Quarterly Summary") == true && textPDF["pages"] as? Int == 1)
        #expect(try api.readDocument(["docs/table.csv"])["text"] as? String == "name,value\nalpha,1")
        #expect(F.message { try api.readDocument(["docs/word.docx"]) } == ScriptFileAPI.unsupportedFormatMessage)
        #expect(F.message { try api.readDocument(["docs/archive.zip"]) } == ScriptFileAPI.unsupportedFormatMessage)
        #expect(F.message { try api.readDocument(["img/chart.png"]) } == "img/chart.png is a picture. Read it with Chat.readImage.")

        let scan = try api.readDocument(["docs/scan.pdf"])
        #expect(scan["pages"] as? Int == 2 && scan["attachedPages"] as? [Int] == [1, 2])
        #expect(api.images.count == 4 && api.images.suffix(2).map(\.name) == ["scan.pdf page 1.png", "scan.pdf page 2.png"])
    }

    // MARK: Shared 10-Image Cap Across FlowDown.* and Chat.*

    @Test
    func `FlowDown and Chat share one 10-picture limit and preserve call order and note deduplication`() async throws {
        let sharedRoot = try F.makeRoot()
        defer { F.remove(sharedRoot) }
        let fixture = try Self.makePackage()
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        try FileManager.default.createDirectory(at: fixture.files, withIntermediateDirectories: true)

        let sharedPNG = F.png(width: 24, height: 24)
        let chatPNG = F.png(width: 36, height: 20)
        try F.write(sharedPNG, to: "shared.png", in: sharedRoot)
        try F.write(chatPNG, to: "chat.png", in: fixture.files)
        try F.write(F.scannedPDF(pages: 5), to: "scan.pdf", in: fixture.files)

        let script = """
        var log = [];
        for (var i = 0; i < 4; i++) { FlowDown.readImage('shared.png'); log.push('s'); }
        for (var j = 0; j < 4; j++) { Chat.readImage('chat.png'); log.push('c'); }
        var pdf = Chat.readDocument('scan.pdf');
        log.push('pdf:' + pdf.attachedPages.join(','));
        try { FlowDown.readImage('shared.png'); log.push('extra-shared'); } catch (e) { log.push('err-s:' + e.message); }
        try { Chat.readImage('chat.png'); log.push('extra-chat'); } catch (e) { log.push('err-c:' + e.message); }
        try { Chat.readImage('chat.png'); log.push('extra-chat-2'); } catch (e) { log.push('err-c2:' + e.message); }
        log.join('|')
        """
        let output = try await Self.run(script, sharedFolder: sharedRoot, conversationFolder: fixture.files)
        #expect(output.images.count == 10)
        #expect(output.images.prefix(4).allSatisfy { $0.name == "shared.png" && $0.data == sharedPNG })
        #expect(output.images[4 ..< 8].allSatisfy { $0.name == "chat.png" && $0.data == chatPNG })
        #expect(output.images.suffix(2).map(\.name) == ["scan.pdf page 1.png", "scan.pdf page 2.png"])

        let expectedResult = [
            "s", "s", "s", "s", "c", "c", "c", "c", "pdf:1,2",
            "err-s:\(ScriptFileAPI.pictureLimitMessage)",
            "err-c:\(ScriptFileAPI.pictureLimitMessage)",
            "err-c2:\(ScriptFileAPI.pictureLimitMessage)",
        ].joined(separator: "|")
        let expectedNotes = [
            "scan.pdf has no text, so pages 1 to 2 of 5 are attached to this tool result as pictures. At most 10 pictures are attached per run; to see page 3 onward, call readDocument with startPage 3 in another run.",
            "shared.png was not attached. \(ScriptFileAPI.pictureLimitMessage)",
            "chat.png was not attached. \(ScriptFileAPI.pictureLimitMessage)",
        ].joined(separator: "\n")
        #expect(output.text == "Notes:\n\(expectedNotes)\n\nResult: \(expectedResult)")
    }

    // MARK: Sandboxing & Read-Only Enforcement

    @Test
    func `path traversal, combining marks, escaping symlinks, and dangling symlinks are refused`() throws {
        let fixture = try Self.makePackage()
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        try FileManager.default.createDirectory(at: fixture.files, withIntermediateDirectories: true)
        let outside = fixture.base.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("secret".utf8).write(to: outside.appendingPathComponent("secret.txt"))
        try F.write("inside", to: "notes/a.txt", in: fixture.files)
        try FileManager.default.createSymbolicLink(at: fixture.files.appendingPathComponent("away"), withDestinationURL: outside)
        try FileManager.default.createSymbolicLink(at: fixture.files.appendingPathComponent("escape-jsonl"), withDestinationURL: fixture.package.appendingPathComponent("conversation.jsonl"))
        try FileManager.default.createSymbolicLink(at: fixture.files.appendingPathComponent("to-notes"), withDestinationURL: fixture.files.appendingPathComponent("notes"))
        try FileManager.default.createSymbolicLink(at: fixture.files.appendingPathComponent("dangling"), withDestinationURL: outside.appendingPathComponent("nope"))

        let api = ScriptChatFolderAPI(root: { fixture.files })
        for mark in ["\u{301}", "\u{200D}", "\u{600}"] {
            for bad in ["../\(mark)x", "notes/../../\(mark)x", "/etc/hosts", "~/secret"] {
                #expect(F.message { try api.readFile([bad]) } == ScriptChatFolderAPI.relativePathMessage, "\(bad)")
                #expect(F.message { try api.listFiles([bad]) } == ScriptChatFolderAPI.relativePathMessage, "\(bad)")
            }
        }
        for escaped in ["away", "away/secret.txt", "escape-jsonl"] {
            #expect(F.message { try api.readFile([escaped]) } == ScriptChatFolderAPI.outsideMessage, "\(escaped)")
            #expect(F.message { try api.readDocument([escaped]) } == ScriptChatFolderAPI.outsideMessage, "\(escaped)")
            #expect(F.message { try api.readImage([escaped]) } == ScriptChatFolderAPI.outsideMessage, "\(escaped)")
        }
        #expect(F.message { try api.listFiles(["away"]) } == ScriptChatFolderAPI.outsideMessage)
        #expect(F.message { try api.readFile(["dangling"]) } == "dangling is a link that leads nowhere.")

        // An internal symlink stays allowed, and external/dangling links appear as type "link" without leaking targets.
        #expect(try api.readFile(["to-notes/a.txt"])["text"] as? String == "inside")
        let types = Dictionary(uniqueKeysWithValues: try api.listFiles([]).map { ($0["name"] as? String ?? "", $0["type"] as? String ?? "") })
        #expect(types == ["away": "link", "dangling": "link", "escape-jsonl": "link", "notes": "folder", "to-notes": "folder"])
    }

    @Test
    func `Chat exposes only read-only conversation folder functions alongside addFile and stays frozen`() async throws {
        let fixture = try Self.makePackage()
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        try FileManager.default.createDirectory(at: fixture.files, withIntermediateDirectories: true)
        try F.write("hello", to: "a.txt", in: fixture.files)

        let script = """
        Chat.addFile('card.txt', 'for user');
        JSON.stringify({
          keys: Object.keys(Chat).sort(),
          frozen: Object.isFrozen(Chat),
          read: Chat.readFile('a.txt').text,
          noWrite: typeof Chat.writeText === 'undefined' && typeof Chat.deleteItem === 'undefined' && typeof Chat.moveItem === 'undefined' && typeof Chat.createFolder === 'undefined'
        })
        """
        let output = try await Self.run(script, sharedFolder: nil, conversationFolder: fixture.files)
        #expect(output.files == [ModelToolOutput.TextFile(name: "card.txt", text: "for user")])
        #expect(!F.exists("card.txt", in: fixture.files))
        let resultLine = try #require(output.text.components(separatedBy: "\n").last { $0.hasPrefix("Result: ") })
        let payload = try #require(JSONSerialization.jsonObject(with: Data(resultLine.dropFirst("Result: ".count).utf8)) as? [String: Any])
        #expect(payload["keys"] as? [String] == ["addFile", "listFiles", "readDocument", "readFile", "readImage"])
        #expect(payload["frozen"] as? Bool == true)
        #expect(payload["read"] as? String == "hello")
        #expect(payload["noWrite"] as? Bool == true)

        // Without an open conversation, Chat folder calls throw noFolderMessage while Chat.addFile still works.
        let headless = try await Self.run("""
        Chat.addFile('ok.txt', 'still works');
        JSON.stringify(['listFiles', 'readFile', 'readDocument', 'readImage'].map(function (n) {
          try { Chat[n]('a.txt'); return 'no error'; } catch (e) { return e.message; }
        }))
        """, sharedFolder: nil, conversationFolder: nil)
        #expect(headless.files == [ModelToolOutput.TextFile(name: "ok.txt", text: "still works")])
        let headlessLine = try #require(headless.text.components(separatedBy: "\n").last { $0.hasPrefix("Result: ") })
        let messages = try #require(JSONSerialization.jsonObject(with: Data(headlessLine.dropFirst("Result: ".count).utf8)) as? [String])
        #expect(messages == Array(repeating: ScriptChatFolderAPI.noFolderMessage, count: 4))
    }

    // MARK: iCloud Bounded Download

    @Test
    func `iCloud placeholder materializes mid-wait via registered DataArea and times out cleanly when stuck`() async throws {
        let areaRoot = FileManager.default.temporaryDirectory.appendingPathComponent("ScriptChatICloud-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: areaRoot) }
        let package = areaRoot.appendingPathComponent("Conversations/2026-12/2026-12-27/12-00-00-abcd1234.fdconv", isDirectory: true)
        let files = ConversationPackage.filesURL(package: package)
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)

        let readyPlaceholder = files.appendingPathComponent(".incoming.txt.icloud")
        let stuckPlaceholder = files.appendingPathComponent(".stuck.txt.icloud")
        let escapedPlaceholder = files.appendingPathComponent(".sneaky.txt.icloud")
        try Data("placeholder".utf8).write(to: readyPlaceholder)
        try Data("placeholder".utf8).write(to: stuckPlaceholder)
        try Data("placeholder".utf8).write(to: escapedPlaceholder)

        let outside = areaRoot.appendingPathComponent("outside.txt")
        try Data("secret".utf8).write(to: outside)

        let requested = DownloadLog()
        let area = ICloudDataArea(rootURL: areaRoot, identity: "icloud-test-\(UUID().uuidString)") { url in
            requested.record(url)
            if url.lastPathComponent == "incoming.txt" {
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.12) {
                    try? FileManager.default.removeItem(at: readyPlaceholder)
                    try? Data("arrived from iCloud\nsecond line".utf8).write(to: files.appendingPathComponent("incoming.txt"))
                }
            } else if url.lastPathComponent == "sneaky.txt" {
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.08) {
                    try? FileManager.default.removeItem(at: escapedPlaceholder)
                    try? FileManager.default.createSymbolicLink(at: files.appendingPathComponent("sneaky.txt"), withDestinationURL: outside)
                }
            }
        }
        DataAreaRegistry.register(area)
        defer { DataAreaRegistry.unregister(area) }

        // Listing sees placeholders under real names without triggering download.
        let listed = try await Self.run("JSON.stringify(Chat.listFiles().map(function (x) { return x.name; }))", conversationFolder: files, downloadTimeout: 0.4)
        #expect(listed.text == #"Result: ["incoming.txt","sneaky.txt","stuck.txt"]"#)
        #expect(requested.urls.isEmpty)

        // Materializing mid-wait succeeds and reads the downloaded content.
        let downloaded = try await Self.run("Chat.readFile('incoming.txt').text", conversationFolder: files, downloadTimeout: 2)
        #expect(downloaded.text == "Result: arrived from iCloud\nsecond line")
        #expect(requested.urls.contains { $0.lastPathComponent == "incoming.txt" })

        // Unmaterialized placeholder hits bounded timeout with a clean fixed-English error (no script word, no CJK, no path).
        let timedOut = try await Self.run("try { Chat.readFile('stuck.txt'); 'ok' } catch (e) { e.message }", conversationFolder: files, downloadTimeout: 0.25)
        let timeoutMessage = String(timedOut.text.dropFirst("Result: ".count))
        #expect(timeoutMessage == "stuck.txt is still downloading from iCloud. Try again shortly.")
        #expect(!F.scriptWords.contains { timeoutMessage.localizedCaseInsensitiveContains($0) })
        #expect(!F.containsCJK(timeoutMessage))
        #expect(!timeoutMessage.contains(areaRoot.path) && !timeoutMessage.contains("/var/") && !timeoutMessage.contains("/tmp/"))

        // A placeholder that materializes into an escaping symlink is still blocked after download.
        let escaped = try await Self.run("try { Chat.readFile('sneaky.txt'); 'ok' } catch (e) { e.message }", conversationFolder: files, downloadTimeout: 2)
        #expect(escaped.text == "Result: \(ScriptChatFolderAPI.outsideMessage)")

        // Cancellation during iCloud download wait stops cleanly without waiting the full downloadTimeout.
        let tool = MTFlowDownScriptTool(sharedFolder: { nil }, conversationFolder: { files }, conversationDownloadTimeout: 10)
        let clock = ContinuousClock()
        let started = clock.now
        let task = Task {
            try await tool.execute(ModelToolArguments(object: ["script": "Chat.readFile('stuck.txt')", "timeout": 30]), context: .headless)
        }
        try await Task.sleep(for: .milliseconds(250))
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("expected cancellation")
        } catch is CancellationError {
            #expect(clock.now - started < .seconds(3))
        }
    }

    // MARK: Live ConversationSession Integration

    @Test
    @MainActor
    func `MTFlowDownScriptTool resolves the open conversation folder from context session automatically`() async throws {
        try await ConvTest.withSession(title: "ChatFolderLive-\(UUID().uuidString)") { current, session in
            await FlowDownTestContext.flushConversation(current.id)
            let engine = try #require(session.engine)
            let files = ConversationPackage.filesURL(package: engine.store.packageURL)
            let tool = MTFlowDownScriptTool(sharedFolder: { nil })
            let context = ModelToolContext(session: session, row: nil)

            // Before files/ exists, Chat.listFiles() returns [].
            let before = try await tool.execute(ModelToolArguments(object: ["script": "JSON.stringify(Chat.listFiles())"]), context: context)
            #expect(before.text == "Result: []")

            // Once a file is stored in the conversation package's files/, Chat.listFiles and Chat.readFile read it directly.
            let storedName = try await engine.store.storeConversationFileWaitingForFile(data: Data("live line 1\nlive line 2\n".utf8), preferredName: "notes.txt")
            #expect(FileManager.default.fileExists(atPath: files.appendingPathComponent(storedName).path))
            let after = try await tool.execute(
                ModelToolArguments(object: ["script": "JSON.stringify({list: Chat.listFiles().map(function (i) { return i.name; }), text: Chat.readFile('\(storedName)').text})"]),
                context: context,
            )
            let payload = try #require(JSONSerialization.jsonObject(with: Data(after.text.dropFirst("Result: ".count).utf8)) as? [String: Any])
            #expect(payload["list"] as? [String] == [storedName])
            #expect(payload["text"] as? String == "live line 1\nlive line 2")
        }
    }

    // MARK: Description & Fixed-English Error Hygiene

    @Test
    func `toolDescription documents Chat folder functions identically across devices and its log-scan example works`() async throws {
        let fixture = try Self.makePackage()
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        try FileManager.default.createDirectory(at: fixture.files, withIntermediateDirectories: true)

        let description = MTFlowDownScriptTool().toolDescription
        #expect(description == MTFlowDownScriptTool(sharedFolder: { nil }).toolDescription)
        #expect(description == MTFlowDownScriptTool(sharedFolder: { fixture.files }, conversationFolder: { fixture.files }).toolDescription)
        #expect(description.components(separatedBy: "shared folder").count == 5)
        #expect(!description.contains("\u{00B7}") && !description.contains("\u{2022}"))
        #expect(!F.containsCJK(description.replacingOccurrences(of: "\u{6D6E}\u{671B}", with: "")))
        for signature in [
            "Chat.listFiles(path)",
            "Chat.readFile(path, {startLine, lineCount})",
            "Chat.readDocument(path, {startLine, lineCount, startPage})",
            "Chat.readImage(path)",
        ] {
            #expect(description.contains("- \(signature) "), "\(signature)")
        }
        #expect(description.contains("while (nextStartLine)"))
        #expect(description.contains("truncated large text attachments"))

        // Run the log-scanning example directly from toolDescription against a multi-page server.log.
        let marker = "Example, scanning a large log file in one run:\n"
        let exampleRange = try #require(description.range(of: marker))
        let tail = description[exampleRange.upperBound...]
        let endRange = try #require(tail.range(of: "\n\n"))
        let exampleScript = String(tail[..<endRange.lowerBound])

        let logLines = (1 ... 2500).map { index in
            index == 1500 ? "2026-12-27 ERROR failed to sync batch 1500" : "2026-12-27 INFO steady heartbeat payload padding \(index)"
        }
        try F.write(logLines.joined(separator: "\n") + "\n", to: "server.log", in: fixture.files)
        let runResult = try await Self.run(exampleScript, conversationFolder: fixture.files)
        #expect(runResult.text == #"Result: ["1500: 2026-12-27 ERROR failed to sync batch 1500"]"#)

        // All Chat folder error messages stay fixed English, never say "script", and never leak paths or CJK.
        let errors = [
            ScriptChatFolderAPI.noFolderMessage,
            ScriptChatFolderAPI.relativePathMessage,
            ScriptChatFolderAPI.outsideMessage,
            ScriptChatFolderAPI.hiddenNameMessage,
            ScriptChatFolderAPI.downloadingMessage(for: "server.log"),
            ScriptChatFolderAPI.downloadingMessage(for: ""),
        ]
        for message in errors {
            #expect(!F.scriptWords.contains { message.localizedCaseInsensitiveContains($0) }, "\(message)")
            #expect(!F.containsCJK(message), "\(message)")
            #expect(!message.contains("/var/") && !message.contains("/Users/") && !message.contains(fixture.base.path), "\(message)")
        }
    }

    @Test
    func `root symlink is refused, hidden symlink targets are blocked, and standalone CR line endings split accurately`() throws {
        let fixture = try Self.makePackage()
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        try FileManager.default.createDirectory(at: fixture.files, withIntermediateDirectories: true)

        // 1. Internal symlink pointing to a hidden dot-file inside files/ must be blocked on read and listed as "link".
        try F.write("top-secret", to: ".secret.txt", in: fixture.files)
        try F.write("nested-secret", to: ".hidden-dir/doc.txt", in: fixture.files)
        try FileManager.default.createSymbolicLink(
            at: fixture.files.appendingPathComponent("alias.txt"),
            withDestinationURL: fixture.files.appendingPathComponent(".secret.txt"),
        )
        try FileManager.default.createSymbolicLink(
            at: fixture.files.appendingPathComponent("dir-alias"),
            withDestinationURL: fixture.files.appendingPathComponent(".hidden-dir"),
        )
        // 2. Standalone CR line breaks split into 3 logical lines matching LargeTextAttachmentProcessor.
        try F.write("first\rsecond\rthird\r", to: "legacy-cr.txt", in: fixture.files)

        let api = ScriptChatFolderAPI(root: { fixture.files })
        let listed = try api.listFiles([])
        let aliasEntry = try #require(listed.first { $0["name"] as? String == "alias.txt" })
        let dirAliasEntry = try #require(listed.first { $0["name"] as? String == "dir-alias" })
        #expect(aliasEntry["type"] as? String == "link")
        #expect(dirAliasEntry["type"] as? String == "link")
        #expect(F.message { try api.readFile(["alias.txt"]) } == ScriptChatFolderAPI.hiddenNameMessage)
        #expect(F.message { try api.readFile(["dir-alias/doc.txt"]) } == ScriptChatFolderAPI.hiddenNameMessage)
        #expect(F.message { try api.listFiles(["dir-alias"]) } == ScriptChatFolderAPI.hiddenNameMessage)

        let crPage = try api.readFile(["legacy-cr.txt", ["startLine": 2, "lineCount": 1]])
        #expect(crPage["text"] as? String == "second")
        #expect(crPage["totalLines"] as? Int == 3)
        #expect(crPage["nextStartLine"] as? Int == 3)

        // 3. Root `files/` itself being a symlink must be refused as escaping the conversation folder.
        let outsideDir = fixture.base.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        try F.write("leaked", to: "secret.txt", in: outsideDir)
        let symlinkPkg = fixture.base.appendingPathComponent("12-00-01-deadbeef.fdconv", isDirectory: true)
        try FileManager.default.createDirectory(at: symlinkPkg, withIntermediateDirectories: true)
        let symlinkFiles = ConversationPackage.filesURL(package: symlinkPkg)
        try FileManager.default.createSymbolicLink(at: symlinkFiles, withDestinationURL: outsideDir)

        let symlinkAPI = ScriptChatFolderAPI(root: { symlinkFiles })
        #expect(F.message { try symlinkAPI.listFiles([]) } == ScriptChatFolderAPI.outsideMessage)
        #expect(F.message { try symlinkAPI.readFile(["secret.txt"]) } == ScriptChatFolderAPI.outsideMessage)
    }
}

private final class DownloadLog: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [URL] = []
    var urls: [URL] { lock.withLock { recorded } }
    func record(_ url: URL) { lock.withLock { recorded.append(url) } }
}
