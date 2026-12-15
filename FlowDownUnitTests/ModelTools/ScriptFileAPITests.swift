@testable import FlowDown
import Foundation
import ImageIO
import PDFKit
import ScriptRuntime
import Testing
import UIKit
import UniformTypeIdentifiers
#if !targetEnvironment(macCatalyst)
    import FileProvider
#endif

/// Files and folders the file function tests work in: a fresh shared folder inside a temporary directory, so a sibling of
/// it is outside the folder.
enum ScriptFileFixtures {
    static func makeRoot() throws -> URL {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("ScriptFileTests-\(UUID().uuidString)", isDirectory: true)
        let root = base.appendingPathComponent("FlowDown", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    static func remove(_ root: URL) {
        try? FileManager.default.removeItem(at: root.deletingLastPathComponent())
    }

    static func write(_ text: String, to path: String, in root: URL) throws {
        try write(Data(text.utf8), to: path, in: root)
    }

    static func write(_ data: Data, to path: String, in root: URL) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }

    static func read(_ path: String, in root: URL) -> String? {
        (try? Data(contentsOf: root.appendingPathComponent(path))).flatMap { String(data: $0, encoding: .utf8) }
    }

    static func exists(_ path: String, in root: URL) -> Bool {
        FileManager.default.fileExists(atPath: root.appendingPathComponent(path).path)
    }

    /// A one-page US Letter PDF with real text on it.
    static func textPDF(_ lines: [String]) -> Data {
        UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 612, height: 792)).pdfData { context in
            context.beginPage()
            for (index, line) in lines.enumerated() {
                (line as NSString).draw(at: CGPoint(x: 72, y: 72 + CGFloat(index) * 24), withAttributes: [.font: UIFont.systemFont(ofSize: 14)])
            }
        }
    }

    /// US Letter pages with shapes and no text, as a scanner writes them; `rotation` turns every page.
    static func scannedPDF(pages: Int, rotation: Int = 0) -> Data {
        let data = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 612, height: 792)).pdfData { context in
            for index in 0 ..< pages {
                context.beginPage()
                UIColor(hue: CGFloat(index) / CGFloat(max(pages, 1)), saturation: 0.7, brightness: 0.8, alpha: 1).setFill()
                context.fill(CGRect(x: 72, y: 72, width: 300, height: 120))
                UIColor.black.setFill()
                context.fill(CGRect(x: 72, y: 300, width: 468, height: 4))
            }
        }
        guard rotation != 0, let document = PDFDocument(data: data) else { return data }
        for index in 0 ..< document.pageCount { document.page(at: index)?.rotation = rotation }
        return document.dataRepresentation() ?? data
    }

    /// A picture of `size` pixels; with `alpha` its corner is transparent, so it stays a PNG when stored.
    static func png(width: Int, height: Int, alpha: Bool = false) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = !alpha
        return UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: alpha ? 10 : 0, y: 0, width: width - (alpha ? 10 : 0), height: height))
            UIColor.systemOrange.setFill()
            context.fill(CGRect(x: width / 4, y: height / 4, width: width / 2, height: height / 2))
        }.pngData() ?? Data()
    }

    /// A JPEG stored sideways with an orientation that turns it upright, as cameras write them.
    static func rotatedJPEG(width: Int, height: Int) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { context in
            UIColor.systemIndigo.setFill()
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
        let output = NSMutableData()
        guard let cgImage = image.cgImage, let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else { return Data() }
        CGImageDestinationAddImage(destination, cgImage, [kCGImagePropertyOrientation: 6] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? output as Data : Data()
    }

    /// A small PNG whose header claims `width` by `height` pixels; its pixel data is that of a far smaller picture.
    static func pngClaiming(width: UInt32, height: UInt32) -> Data {
        var bytes = [UInt8](png(width: 8, height: 8))
        func put(_ value: UInt32, at offset: Int) {
            for index in 0 ..< 4 {
                bytes[offset + index] = UInt8(truncatingIfNeeded: value >> (24 - 8 * UInt32(index)))
            }
        }
        // The header chunk: its type at 12, width at 16 and height at 20, and the checksum of type and data at 29.
        put(width, at: 16)
        put(height, at: 20)
        let checksum = bytes[12 ..< 29].withUnsafeBufferPointer { ScriptFileAPI.crc32($0) }
        put(checksum, at: 29)
        return Data(bytes)
    }

    /// A grey PNG of `width` by `height` black pixels whose data is really compressed, as a flat picture from an editor
    /// is: one literal zero, then runs of 258 zeros at distance 1, in one block with the fixed codes.
    static func flatPNG(width: Int, height: Int) -> Data {
        // Every row starts with its filter byte, 0 here too.
        let total = height * (width + 1)
        var stream: [UInt8] = [0x78, 0x01]
        var buffer: UInt32 = 0
        var count = 0
        // Bits go in from the lowest; the codes below are already reversed, as codes are read from their highest bit.
        func bits(_ value: UInt32, _ length: Int) {
            buffer |= value << UInt32(count)
            count += length
            while count >= 8 {
                stream.append(UInt8(truncatingIfNeeded: buffer))
                buffer >>= 8
                count -= 8
            }
        }
        bits(0b011, 3) // the last block, with fixed codes
        bits(0x0C, 8) // literal 0
        var left = total - 1
        while left >= 258 {
            bits(0xA3, 13) // length 258, then distance 1
            left -= 258
        }
        for _ in 0 ..< left {
            bits(0x0C, 8)
        }
        bits(0, 7) // end of block
        if count > 0 { stream.append(UInt8(truncatingIfNeeded: buffer)) }
        stream += bigEndian(UInt32(total % 65521) << 16 | 1)
        return pngFile(width: width, height: height, colorType: 0, data: stream)
    }

    static func pngFile(width: Int, height: Int, colorType: UInt8, data: [UInt8]) -> Data {
        func chunk(_ type: String, _ body: [UInt8]) -> [UInt8] {
            let typed = Array(type.utf8) + body
            return bigEndian(UInt32(body.count)) + typed + bigEndian(typed.withUnsafeBufferPointer { ScriptFileAPI.crc32($0) })
        }
        let header = bigEndian(UInt32(width)) + bigEndian(UInt32(height)) + [8, colorType, 0, 0, 0]
        return Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] + chunk("IHDR", header) + chunk("IDAT", data) + chunk("IEND", []))
    }

    static func bigEndian(_ value: UInt32) -> [UInt8] {
        [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: value >> UInt32($0)) }
    }

    static func pixelSize(of data: Data) -> CGSize? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue
        else { return nil }
        return CGSize(width: width, height: height)
    }

    /// US Letter pages, each with its line of text, or with only a shape where the line is nil, as a scanned page.
    static func mixedPDF(_ pages: [String?]) -> Data {
        UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 612, height: 792)).pdfData { context in
            for page in pages {
                context.beginPage()
                if let page {
                    (page as NSString).draw(at: CGPoint(x: 72, y: 72), withAttributes: [.font: UIFont.systemFont(ofSize: 14)])
                } else {
                    UIColor.systemGreen.setFill()
                    context.fill(CGRect(x: 72, y: 72, width: 300, height: 120))
                }
            }
        }
    }

    /// A file of `size` bytes that takes no room on disk, all zeros but its last byte, written without holding it in memory.
    static func sparseFile(_ path: String, size: Int, in root: URL) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        try handle.seek(toOffset: UInt64(size - 1))
        try handle.write(contentsOf: Data("x".utf8))
        try handle.close()
    }

    static func isLink(_ path: String, in root: URL) -> Bool {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: root.appendingPathComponent(path).path)) != nil
    }

    /// What a call threw, or "no error".
    static func message(_ body: () throws -> Any) -> String {
        do {
            _ = try body()
            return "no error"
        } catch {
            return error.localizedDescription
        }
    }

    static func run(_ script: String, root: URL?) async throws -> ModelToolOutput {
        try await MTFlowDownScriptTool(sharedFolder: { root }).execute(ModelToolArguments(object: ["script": script]), context: .headless)
    }

    /// "Script" in the languages the app ships; none of them may reach the user.
    static let scriptWords = ["script", "脚本", "腳本", "skript", "スクリプト", "스크립트", "guion", "guión"]

    static func containsCJK(_ text: String) -> Bool {
        text.unicodeScalars.contains { (0x3000 ... 0x9FFF).contains($0.value) || (0xAC00 ... 0xD7AF).contains($0.value) || (0xFF00 ... 0xFFEF).contains($0.value) }
    }
}

@Suite(.serialized)
struct ScriptFileAPITests {
    private typealias F = ScriptFileFixtures

    // MARK: Listing, writing, creating, moving, deleting

    @Test
    func `listFolder lists visible files and folders of the shared folder and of a folder inside it`() throws {
        let root = try F.makeRoot()
        defer { F.remove(root) }
        try F.write("one\ntwo\n", to: "b.txt", in: root)
        try F.write("hello", to: "A10.txt", in: root)
        try F.write("hello", to: "A9.txt", in: root)
        try F.write("hidden", to: ".secret", in: root)
        try F.write("draft", to: "notes/old/draft.md", in: root)
        let api = ScriptFileAPI(root: { root })

        let listing = try api.listFolder([])
        #expect(listing.map { $0["name"] as? String } == ["A9.txt", "A10.txt", "b.txt", "notes"])
        let file = try #require(listing.first { $0["name"] as? String == "b.txt" })
        #expect(file["type"] as? String == "file" && file["size"] as? Int == 8 && file["path"] as? String == "b.txt" && file["modified"] is String)
        let folder = try #require(listing.last)
        #expect(folder["type"] as? String == "folder" && folder["size"] == nil && folder["path"] as? String == "notes")
        for root in ["", ".", "./", NSNull()] as [Any] {
            #expect(try api.listFolder([root]).count == 4, "\(root)")
        }
        #expect(try api.listFolder(["notes"]).map { $0["path"] as? String } == ["notes/old"])
        #expect(try api.listFolder(["notes/old/"]).map { $0["path"] as? String } == ["notes/old/draft.md"])
        #expect(try api.listFolder(["./notes//old"]).map { $0["path"] as? String } == ["notes/old/draft.md"])
        #expect(F.message { try api.listFolder(["missing"]) } == "Nothing exists at missing in the shared folder.")
        #expect(F.message { try api.listFolder(["b.txt"]) } == "b.txt is a file, not a folder.")
        #expect(F.message { try api.listFolder([42]) } == "path must be a string, such as 'notes/a.txt'.")
    }

    @Test
    func `writeText creates and overwrites text files and the folders above them, and createFolder makes folders`() throws {
        let root = try F.makeRoot()
        defer { F.remove(root) }
        let api = ScriptFileAPI(root: { root })

        let created = try api.writeText(["drafts/2026/plan.md", "# Plan\n\n- One\n"])
        #expect(created["path"] as? String == "drafts/2026/plan.md" && created["created"] as? Bool == true && created["size"] as? Int == 14)
        #expect(F.read("drafts/2026/plan.md", in: root) == "# Plan\n\n- One\n")
        let overwritten = try api.writeText(["drafts/2026/plan.md", "Changed, 改了"])
        #expect(overwritten["created"] as? Bool == false && overwritten["size"] as? Int == Data("Changed, 改了".utf8).count)
        #expect(F.read("drafts/2026/plan.md", in: root) == "Changed, 改了")
        #expect(try api.writeText(["empty.txt", ""])["size"] as? Int == 0 && F.read("empty.txt", in: root) == "")

        #expect(F.message { try api.writeText(["drafts", "x"]) } == "drafts is a folder, not a file.")
        #expect(F.message { try api.writeText(["empty.txt/inner.txt", "x"]) } == "empty.txt is a file, not a folder.")
        #expect(F.message { try api.writeText(["a.txt"]) } == "writeText needs the text to write as a string, such as writeText('notes/a.txt', 'Hello').")
        #expect(F.message { try api.writeText(["a.txt", 5]) } == "writeText needs the text to write as a string, such as writeText('notes/a.txt', 'Hello').")
        #expect(F.message { try api.writeText(["", "x"]) } == "path must name a file inside the shared folder, such as 'notes/a.txt'.")
        #expect(!F.exists("a.txt", in: root))

        #expect(try api.createFolder(["projects/alpha/beta"])["created"] as? Bool == true)
        #expect(try api.createFolder(["projects/alpha"])["created"] as? Bool == false)
        #expect(try api.createFolder([""])["created"] as? Bool == false)
        #expect(F.message { try api.createFolder(["empty.txt"]) } == "empty.txt is a file, not a folder.")
        var isDirectory: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("projects/alpha/beta").path, isDirectory: &isDirectory) && isDirectory.boolValue)
        // The shared folder gained drafts, empty.txt and projects; drafts/2026 gained plan.md. Folders created whole
        // are new to Files, and nothing changed for the failed calls.
        #expect(api.changedFolders == ["", "drafts/2026"])
        #expect(try api.createFolder(["projects/alpha/gamma"])["created"] as? Bool == true && api.changedFolders == ["", "drafts/2026", "projects/alpha"])
    }

    @Test
    func `moveItem moves and renames, and deleteItem deletes files and whole folders`() throws {
        let root = try F.makeRoot()
        defer { F.remove(root) }
        try F.write("a", to: "a.txt", in: root)
        try F.write("b", to: "b.txt", in: root)
        try F.write("c", to: "box/inner/c.txt", in: root)
        let api = ScriptFileAPI(root: { root })

        #expect(try api.moveItem(["a.txt", "renamed.txt"]) as NSDictionary == ["path": "a.txt", "newPath": "renamed.txt"])
        #expect(F.read("renamed.txt", in: root) == "a" && !F.exists("a.txt", in: root))
        #expect(try api.moveItem(["renamed.txt", "archive/2026/renamed.txt"])["newPath"] as? String == "archive/2026/renamed.txt")
        #expect(F.read("archive/2026/renamed.txt", in: root) == "a")
        #expect(try api.moveItem(["b.txt", "B.txt"])["newPath"] as? String == "B.txt")
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).contains("B.txt"))
        #expect(F.message { try api.moveItem(["B.txt", "archive/2026/renamed.txt"]) } == "Something already exists at archive/2026/renamed.txt.")
        #expect(F.message { try api.moveItem(["box", "box/inner/box"]) } == "A folder cannot be moved into itself.")
        #expect(F.message { try api.moveItem(["missing.txt", "x.txt"]) } == "Nothing exists at missing.txt in the shared folder.")
        #expect(F.message { try api.moveItem(["", "x"]) } == ScriptFileAPI.rootChangeMessage)
        #expect(F.message { try api.moveItem(["B.txt", ""]) } == "newPath must name the new file or folder, such as notes/b.txt.")
        #expect(F.message { try api.moveItem(["B.txt"]) } == "newPath must name the new file or folder, such as notes/b.txt.")

        #expect(try api.deleteItem(["B.txt"]) as NSDictionary == ["path": "B.txt", "deleted": true])
        #expect(!F.exists("B.txt", in: root))
        #expect(try api.deleteItem(["box"])["deleted"] as? Bool == true)
        #expect(!F.exists("box/inner/c.txt", in: root) && !F.exists("box", in: root))
        #expect(F.message { try api.deleteItem(["box"]) } == "Nothing exists at box in the shared folder.")
        #expect(F.message { try api.deleteItem([""]) } == ScriptFileAPI.rootChangeMessage)
        #expect(F.message { try api.deleteItem([]) } == ScriptFileAPI.rootChangeMessage)
        #expect(FileManager.default.fileExists(atPath: root.path) && F.exists("archive/2026/renamed.txt", in: root))
        #expect(api.changedFolders == ["", "archive/2026"])
    }

    // MARK: Reading text

    @Test
    func `readText reads a window of lines from startLine for lineCount and says where to read on`() throws {
        let root = try F.makeRoot()
        defer { F.remove(root) }
        try F.write("one\ntwo\nthree\nfour\nfive\n", to: "lines.txt", in: root)
        try F.write("", to: "empty.txt", in: root)
        try F.write("alpha\r\nbeta\r\ngamma", to: "windows.txt", in: root)
        try F.write(Data([0xEF, 0xBB, 0xBF]) + Data("bom first\nsecond".utf8), to: "bom.txt", in: root)
        try F.write(Data("utf16 line\nnext".utf16BigEndianWithMark), to: "utf16.txt", in: root)
        try F.write(F.png(width: 4, height: 4), to: "picture.png", in: root)
        let api = ScriptFileAPI(root: { root })

        let whole = try api.readText(["lines.txt"])
        #expect(whole["text"] as? String == "one\ntwo\nthree\nfour\nfive" && whole["startLine"] as? Int == 1 && whole["endLine"] as? Int == 5)
        #expect(whole["totalLines"] as? Int == 5 && whole["nextStartLine"] is NSNull && whole["path"] as? String == "lines.txt")
        let window = try api.readText(["lines.txt", ["startLine": 2, "lineCount": 2]])
        #expect(window["text"] as? String == "two\nthree" && window["startLine"] as? Int == 2 && window["endLine"] as? Int == 3 && window["nextStartLine"] as? Int == 4)
        let tail = try api.readText(["lines.txt", ["startLine": 4]])
        #expect(tail["text"] as? String == "four\nfive" && tail["nextStartLine"] is NSNull)
        #expect(try api.readText(["lines.txt", ["lineCount": 1]])["text"] as? String == "one")
        #expect(try api.readText(["lines.txt", ["startLine": 5, "lineCount": 9]])["text"] as? String == "five")
        #expect(try api.readText(["lines.txt", NSNull()])["endLine"] as? Int == 5)

        #expect(F.message { try api.readText(["lines.txt", ["startLine": 6]]) } == "startLine 6 is past the end of lines.txt, which has 5 lines.")
        #expect(F.message { try api.readText(["lines.txt", ["startLine": 0]]) } == "startLine must be a whole number of 1 or more.")
        #expect(F.message { try api.readText(["lines.txt", ["lineCount": 1.5]]) } == "lineCount must be a whole number of 1 or more.")
        #expect(F.message { try api.readText(["lines.txt", ["start": 1]]) } == "readText has no option \"start\". Use any of: startLine, lineCount.")
        #expect(F.message { try api.readText(["lines.txt", 3]) } == "The options of readText must be an object with any of: startLine, lineCount.")
        #expect(F.message { try api.readText(["picture.png"]) } == "picture.png is not a plain text file. Read a PDF with FlowDown.readDocument and a picture with FlowDown.readImage.")
        #expect(F.message { try api.readText(["missing.txt"]) } == "Nothing exists at missing.txt in the shared folder.")
        #expect(F.message { try api.readText([""]) } == "path must name a file inside the shared folder, such as 'notes/a.txt'.")

        let empty = try api.readText(["empty.txt"])
        #expect(empty["text"] as? String == "" && empty["totalLines"] as? Int == 0 && empty["endLine"] as? Int == 0 && empty["nextStartLine"] is NSNull)
        let windows = try api.readText(["windows.txt", ["startLine": 2]])
        #expect(windows["text"] as? String == "beta\ngamma" && windows["totalLines"] as? Int == 3)
        #expect(try api.readText(["bom.txt"])["text"] as? String == "bom first\nsecond")
        #expect(try api.readText(["utf16.txt"])["text"] as? String == "utf16 line\nnext")

        // Only UTF-8 and UTF-16 are read. Text in another encoding, such as GB 18030, Big5, Shift-JIS or EUC-KR, is refused
        // by name rather than guessed, since a guess can read it as the wrong characters and replaceText would write them back.
        let others: [(name: String, bytes: [UInt8])] = [
            ("gb.txt", [0xB5, 0xDA, 0xD2, 0xBB, 0xD0, 0xD0, 0x0A, 0xB5, 0xDA, 0xB6, 0xFE, 0xD0, 0xD0, 0x0A]),
            ("big5.txt", [0xA4, 0xA4, 0xA4, 0xE5, 0x0A]), ("sjis.txt", [0x93, 0xFA, 0x96, 0x7B, 0x0A]), ("euckr.txt", [0xC7, 0xD1, 0xB1, 0xB9, 0x0A]),
            ("latin.txt", Array("Hello ".utf8) + [0xFF] + Array(" world".utf8)),
        ]
        for other in others {
            #expect(String(data: Data(other.bytes), encoding: .utf8) == nil, "\(other.name)")
            try F.write(Data(other.bytes), to: other.name, in: root)
            let notText = "\(other.name) is not UTF-8 or UTF-16 text, so it cannot be read as text."
            #expect(F.message { try api.readText([other.name]) } == notText)
            #expect(F.message { try api.readDocument([other.name]) } == notText)
            #expect(F.message { try api.replaceText([other.name, "Hello", "Hi"]) } == notText)
            #expect(try Data(contentsOf: root.appendingPathComponent(other.name)) == Data(other.bytes))
        }
    }

    @Test
    func `a long file is read in parts that join up to the whole file, and an overlong line comes back cut with a note`() throws {
        let root = try F.makeRoot()
        defer { F.remove(root) }
        let lines = (1 ... 4000).map { "Line \($0): \"quoted\" text that goes on for a while to fill the window" }
        try F.write(lines.joined(separator: "\n") + "\n", to: "long.log", in: root)
        try F.write(String(repeating: "x", count: 100_000) + "\nshort\n", to: "wide.txt", in: root)
        let api = ScriptFileAPI(root: { root })

        var collected: [String] = []
        var start = 1
        var parts = 0
        while parts < 20 {
            let part = try api.readText(["long.log", ["startLine": start]])
            let text = try #require(part["text"] as? String)
            #expect(try JSONSerialization.data(withJSONObject: ["text": text]).count <= ScriptFileAPI.textBudget + 16)
            #expect(part["totalLines"] as? Int == 4000 && part["startLine"] as? Int == start)
            collected += text.components(separatedBy: "\n")
            parts += 1
            guard let next = part["nextStartLine"] as? Int else { break }
            #expect(next == (part["endLine"] as? Int ?? 0) + 1)
            start = next
        }
        #expect(parts > 1 && collected == lines)

        let wide = try api.readText(["wide.txt"])
        let cut = try #require(wide["text"] as? String)
        #expect(cut.count == ScriptFileAPI.textBudget && cut.allSatisfy { $0 == "x" } && wide["endLine"] as? Int == 1 && wide["nextStartLine"] as? Int == 2)
        #expect(wide["note"] as? String == "Line 1 of wide.txt is too long to show whole, so only its start is included.")
        #expect(api.notes == ["Line 1 of wide.txt is too long to show whole, so only its start is included."])
        #expect(try api.readText(["wide.txt", ["startLine": 2]])["text"] as? String == "short")
    }

    @Test
    func `replaceText changes text that occurs exactly once and refuses none or several`() throws {
        let root = try F.makeRoot()
        defer { F.remove(root) }
        let original = "First paragraph.\n\nSecond paragraph.\n\nThird paragraph, and the second word again: paragraph.\n"
        try F.write(original, to: "a.txt", in: root)
        try F.write("one\r\ntwo\r\nthree\r\n", to: "windows.txt", in: root)
        try F.write(Data([0xEF, 0xBB, 0xBF]) + Data("keep the mark".utf8), to: "bom.txt", in: root)
        let api = ScriptFileAPI(root: { root })

        let replaced = try api.replaceText(["a.txt", "Second paragraph.", "Second paragraph, changed."])
        #expect(replaced["path"] as? String == "a.txt" && replaced["line"] as? Int == 3)
        let changed = "First paragraph.\n\nSecond paragraph, changed.\n\nThird paragraph, and the second word again: paragraph.\n"
        #expect(F.read("a.txt", in: root) == changed && replaced["size"] as? Int == Data(changed.utf8).count)

        #expect(F.message { try api.replaceText(["a.txt", "Fourth paragraph.", "x"]) } == "The text to replace was not found in a.txt. Read the file and copy the text exactly.")
        #expect(F.message { try api.replaceText(["a.txt", "paragraph", "x"]) } == "The text to replace occurs more than once in a.txt. Include more of the text around it so it occurs exactly once.")
        #expect(F.message { try api.replaceText(["a.txt", "", "x"]) } == "replaceText needs the text to replace as a non-empty string.")
        #expect(F.message { try api.replaceText(["a.txt", "First"]) } == "replaceText needs the new text as a string; pass '' to remove the old text.")
        #expect(F.read("a.txt", in: root) == changed)
        // Text across lines matches as written, and '' removes it.
        #expect(try api.replaceText(["a.txt", "First paragraph.\n\nSecond", "Opening.\n\nSecond"])["line"] as? Int == 1)
        #expect(try api.replaceText(["a.txt", "Opening.\n\n", ""])["line"] as? Int == 1)
        #expect(F.read("a.txt", in: root) == "Second paragraph, changed.\n\nThird paragraph, and the second word again: paragraph.\n")

        // readText shows Windows line breaks as plain ones, so text copied from it still matches.
        #expect(try api.replaceText(["windows.txt", "one\ntwo", "uno\ndos"])["line"] as? Int == 1)
        #expect(F.read("windows.txt", in: root) == "uno\r\ndos\r\nthree\r\n")
        #expect(try api.replaceText(["windows.txt", "three", "tres"])["line"] as? Int == 3)
        #expect(try api.replaceText(["bom.txt", "keep", "kept"])["size"] as? Int == 16)
        #expect(try Data(contentsOf: root.appendingPathComponent("bom.txt")) == Data([0xEF, 0xBB, 0xBF]) + Data("kept the mark".utf8))

        // Overlapping occurrences count, so "exactly once" means once.
        try F.write("aaa", to: "overlap.txt", in: root)
        try F.write("a\n\n\nb", to: "blank.txt", in: root)
        #expect(F.message { try api.replaceText(["overlap.txt", "aa", "b"]) } == "The text to replace occurs more than once in overlap.txt. Include more of the text around it so it occurs exactly once.")
        #expect(F.message { try api.replaceText(["blank.txt", "\n\n", "\n"]) } == "The text to replace occurs more than once in blank.txt. Include more of the text around it so it occurs exactly once.")
        #expect(F.read("overlap.txt", in: root) == "aaa" && F.read("blank.txt", in: root) == "a\n\n\nb")
        #expect(try api.replaceText(["overlap.txt", "aaa", "b"])["size"] as? Int == 1)
        #expect(ScriptFileAPI.occurrences(of: "aa", in: "aaaa").count == 3 && ScriptFileAPI.occurrences(of: "x", in: "").isEmpty)
        #expect(ScriptFileAPI.occurrences(of: "aa", in: "aaaa", limit: 2).count == 2 && ScriptFileAPI.occurrences(of: "a", in: "ab", limit: 2).count == 1)

        // With mixed line breaks, a match written with plain ones and one with Windows ones count together.
        try F.write("x\r\ny\nx\ny\n", to: "mixed.txt", in: root)
        #expect(F.message { try api.replaceText(["mixed.txt", "x\ny", "z"]) } == "The text to replace occurs more than once in mixed.txt. Include more of the text around it so it occurs exactly once.")
        #expect(try api.replaceText(["mixed.txt", "y\nx\ny", "y\nw"])["line"] as? Int == 2)
        #expect(F.read("mixed.txt", in: root) == "x\r\ny\nw\n")

        // UTF-16 text is written back as UTF-16.
        try F.write(Data("one\ntwo\n".utf16BigEndianWithMark), to: "utf16.txt", in: root)
        #expect(try api.replaceText(["utf16.txt", "two", "zwei"])["line"] as? Int == 2)
        let utf16 = try Data(contentsOf: root.appendingPathComponent("utf16.txt"))
        #expect(String(data: utf16, encoding: .utf16) == "one\nzwei\n")
    }

    @Test
    func `replaceText stops at the second match, so a short text that occurs everywhere in a large file is refused right away`() throws {
        let root = try F.makeRoot()
        defer { F.remove(root) }
        let lines = 300_000
        try F.write(String(repeating: "log line\n", count: lines) + "THE END\n", to: "big.log", in: root)
        try F.write(String(repeating: "a\r\n", count: lines), to: "windows.log", in: root)
        let api = ScriptFileAPI(root: { root })
        let several = { (path: String) in "The text to replace occurs more than once in \(path). Include more of the text around it so it occurs exactly once." }

        let elapsed = ContinuousClock().measure {
            #expect(F.message { try api.replaceText(["big.log", "\n", ""]) } == several("big.log"))
            #expect(F.message { try api.replaceText(["big.log", "line", "row"]) } == several("big.log"))
            // Text with plain line breaks also matches the Windows ones, which occur on every line.
            #expect(F.message { try api.replaceText(["windows.log", "\n", ""]) } == several("windows.log"))
            #expect(F.message { try api.replaceText(["windows.log", "a\na", "b"]) } == several("windows.log"))
            #expect(F.message { try api.replaceText(["big.log", "missing", "x"]) } == "The text to replace was not found in big.log. Read the file and copy the text exactly.")
        }
        #expect(elapsed < .seconds(20), "\(elapsed)")
        #expect(try Data(contentsOf: root.appendingPathComponent("windows.log")).count == lines * 3)

        // A text that occurs once is still found and replaced at the end of the file.
        let replaced = try api.replaceText(["big.log", "THE END", "Done"])
        #expect(replaced["line"] as? Int == lines + 1 && replaced["size"] as? Int == lines * 9 + 5)
        #expect(F.read("big.log", in: root)?.hasSuffix("log line\nDone\n") == true)
    }

    // MARK: Paths

    @Test
    func `absolute paths, dot-dot parts and links that lead out of the shared folder are refused by every function`() throws {
        let root = try F.makeRoot()
        defer { F.remove(root) }
        let outside = root.deletingLastPathComponent().appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("secret".utf8).write(to: outside.appendingPathComponent("secret.txt"))
        try F.png(width: 8, height: 8).write(to: outside.appendingPathComponent("photo.png"))
        try F.write("inside", to: "notes/a.txt", in: root)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("away"), withDestinationURL: outside)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("secret-link.txt"), withDestinationURL: outside.appendingPathComponent("secret.txt"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("to-notes"), withDestinationURL: root.appendingPathComponent("notes"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("dangling"), withDestinationURL: outside.appendingPathComponent("missing"))
        let api = ScriptFileAPI(root: { root })

        let relative = ScriptFileAPI.relativePathMessage
        let escapes: [(String, () throws -> Any)] = [
            ("/etc/hosts", { try api.readText(["/etc/hosts"]) }),
            (root.path, { try api.listFolder([root.path]) }),
            ("/", { try api.listFolder(["/"]) }),
            ("~/x", { try api.writeText(["~/x.txt", "x"]) }),
            ("../outside", { try api.listFolder(["../outside"]) }),
            ("notes/../../outside/secret.txt", { try api.readText(["notes/../../outside/secret.txt"]) }),
            ("notes/../notes/a.txt", { try api.readText(["notes/../notes/a.txt"]) }),
            ("..", { try api.deleteItem([".."]) }),
            ("move to ..", { try api.moveItem(["notes/a.txt", "../a.txt"]) }),
            ("create ..", { try api.createFolder(["a/../../b"]) }),
            ("image ..", { try api.readImage(["../outside/photo.png"]) }),
            ("document ..", { try api.readDocument(["../outside/secret.txt"]) }),
            ("replace ..", { try api.replaceText(["../outside/secret.txt", "secret", "x"]) }),
        ]
        for (label, call) in escapes {
            #expect(F.message(call) == relative, "\(label)")
        }

        let throughLinks: [(String, () throws -> Any)] = [
            ("list", { try api.listFolder(["away"]) }),
            ("read", { try api.readText(["away/secret.txt"]) }),
            ("read file link", { try api.readText(["secret-link.txt"]) }),
            ("write", { try api.writeText(["away/new.txt", "x"]) }),
            ("write file link", { try api.writeText(["secret-link.txt", "x"]) }),
            ("replace", { try api.replaceText(["secret-link.txt", "secret", "x"]) }),
            ("move out", { try api.moveItem(["notes/a.txt", "away/a.txt"]) }),
            ("move in", { try api.moveItem(["away/secret.txt", "stolen.txt"]) }),
            ("delete inside", { try api.deleteItem(["away/secret.txt"]) }),
            ("create", { try api.createFolder(["away/sub"]) }),
            ("image", { try api.readImage(["away/photo.png"]) }),
            ("document", { try api.readDocument(["away/secret.txt"]) }),
            ("move a link into one", { try api.moveItem(["to-notes", "away/to-notes"]) }),
        ]
        for (label, call) in throughLinks {
            #expect(F.message(call) == ScriptFileAPI.outsideMessage, "\(label)")
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path).sorted() == ["photo.png", "secret.txt"])
        #expect(try String(contentsOf: outside.appendingPathComponent("secret.txt"), encoding: .utf8) == "secret")
        #expect(!FileManager.default.fileExists(atPath: outside.appendingPathComponent("missing").path))

        // A link that stays inside the folder is fine, and so is a folder reached through a link to it.
        #expect(try api.readText(["to-notes/a.txt"])["text"] as? String == "inside")
        let throughLink = ScriptFileAPI(root: { root.deletingLastPathComponent().appendingPathComponent("FlowDown/./", isDirectory: true) })
        #expect(try throughLink.readText(["notes/a.txt"])["text"] as? String == "inside")
        let linkedRoot = root.deletingLastPathComponent().appendingPathComponent("linked-root")
        try FileManager.default.createSymbolicLink(at: linkedRoot, withDestinationURL: root)
        let viaLinkedRoot = ScriptFileAPI(root: { linkedRoot })
        #expect(try viaLinkedRoot.readText(["notes/a.txt"])["text"] as? String == "inside")
        #expect(F.message { try viaLinkedRoot.readText(["away/secret.txt"]) } == ScriptFileAPI.outsideMessage)

        // A link that leads nowhere says so, and is not followed to write something outside.
        let nowhere = "dangling is a link that leads nowhere."
        #expect(F.message { try api.readText(["dangling"]) } == nowhere)
        #expect(F.message { try api.writeText(["dangling", "x"]) } == nowhere)
        #expect(F.message { try api.writeText(["dangling/x.txt", "x"]) } == nowhere)
        #expect(!FileManager.default.fileExists(atPath: outside.appendingPathComponent("missing").path))

        // Listed, a link inside the folder shows what it leads to, and any other link shows as one.
        let types = Dictionary(uniqueKeysWithValues: try api.listFolder([]).map { ($0["name"] as? String ?? "", $0["type"] as? String ?? "") })
        #expect(types == ["away": "link", "dangling": "link", "notes": "folder", "secret-link.txt": "link", "to-notes": "folder"])

        // Links that lead out of the folder or nowhere can be moved and deleted themselves, which never touches what they lead to.
        #expect(try api.moveItem(["secret-link.txt", "old/secret-link.txt"])["newPath"] as? String == "old/secret-link.txt")
        #expect(F.isLink("old/secret-link.txt", in: root) && !F.exists("secret-link.txt", in: root))
        #expect(try api.deleteItem(["old/secret-link.txt"])["deleted"] as? Bool == true)
        #expect(try api.deleteItem(["dangling"])["deleted"] as? Bool == true)
        #expect(try api.deleteItem(["away"])["deleted"] as? Bool == true)
        #expect(!F.isLink("away", in: root) && !F.isLink("dangling", in: root))
        #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path).sorted() == ["photo.png", "secret.txt"])
        #expect(try String(contentsOf: outside.appendingPathComponent("secret.txt"), encoding: .utf8) == "secret")
    }

    @Test
    func `a slash followed by a combining mark, a joiner or a prefix sign still splits the path, so dot-dot parts behind it are refused`() async throws {
        let root = try F.makeRoot()
        defer { F.remove(root) }
        let parent = root.deletingLastPathComponent()
        try F.write("a", to: "a.txt", in: root)
        try F.write("b", to: "notes/b.txt", in: root)
        let before = try FileManager.default.contentsOfDirectory(atPath: parent.path).sorted()
        let api = ScriptFileAPI(root: { root })

        // Split by characters, "/" and the mark after it are one character, so ".." would not stand alone; the system
        // splits on the "/" byte, and ".." would take the path out of the folder.
        for mark in ["\u{301}", "\u{200D}", "\u{600}"] {
            for path in ["../\(mark)x", "notes/../../\(mark)x", "../\(mark)x/inner.txt", "a/../\(mark)../\(mark)x"] {
                let calls: [(String, () throws -> Any)] = [
                    ("writeText", { try api.writeText([path, "x"]) }),
                    ("createFolder", { try api.createFolder([path]) }),
                    ("moveItem to", { try api.moveItem(["notes", path]) }),
                    ("moveItem from", { try api.moveItem([path, "moved"]) }),
                    ("readText", { try api.readText([path]) }),
                    ("readDocument", { try api.readDocument([path]) }),
                    ("readImage", { try api.readImage([path]) }),
                    ("replaceText", { try api.replaceText([path, "a", "b"]) }),
                    ("deleteItem", { try api.deleteItem([path]) }),
                    ("listFolder", { try api.listFolder([path]) }),
                ]
                for (label, call) in calls {
                    #expect(F.message(call) == ScriptFileAPI.relativePathMessage, "\(label) \(path.unicodeScalars.map { String($0.value, radix: 16) })")
                }
            }
        }
        // The same through the tool, with the marks written as JavaScript escapes.
        for mark in ["0301", "200D", "0600"] {
            let output = try await F.run("try { FlowDown.moveItem('notes', '../\\u\(mark)x'); 'moved' } catch (e) { e.message }", root: root)
            #expect(output.text == "Result: \(ScriptFileAPI.relativePathMessage)", "\(mark)")
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: parent.path).sorted() == before)
        #expect(F.read("notes/b.txt", in: root) == "b" && F.read("a.txt", in: root) == "a" && api.changedFolders.isEmpty)

        // Inside the folder, a name that starts with such a mark is an ordinary name, and its real path is found inside.
        let marked = "\u{301}x/\u{200D}y.txt"
        #expect(try api.writeText([marked, "inside"])["created"] as? Bool == true)
        #expect(try api.readText([marked])["text"] as? String == "inside" && F.read(marked, in: root) == "inside")
        #expect(try api.moveItem([marked, "\u{600}z.txt"])["newPath"] as? String == "\u{600}z.txt")
        #expect(F.read("\u{600}z.txt", in: root) == "inside")

        // The last check, on the whole path with its dot parts worked out by name, compares bytes, not characters.
        #expect(ScriptFileAPI.isWithin(root, root: root) && ScriptFileAPI.isWithin(root.appendingPathComponent("\u{301}x"), root: root))
        #expect(ScriptFileAPI.isWithin(root.appendingPathComponent("notes/../a.txt"), root: root))
        #expect(!ScriptFileAPI.isWithin(root.appendingPathComponent("../\u{301}x"), root: root))
        #expect(!ScriptFileAPI.isWithin(root.appendingPathComponent("notes/../../FlowDown2"), root: root))
        #expect(!ScriptFileAPI.isWithin(parent.appendingPathComponent("FlowDown2"), root: root) && !ScriptFileAPI.isWithin(parent, root: root))
    }

    @Test
    func `names that start with a dot, which Files hides, are refused by every function and left out of listings`() throws {
        let root = try F.makeRoot()
        defer { F.remove(root) }
        try F.write("secret", to: ".secret", in: root)
        try F.write("config", to: ".config/settings.txt", in: root)
        try F.write(F.png(width: 4, height: 4), to: ".photo.png", in: root)
        try F.write("a", to: "a.txt", in: root)
        let api = ScriptFileAPI(root: { root })

        let calls: [(String, () throws -> Any)] = [
            ("read", { try api.readText([".secret"]) }),
            ("read inside", { try api.readText([".config/settings.txt"]) }),
            ("write", { try api.writeText([".new", "x"]) }),
            ("write into", { try api.writeText([".config/new.txt", "x"]) }),
            ("write below", { try api.writeText(["notes/.draft/a.txt", "x"]) }),
            ("replace", { try api.replaceText([".secret", "secret", "x"]) }),
            ("move from", { try api.moveItem([".secret", "visible.txt"]) }),
            ("move to", { try api.moveItem(["a.txt", ".a.txt"]) }),
            ("move into", { try api.moveItem(["a.txt", ".config/a.txt"]) }),
            ("delete", { try api.deleteItem([".secret"]) }),
            ("create", { try api.createFolder([".git"]) }),
            ("create below", { try api.createFolder(["projects/.cache"]) }),
            ("image", { try api.readImage([".photo.png"]) }),
            ("document", { try api.readDocument([".secret"]) }),
            ("list", { try api.listFolder([".config"]) }),
            ("three dots", { try api.readText(["..."]) }),
            ("dot and mark", { try api.writeText([".\u{301}x", "x"]) }),
        ]
        for (label, call) in calls {
            #expect(F.message(call) == ScriptFileAPI.hiddenNameMessage, "\(label)")
        }
        #expect(ScriptFileAPI.hiddenNameMessage == "Names that start with a dot are hidden in the Files app, so they cannot be used in the shared folder.")
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted() == [".config", ".photo.png", ".secret", "a.txt"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent(".config").path) == ["settings.txt"])
        #expect(F.read(".secret", in: root) == "secret" && api.images.isEmpty && api.changedFolders.isEmpty)

        // Listings leave them out, a "." part still means the folder it is in, and a dot further on in a name is fine.
        #expect(try api.listFolder([]).map { $0["name"] as? String } == ["a.txt"])
        #expect(try api.readText(["./a.txt"])["text"] as? String == "a")
        #expect(try api.writeText(["notes/./v1.2.txt", "x"])["path"] as? String == "notes/v1.2.txt")
        #expect(try api.listFolder(["notes"]).map { $0["name"] as? String } == ["v1.2.txt"])
    }

    @Test
    func `without a shared folder every file function throws the same fixed error and does nothing else`() async throws {
        let api = ScriptFileAPI(root: { nil })
        let calls: [() throws -> Any] = [
            { try api.listFolder([]) }, { try api.listFolder(["/etc"]) }, { try api.readText(["a.txt"]) }, { try api.readText([]) },
            { try api.writeText(["a.txt", "x"]) }, { try api.writeText([5]) }, { try api.replaceText(["a.txt", "a", "b"]) },
            { try api.moveItem(["a.txt", "b.txt"]) }, { try api.deleteItem(["a.txt"]) }, { try api.createFolder(["notes"]) },
            { try api.readImage(["a.png"]) }, { try api.readDocument(["a.pdf", ["startPage": 0]]) },
        ]
        for call in calls { #expect(F.message(call) == ScriptFileAPI.noFolderMessage) }
        #expect(ScriptFileAPI.noFolderMessage == "No shared folder is available on this device.")

        let script = """
        var names = ['listFolder', 'readText', 'writeText', 'replaceText', 'moveItem', 'deleteItem', 'createFolder', 'readImage', 'readDocument'];
        var messages = names.map(function (name) { try { FlowDown[name]('notes/a.txt', 'x', 'y'); return 'no error'; } catch (e) { return e.message; } });
        JSON.stringify({messages: messages, folder: FlowDown.sharedFolder()})
        """
        let output = try await F.run(script, root: nil)
        let messages = Array(repeating: ScriptFileAPI.noFolderMessage, count: 9)
        let expected = try String(decoding: JSONSerialization.data(withJSONObject: ["messages": messages, "folder": NSNull()], options: [.sortedKeys]), as: UTF8.self)
        let result = try #require(try JSONSerialization.jsonObject(with: Data(output.text.dropFirst("Result: ".count).utf8)) as? [String: Any])
        #expect(try String(decoding: JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]), as: UTF8.self) == expected)
        #expect(output.images.isEmpty)

        // The app's own folder: on a Mac there is none, so the live tool answers the same.
        #if targetEnvironment(macCatalyst)
            #expect(MTFlowDownScriptTool.sharedFolderURL() == nil)
            let live = try await MTFlowDownScriptTool().execute(ModelToolArguments(object: ["script": "try { FlowDown.listFolder(''); 'listed' } catch (e) { e.message }"]), context: .headless)
            #expect(live.text == "Result: \(ScriptFileAPI.noFolderMessage)")
        #endif
    }

    // MARK: Pictures and documents

    @Test
    func `readImage attaches the picture as it is in the file and reports its upright size`() async throws {
        let root = try F.makeRoot()
        defer { F.remove(root) }
        let png = F.png(width: 300, height: 200, alpha: true)
        let jpeg = F.rotatedJPEG(width: 120, height: 80)
        try F.write(png, to: "photos/cutout.png", in: root)
        try F.write(jpeg, to: "photos/sideways.jpg", in: root)
        try F.write("not a picture", to: "a.txt", in: root)
        try F.write(F.textPDF(["Hello"]), to: "doc.pdf", in: root)
        let api = ScriptFileAPI(root: { root })

        #expect(try api.readImage(["photos/cutout.png"]) as NSDictionary == ["path": "photos/cutout.png", "width": 300, "height": 200])
        #expect(try api.readImage(["photos/sideways.jpg"]) as NSDictionary == ["path": "photos/sideways.jpg", "width": 80, "height": 120])
        #expect(api.images.map(\.data) == [png, jpeg] && api.images.map(\.mimeType) == ["image/png", "image/jpeg"] && api.images.map(\.name) == ["cutout.png", "sideways.jpg"])
        #expect(F.message { try api.readImage(["a.txt"]) } == "a.txt is not a picture that can be read.")
        #expect(F.message { try api.readImage(["doc.pdf"]) } == "doc.pdf is not a picture that can be read.")
        #expect(F.message { try api.readImage(["photos"]) } == "photos is a folder, not a file.")
        #expect(api.images.count == 2)

        // A damaged or cut-off picture is refused before it is attached.
        try F.write(Data(png.prefix(png.count / 2)), to: "photos/cut.png", in: root)
        var garbled = png
        let middle = garbled.count / 2
        garbled.replaceSubrange(middle ..< middle + 16, with: Data(repeating: 0xA5, count: 16))
        try F.write(garbled, to: "photos/garbled.png", in: root)
        try F.write(Data(jpeg.prefix(jpeg.count / 2)), to: "photos/cut.jpg", in: root)
        for path in ["photos/cut.png", "photos/garbled.png", "photos/cut.jpg"] {
            let message = F.message { try api.readImage([path]) }
            #expect(message == "\(path) could not be decoded as a picture. The file may be damaged or incomplete." || message == "\(path) is not a picture that can be read.", "\(message)")
        }
        #expect(api.images.count == 2 && ScriptFileAPI.decodes(png) && ScriptFileAPI.decodes(jpeg))
        #expect(ScriptFileAPI.pngChunksIntact(png) && !ScriptFileAPI.pngChunksIntact(garbled) && !ScriptFileAPI.pngChunksIntact(Data(png.prefix(png.count - 4))))
        #expect(Data("IEND".utf8).withUnsafeBytes { ScriptFileAPI.crc32($0.bindMemory(to: UInt8.self)) } == 0xAE42_6082)

        // A JPEG with more data after its end, as motion photos carry their video, is attached as it is.
        let motion = jpeg + Data([0xFF, 0xDA, 0x00, 0x0C]) + Data(repeating: 0x42, count: 64)
        try F.write(motion, to: "photos/motion.jpg", in: root)
        #expect(try api.readImage(["photos/motion.jpg"]) as NSDictionary == ["path": "photos/motion.jpg", "width": 80, "height": 120])
        #expect(api.images.count == 3 && api.images.last?.data == motion)

        // A picture over the pixel limit is refused by the size its header gives, before it is decoded. ImageIO itself
        // already refuses a header that claims far more pixels than its file could hold.
        try F.write(F.flatPNG(width: 10001, height: 10001), to: "photos/flat.png", in: root)
        #expect(F.message { try api.readImage(["photos/flat.png"]) } == "photos/flat.png is 10001 by 10001 pixels, too large to attach as a picture.")
        try F.write(F.pngClaiming(width: 30000, height: 30000), to: "photos/huge.png", in: root)
        #expect(F.message { try api.readImage(["photos/huge.png"]) } == "photos/huge.png is not a picture that can be read.")
        #expect(ScriptFileAPI.maxPicturePixels == 100_000_000 && api.images.count == 3)

        // Through the tool, the picture goes with the call's output; a run that fails takes none.
        let output = try await F.run("var info = FlowDown.readImage('photos/cutout.png');\ninfo.width + 'x' + info.height", root: root)
        #expect(output.text == "Result: 300x200" && output.images.map(\.data) == [png])
        do {
            let failed = try await F.run("FlowDown.readImage('photos/cutout.png');\nthrow new Error('later')", root: root)
            Issue.record("expected the run to fail, got \(failed.text)")
        } catch {
            #expect(error.localizedDescription.contains("Error: later"))
        }
    }

    @Test
    func `readDocument reads the text of PDF, Markdown and source files and refuses Word, spreadsheets and other formats`() throws {
        let root = try F.makeRoot()
        defer { F.remove(root) }
        try F.write(F.textPDF(["Quarterly report", "Revenue grew."]), to: "report.pdf", in: root)
        try F.write("# Title\n\nBody text.\n", to: "readme.md", in: root)
        try F.write("let answer = 42\nprint(answer)\n", to: "Sources/main.swift", in: root)
        try F.write("{\"a\": 1}\n", to: "data.json", in: root)
        try F.write("plain\n", to: "notes.txt", in: root)
        try F.write("key = value\n", to: "settings.conf", in: root)
        try F.write(Data([0x50, 0x4B, 0x03, 0x04, 0x14, 0x00, 0x06, 0x00, 0x08, 0x00, 0x00, 0x00, 0x21, 0x00, 0xFF, 0xFE]), to: "letter.docx", in: root)
        try F.write(Data([0x50, 0x4B, 0x03, 0x04, 0x14, 0x00, 0x06, 0x00, 0x08, 0x00, 0x00, 0x00, 0x21, 0x00, 0xFF, 0xFE]), to: "budget.xlsx", in: root)
        try F.write(Data([0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1, 0x00, 0x00]), to: "old.doc", in: root)
        try F.write("{\\rtf1\\ansi Hello}", to: "styled.rtf", in: root)
        try F.write(Data([0x00, 0x01, 0x02, 0xFF]), to: "blob.bin", in: root)
        try F.write(F.png(width: 10, height: 10), to: "photo.png", in: root)
        // Source code whose extension the system knows as something else, and comma separated values.
        try F.write("const answer: number = 42\nexport default answer\n", to: "src/app.ts", in: root)
        try F.write("name,amount\nTea,3\n", to: "table.csv", in: root)
        try F.write("name\tamount\nTea\t3\n", to: "table.tsv", in: root)
        try F.write(Data([0x50, 0x4B, 0x03, 0x04, 0x14, 0x00]), to: "deck.key", in: root)
        try F.write(Data("PK not really".utf8), to: "bundle.zip", in: root)
        try F.write(F.mixedPDF(["Cover page", nil, "Closing page"]), to: "mixed.pdf", in: root)
        let api = ScriptFileAPI(root: { root })

        let pdf = try api.readDocument(["report.pdf"])
        let pdfText = try #require(pdf["text"] as? String)
        #expect(pdfText.contains("Quarterly report") && pdfText.contains("Revenue grew.") && pdf["pages"] as? Int == 1 && pdf["path"] as? String == "report.pdf")
        #expect(try api.readDocument(["readme.md"])["text"] as? String == "# Title\n\nBody text.")
        #expect(try api.readDocument(["readme.md", ["startLine": 3]])["text"] as? String == "Body text.")
        #expect(try api.readDocument(["Sources/main.swift"])["text"] as? String == "let answer = 42\nprint(answer)")
        #expect(try api.readDocument(["data.json"])["text"] as? String == "{\"a\": 1}")
        #expect(try api.readDocument(["notes.txt"])["totalLines"] as? Int == 1)
        #expect(try api.readDocument(["settings.conf"])["text"] as? String == "key = value")
        #expect(try api.readDocument(["src/app.ts"])["text"] as? String == "const answer: number = 42\nexport default answer")
        #expect(try api.readDocument(["table.csv"])["text"] as? String == "name,amount\nTea,3")
        #expect(try api.readDocument(["table.tsv"])["totalLines"] as? Int == 2)
        #expect(api.images.isEmpty && api.notes.isEmpty)

        // The text of a PDF leaves out its pages without text, and says so in the result and in the run's notes.
        let mixed = try api.readDocument(["mixed.pdf"])
        let mixedText = try #require(mixed["text"] as? String)
        #expect(mixedText.contains("Cover page") && mixedText.contains("Closing page") && mixed["pages"] as? Int == 3)
        let textless = "Page 2 of the 3 pages of mixed.pdf has no text, so this text leaves it out."
        #expect(mixed["note"] as? String == textless && api.notes == [textless] && api.images.isEmpty)
        #expect(ScriptFileAPI.textlessPagesNote(path: "a.pdf", pages: [2, 5], of: 9) == "Pages 2 and 5 of the 9 pages of a.pdf have no text, so this text leaves them out.")
        #expect(ScriptFileAPI.textlessPagesNote(path: "a.pdf", pages: Array(1 ... 12), of: 40) == "Pages 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 and 2 more of the 40 pages of a.pdf have no text, so this text leaves them out.")

        for path in ["letter.docx", "budget.xlsx", "old.doc", "styled.rtf", "blob.bin", "deck.key", "bundle.zip"] {
            #expect(F.message { try api.readDocument([path]) } == ScriptFileAPI.unsupportedFormatMessage, "\(path)")
        }
        #expect(ScriptFileAPI.unsupportedFormatMessage == "This file format is not supported yet.")
        #expect(F.message { try api.readDocument(["photo.png"]) } == "photo.png is a picture. Read it with FlowDown.readImage.")
        #expect(F.message { try api.readDocument(["report.pdf", ["pages": 1]]) } == "readDocument has no option \"pages\". Use any of: startLine, lineCount, startPage.")
        #expect(api.images.isEmpty)
    }

    @Test
    func `a PDF without text comes back as pictures of at most ten pages per run, upright and 2048 pixels on the long side`() async throws {
        let root = try F.makeRoot()
        defer { F.remove(root) }
        try F.write(F.scannedPDF(pages: 12), to: "scan.pdf", in: root)
        try F.write(F.scannedPDF(pages: 1, rotation: 90), to: "turned.pdf", in: root)
        let api = ScriptFileAPI(root: { root })
        // US Letter is 612 by 792 points.
        let portrait = CGSize(width: (612.0 * 2048 / 792).rounded(), height: 2048)
        let landscape = CGSize(width: portrait.height, height: portrait.width)

        let first = try api.readDocument(["scan.pdf"])
        #expect(first["pages"] as? Int == 12 && first["attachedPages"] as? [Int] == Array(1 ... 10) && first["text"] == nil)
        let firstNote = "scan.pdf has no text, so pages 1 to 10 of 12 are attached to this tool result as pictures. At most 10 pictures are attached per run; to see page 11 onward, call readDocument with startPage 11 in another run."
        #expect(first["note"] as? String == firstNote && api.notes == [firstNote])
        #expect(api.images.count == 10 && api.images.allSatisfy { $0.mimeType == "image/png" && ImageAttachmentProcessor.sendableMimeType(of: $0.data) == "image/png" })
        #expect(api.images.map(\.name) == (1 ... 10).map { "scan.pdf page \($0).png" })
        #expect(api.images.compactMap { F.pixelSize(of: $0.data) } == Array(repeating: portrait, count: 10))
        #expect(Set(api.images.map(\.data)).count == 10)

        // The run has attached all it may; another run reads on.
        #expect(F.message { try api.readDocument(["scan.pdf", ["startPage": 11]]) } == ScriptFileAPI.pictureLimitMessage)
        #expect(api.images.count == 10 && api.notes.last == "scan.pdf was not attached. \(ScriptFileAPI.pictureLimitMessage)")
        let next = ScriptFileAPI(root: { root })
        let rest = try next.readDocument(["scan.pdf", ["startPage": 11]])
        #expect(rest["attachedPages"] as? [Int] == [11, 12] && next.images.count == 2)
        #expect(rest["note"] as? String == "scan.pdf has no text, so pages 11 to 12 of 12 are attached to this tool result as pictures.")
        #expect(F.message { try next.readDocument(["scan.pdf", ["startPage": 13]]) } == "startPage 13 is past the end of scan.pdf, which has 12 pages.")

        let turned = try next.readDocument(["turned.pdf"])
        #expect(turned["note"] as? String == "turned.pdf has no text, so page 1 of 1 is attached to this tool result as a picture.")
        #expect(next.images.last.flatMap { F.pixelSize(of: $0.data) } == landscape)

        // Stored as a tool image, a page is compressed once and keeps its size, already within 2048 on the long side.
        let page = try #require(api.images.first?.data)
        let stored = try #require(ImageAttachmentProcessor.process(data: page))
        #expect(stored.pixelSize == portrait && ImageAttachmentProcessor.isSendableAsStored(stored.data))

        // Through the tool, the note reaches the model in the output's text whatever the run returns.
        let note = ScriptFileAPI.scannedNote(path: "scan.pdf", first: 11, last: 12, of: 12)
        let output = try await F.run("FlowDown.readDocument('scan.pdf', {startPage: 11}).note", root: root)
        #expect(output.images.count == 2 && output.text == "Notes:\n\(note)\n\nResult: \(note)")
        let quiet = try await F.run("FlowDown.readDocument('scan.pdf', {startPage: 11});\n'done'", root: root)
        #expect(quiet.images.count == 2 && quiet.text == "Notes:\n\(note)\n\nResult: done")
    }

    @Test
    func `one run attaches at most ten pictures, readImage and PDF pages together, and says what it left out`() async throws {
        let root = try F.makeRoot()
        defer { F.remove(root) }
        let png = F.png(width: 40, height: 30)
        try F.write(png, to: "photo.png", in: root)
        try F.write(F.scannedPDF(pages: 5), to: "scan.pdf", in: root)

        // A loop in one run stops attaching at ten, and the model learns why even though the run caught the errors.
        let loop = """
        var results = [];
        for (var i = 0; i < 12; i++) {
          try { FlowDown.readImage('photo.png'); results.push('ok'); } catch (e) { results.push(e.message); }
        }
        results.join('|')
        """
        let output = try await F.run(loop, root: root)
        let expected = (Array(repeating: "ok", count: 10) + Array(repeating: ScriptFileAPI.pictureLimitMessage, count: 2)).joined(separator: "|")
        #expect(output.images.count == 10 && output.images.allSatisfy { $0.data == png })
        #expect(output.text == "Notes:\nphoto.png was not attached. \(ScriptFileAPI.pictureLimitMessage)\n\nResult: \(expected)")
        #expect(ScriptFileAPI.pictureLimitMessage == "At most 10 pictures can be attached per run. Read the others in another run.")

        // Pages fill what pictures leave, and the note says where the next run starts.
        let api = ScriptFileAPI(root: { root })
        for _ in 0 ..< 8 {
            _ = try api.readImage(["photo.png"])
        }
        let pages = try api.readDocument(["scan.pdf"])
        #expect(pages["attachedPages"] as? [Int] == [1, 2] && api.images.count == 10)
        #expect(pages["note"] as? String == "scan.pdf has no text, so pages 1 to 2 of 5 are attached to this tool result as pictures. At most 10 pictures are attached per run; to see page 3 onward, call readDocument with startPage 3 in another run.")
        #expect(F.message { try api.readImage(["photo.png"]) } == ScriptFileAPI.pictureLimitMessage)
        #expect(F.message { try api.readDocument(["scan.pdf", ["startPage": 3]]) } == ScriptFileAPI.pictureLimitMessage)
        #expect(api.images.count == 10)
    }

    // MARK: Description and what the user sees

    @Test
    func `the description teaches the file functions in fixed English, the same on every device, and its multi-line example works`() async throws {
        let root = try F.makeRoot()
        defer { F.remove(root) }
        let description = MTFlowDownScriptTool().toolDescription
        #expect(description == MTFlowDownScriptTool(sharedFolder: { root }).toolDescription && description == MTFlowDownScriptTool(sharedFolder: { nil }).toolDescription)
        #expect(!description.contains(root.path) && !description.contains("/var/") && !description.contains("/Users/") && !description.contains("File Provider Storage"))
        for signature in [
            "FlowDown.listFolder(path)", "FlowDown.readText(path, {startLine, lineCount})", "FlowDown.writeText(path, text)",
            "FlowDown.replaceText(path, oldText, newText)", "FlowDown.moveItem(path, newPath)", "FlowDown.deleteItem(path)",
            "FlowDown.createFolder(path)", "FlowDown.readImage(path)", "FlowDown.readDocument(path, {startLine, lineCount, startPage})",
        ] {
            #expect(description.contains("- \(signature) "), "\(signature)")
        }
        #expect(description.contains("Word, Excel, PowerPoint, Pages, Numbers and Keynote files, rich text and archives are not supported yet.") && description.contains("on a Mac every one of them throws"))
        #expect(description.contains("At most \(ScriptFileAPI.maxPicturesPerRun) pictures are attached per run, readImage and PDF pages together.") && description.contains("It reads UTF-8 and UTF-16 text up to 32 MB.") && !description.contains("GB 18030"))
        #expect(!description.contains("\u{00B7}") && !description.contains("\u{2022}") && !F.containsCJK(description.replacingOccurrences(of: "\u{6D6E}\u{671B}", with: "")))

        let example = try #require(description.components(separatedBy: "\n").first { $0.hasPrefix("FlowDown.writeText(") })
        #expect(example == #"FlowDown.writeText('notes/plan.md', ['# Plan', '', "- Call Sam's office", '- Say "hi"'].join('\n'));"#)
        let output = try await F.run(example, root: root)
        #expect(F.read("notes/plan.md", in: root) == "# Plan\n\n- Call Sam's office\n- Say \"hi\"")
        // Keys come back sorted, so the same call reads the same on every launch.
        let size = Data("# Plan\n\n- Call Sam's office\n- Say \"hi\"".utf8).count
        #expect(output.text == #"Result: {"created":true,"path":"notes/plan.md","size":"# + "\(size)}")

        let names = try await F.run("Object.keys(FlowDown).sort().join(',')", root: root)
        #expect(names.text == "Result: createFolder,deleteItem,listConversations,listFolder,moveItem,readConversation,readDocument,readImage,readText,replaceText,searchConversations,sharedFolder,writeText")
        #expect(try await F.run("FlowDown.sharedFolder()", root: root).text == "Result: \(root.path)")
    }

    @Test
    func `what the file functions throw is fixed English that never says script`() async throws {
        let root = try F.makeRoot()
        defer { F.remove(root) }
        try F.write("a\na\n", to: "a.txt", in: root)
        try F.write(Data([0x50, 0x4B, 0x03, 0x04, 0x00, 0xFF]), to: "b.docx", in: root)
        let script = """
        var calls = [
          function () { FlowDown.readText('/etc/hosts'); }, function () { FlowDown.listFolder('../x'); },
          function () { FlowDown.readText('missing.txt'); }, function () { FlowDown.replaceText('a.txt', 'a', 'b'); },
          function () { FlowDown.replaceText('a.txt', 'zzz', 'b'); }, function () { FlowDown.readDocument('b.docx'); },
          function () { FlowDown.readImage('a.txt'); }, function () { FlowDown.deleteItem(''); },
          function () { FlowDown.moveItem('a.txt', 'a.txt/b'); }, function () { FlowDown.writeText('a.txt'); },
          function () { FlowDown.readText('a.txt', {startLine: 'two'}); }, function () { FlowDown.readText('a.txt', {from: 1}); },
        ];
        JSON.stringify(calls.map(function (f) { try { f(); return 'no error'; } catch (e) { return e.message; } }))
        """
        let output = try await F.run(script, root: root)
        let messages = try #require(try JSONSerialization.jsonObject(with: Data(output.text.dropFirst("Result: ".count).utf8)) as? [String])
        #expect(messages.count == 12 && !messages.contains("no error"), "\(messages)")
        let extra = [
            ScriptFileAPI.noFolderMessage, ScriptFileAPI.outsideMessage, ScriptFileAPI.pictureLimitMessage, ScriptFileAPI.hiddenNameMessage,
            ScriptFileAPI.scannedNote(path: "scan.pdf", first: 1, last: 10, of: 30), ScriptFileAPI.textlessPagesNote(path: "a.pdf", pages: [2], of: 3),
        ]
        for message in messages + extra {
            #expect(!F.scriptWords.contains { message.localizedCaseInsensitiveContains($0) } && !F.containsCJK(message), "\(message)")
        }
        #expect(F.read("a.txt", in: root) == "a\na\n")

        // A run that fails on a file function shows its message in the chat.
        do {
            _ = try await F.run("FlowDown.replaceText('a.txt', 'a', 'b')", root: root)
            Issue.record("expected the run to fail")
        } catch {
            #expect(error.localizedDescription.hasPrefix("Error: The text to replace occurs more than once in a.txt."))
        }
    }

    // MARK: Limits and edge cases

    @Test
    func `files are checked before they are read, so large files, pipes and folders are refused without reading them`() throws {
        let root = try F.makeRoot()
        defer { F.remove(root) }
        try F.sparseFile("big.txt", size: ScriptFileAPI.maxTextBytes + 1, in: root)
        try F.sparseFile("clip.mov", size: ScriptFileAPI.maxTextBytes + 1, in: root)
        try F.sparseFile("huge.png", size: ScriptFileAPI.maxPictureBytes + 1, in: root)
        let api = ScriptFileAPI(root: { root })

        let tooLarge = "big.txt is larger than 32 MB, too large to read as text."
        #expect(F.message { try api.readText(["big.txt"]) } == tooLarge)
        #expect(F.message { try api.readDocument(["big.txt"]) } == tooLarge)
        #expect(F.message { try api.replaceText(["big.txt", "x", "y"]) } == tooLarge)
        #expect(F.message { try api.readDocument(["clip.mov"]) } == ScriptFileAPI.unsupportedFormatMessage)
        #expect(F.message { try api.readImage(["clip.mov"]) } == "clip.mov is not a picture that can be read.")
        #expect(F.message { try api.readImage(["huge.png"]) } == "huge.png is larger than 32 MB, too large to attach as a picture.")
        #expect(F.message { try api.readDocument(["huge.png"]) } == "huge.png is a picture. Read it with FlowDown.readImage.")
        #expect(api.images.isEmpty)

        // A pipe is never opened, so nothing waits on it.
        let pipe = root.appendingPathComponent("pipe.txt")
        try #require(mkfifo(pipe.path, 0o644) == 0)
        let calls: [() throws -> Any] = [
            { try api.readText(["pipe.txt"]) }, { try api.readDocument(["pipe.txt"]) }, { try api.readImage(["pipe.txt"]) },
            { try api.replaceText(["pipe.txt", "a", "b"]) },
        ]
        for call in calls {
            #expect(F.message(call) == "pipe.txt is not a regular file.")
        }
        #expect(try api.listFolder([]).contains { $0["name"] as? String == "pipe.txt" })
        #expect(F.message { try api.readDocument(["missing.pdf"]) } == "Nothing exists at missing.pdf in the shared folder.")
    }

    @Test
    func `a new name that differs from an existing one only in letter case is refused, as Files does, and a case-only rename still works`() throws {
        // The check itself, against folders listed as on a device, where the volume tells letter case apart.
        let tree: [String: [String]] = ["": ["notes", "a.txt"], "notes": ["b.txt"]]
        let contents: (String) -> [String]? = { tree[$0] }
        #expect(ScriptFileAPI.caseClash(["Notes", "c.txt"], contents: contents) == "notes")
        #expect(ScriptFileAPI.caseClash(["notes", "B.txt"], contents: contents) == "notes/b.txt")
        #expect(ScriptFileAPI.caseClash(["A.TXT"], contents: contents) == "a.txt")
        #expect(ScriptFileAPI.caseClash(["notes", "b.txt"], contents: contents) == nil)
        #expect(ScriptFileAPI.caseClash(["notes", "new", "x.txt"], contents: contents) == nil)
        #expect(ScriptFileAPI.caseClash(["a.txt", "inner"], contents: contents) == nil)
        #expect(ScriptFileAPI.caseClash(["notes", "B.txt"], except: "notes/b.txt", contents: contents) == nil)
        #expect(ScriptFileAPI.caseClash(["NOTES", "b.txt"], except: "notes/b.txt", contents: contents) == "notes")

        let root = try F.makeRoot()
        defer { F.remove(root) }
        try F.write("a", to: "a.txt", in: root)
        try F.write("b", to: "notes/b.txt", in: root)
        let api = ScriptFileAPI(root: { root })
        let clash = { (name: String) in "\(name) already exists, and names in the shared folder cannot differ from it only in letter case." }
        #expect(F.message { try api.writeText(["Notes/c.txt", "x"]) } == clash("notes"))
        #expect(F.message { try api.writeText(["A.txt", "x"]) } == clash("a.txt"))
        #expect(F.message { try api.createFolder(["NOTES"]) } == clash("notes"))
        #expect(F.message { try api.createFolder(["Notes/sub"]) } == clash("notes"))
        #expect(F.message { try api.moveItem(["notes/b.txt", "A.TXT"]) } == clash("a.txt"))
        #expect(F.message { try api.moveItem(["a.txt", "NOTES/a.txt"]) } == clash("notes"))
        #expect(F.read("a.txt", in: root) == "a" && api.changedFolders.isEmpty)

        #expect(try api.moveItem(["notes/b.txt", "notes/B.txt"])["newPath"] as? String == "notes/B.txt")
        #expect(try api.moveItem(["notes", "Notes"])["newPath"] as? String == "Notes")
        #expect(try api.writeText(["a.txt", "again"])["created"] as? Bool == false)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted() == ["Notes", "a.txt"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("Notes").path) == ["B.txt"])
    }

    @Test
    func `a move that fails leaves everything as it was, a case-only rename included`() throws {
        let root = try F.makeRoot()
        defer { F.remove(root) }
        try F.write("a", to: "a.txt", in: root)
        let api = ScriptFileAPI(root: { root })
        var moves = 0
        api.moveItemAt = { source, destination in
            moves += 1
            // The second step of a case-only rename fails, after the item went to its temporary name.
            guard moves == 1 else { throw CocoaError(.fileWriteNoPermission) }
            try FileManager.default.moveItem(at: source, to: destination)
        }
        #expect(F.message { try api.moveItem(["a.txt", "A.txt"]) } == "Could not move a.txt to A.txt.")
        #expect(moves == 2)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["a.txt"])
        #expect(F.read("a.txt", in: root) == "a")

        // Folders made for the move go again, and a folder that was there before stays.
        api.moveItemAt = { _, _ in throw CocoaError(.fileWriteNoPermission) }
        #expect(F.message { try api.moveItem(["a.txt", "new/deeper/a.txt"]) } == "Could not move a.txt to new/deeper/a.txt.")
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["a.txt"])
        try FileManager.default.createDirectory(at: root.appendingPathComponent("kept"), withIntermediateDirectories: true)
        #expect(F.message { try api.moveItem(["a.txt", "kept/inner/a.txt"]) } == "Could not move a.txt to kept/inner/a.txt.")
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted() == ["a.txt", "kept"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("kept").path).isEmpty)
    }

    @Test
    func `results read the same on every launch, listings keep a fixed order, and Files hears once per changed folder after a run`() async throws {
        let root = try F.makeRoot()
        defer { F.remove(root) }
        try F.write("top", to: "top.txt", in: root)

        // Names equal but for letter case, which a device can hold side by side, keep a fixed order.
        let names = ["file10", "b.txt", "a.txt", "file9", "A.txt"]
        #expect(names.sorted(by: ScriptFileAPI.listingOrder) == ["A.txt", "a.txt", "b.txt", "file9", "file10"])
        #expect(names.reversed().sorted(by: ScriptFileAPI.listingOrder) == names.sorted(by: ScriptFileAPI.listingOrder))

        // Objects come back with their keys sorted.
        let keys = try await F.run("JSON.stringify([FlowDown.writeText('k.txt', 'x'), Object.keys(FlowDown.readText('k.txt')), Object.keys(FlowDown.listFolder('')[0])])", root: root)
        #expect(keys.text == #"Result: [{"created":true,"path":"k.txt","size":1},["endLine","nextStartLine","path","startLine","text","totalLines"],["modified","name","path","size","type"]]"#)

        // One call after the run, with every folder whose contents changed; none for a run that changed nothing.
        let log = FolderLog()
        let tool = MTFlowDownScriptTool(sharedFolder: { root }, filesDidChange: { log.add($0) })
        let script = "FlowDown.writeText('a/b/c.txt', 'x');\nFlowDown.writeText('a/b/d.txt', 'y');\nFlowDown.moveItem('top.txt', 'a/top.txt');\n'done'"
        _ = try await tool.execute(ModelToolArguments(object: ["script": script]), context: .headless)
        #expect(log.calls == [["", "a", "a/b"]])
        _ = try await tool.execute(ModelToolArguments(object: ["script": "FlowDown.listFolder('a').length"]), context: .headless)
        #expect(log.calls.count == 1)
        // A run that fails after changing something still tells Files.
        await #expect(throws: (any Error).self) {
            _ = try await tool.execute(ModelToolArguments(object: ["script": "FlowDown.deleteItem('a/b/d.txt');\nthrow new Error('later')"]), context: .headless)
        }
        #expect(log.calls == [["", "a", "a/b"], ["a/b"]])

        #if !targetEnvironment(macCatalyst)
            #expect(SharedFilesDomain.itemIdentifiers(forFolders: ["", "a/b", ""]) == [.rootContainer, NSFileProviderItemIdentifier("/a/b")])
        #endif
    }
}

/// Records the folders the tool reports after each run that changed files.
private final class FolderLog: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [[String]] = []
    var calls: [[String]] { lock.withLock { recorded } }
    func add(_ folders: [String]) { lock.withLock { recorded.append(folders) } }
}

private extension String {
    /// UTF-16, big-endian, with a byte order mark.
    var utf16BigEndianWithMark: [UInt8] {
        [0xFE, 0xFF] + utf16.flatMap { [UInt8($0 >> 8), UInt8($0 & 0xFF)] }
    }
}
