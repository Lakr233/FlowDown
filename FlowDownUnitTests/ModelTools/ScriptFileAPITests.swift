@testable import FlowDown
import Foundation
import ImageIO
import PDFKit
import ScriptRuntime
import Testing
import UIKit
import UniformTypeIdentifiers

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

    static func pixelSize(of data: Data) -> CGSize? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue
        else { return nil }
        return CGSize(width: width, height: height)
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
        let changes = ChangeCounter()
        let api = ScriptFileAPI(root: { root }, didChange: { changes.add() })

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
        #expect(changes.value == 4)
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
        #expect(wide["note"] as? String == "Line 1 is too long to show whole, so only its start is included.")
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
        #expect(F.message { try api.replaceText(["a.txt", "paragraph", "x"]) } == "The text to replace occurs 4 times in a.txt. Include more of the text around it so it occurs exactly once.")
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
            ("delete", { try api.deleteItem(["away"]) }),
            ("delete inside", { try api.deleteItem(["away/secret.txt"]) }),
            ("create", { try api.createFolder(["away/sub"]) }),
            ("image", { try api.readImage(["away/photo.png"]) }),
            ("document", { try api.readDocument(["away/secret.txt"]) }),
            ("dangling", { try api.writeText(["dangling", "x"]) }),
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
        #expect(api.images.isEmpty)

        for path in ["letter.docx", "budget.xlsx", "old.doc", "styled.rtf", "blob.bin"] {
            #expect(F.message { try api.readDocument([path]) } == ScriptFileAPI.unsupportedFormatMessage, "\(path)")
        }
        #expect(ScriptFileAPI.unsupportedFormatMessage == "This file format is not supported yet.")
        #expect(F.message { try api.readDocument(["photo.png"]) } == "photo.png is a picture. Read it with FlowDown.readImage.")
        #expect(F.message { try api.readDocument(["report.pdf", ["pages": 1]]) } == "readDocument has no option \"pages\". Use any of: startLine, lineCount, startPage.")
        #expect(api.images.isEmpty)
    }

    @Test
    func `a PDF without text comes back as pictures of at most ten pages at a time, upright and 2048 pixels on the long side`() async throws {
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
        #expect(first["note"] as? String == "This PDF has no text, so pages 1 to 10 of 12 are attached to this tool result as pictures. At most 10 pages are attached per call; call readDocument again with startPage 11 for the next ones.")
        #expect(api.images.count == 10 && api.images.allSatisfy { $0.mimeType == "image/png" && ImageAttachmentProcessor.sendableMimeType(of: $0.data) == "image/png" })
        #expect(api.images.map(\.name) == (1 ... 10).map { "scan.pdf page \($0).png" })
        #expect(api.images.compactMap { F.pixelSize(of: $0.data) } == Array(repeating: portrait, count: 10))
        #expect(Set(api.images.map(\.data)).count == 10)

        let rest = try api.readDocument(["scan.pdf", ["startPage": 11]])
        #expect(rest["attachedPages"] as? [Int] == [11, 12] && api.images.count == 12)
        #expect(rest["note"] as? String == "This PDF has no text, so pages 11 to 12 of 12 are attached to this tool result as pictures.")
        #expect(F.message { try api.readDocument(["scan.pdf", ["startPage": 13]]) } == "startPage 13 is past the end of scan.pdf, which has 12 pages.")

        let turned = try api.readDocument(["turned.pdf"])
        #expect(turned["note"] as? String == "This PDF has no text, so page 1 of 1 is attached to this tool result as a picture.")
        #expect(api.images.last.flatMap { F.pixelSize(of: $0.data) } == landscape)

        // Stored as a tool image, a page is compressed once and keeps its size, already within 2048 on the long side.
        let page = try #require(api.images.first?.data)
        let stored = try #require(ImageAttachmentProcessor.process(data: page))
        #expect(stored.pixelSize == portrait && ImageAttachmentProcessor.isSendableAsStored(stored.data))

        let output = try await F.run("FlowDown.readDocument('scan.pdf', {startPage: 11}).note", root: root)
        #expect(output.images.count == 2 && output.text == "Result: \(ScriptFileAPI.scannedNote(first: 11, last: 12, of: 12))")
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
        #expect(description.contains("Word documents, spreadsheets and other formats are not supported yet.") && description.contains("on a Mac every one of them throws"))
        #expect(!description.contains("\u{00B7}") && !description.contains("\u{2022}") && !F.containsCJK(description.replacingOccurrences(of: "\u{6D6E}\u{671B}", with: "")))

        let example = try #require(description.components(separatedBy: "\n").first { $0.hasPrefix("FlowDown.writeText(") })
        #expect(example == #"FlowDown.writeText('notes/plan.md', ['# Plan', '', "- Call Sam's office", '- Say "hi"'].join('\n'));"#)
        let output = try await F.run(example, root: root)
        #expect(output.text.hasPrefix("Result: {"))
        #expect(F.read("notes/plan.md", in: root) == "# Plan\n\n- Call Sam's office\n- Say \"hi\"")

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
        for message in messages + [ScriptFileAPI.noFolderMessage, ScriptFileAPI.outsideMessage, ScriptFileAPI.scannedNote(first: 1, last: 10, of: 30)] {
            #expect(!F.scriptWords.contains { message.localizedCaseInsensitiveContains($0) } && !F.containsCJK(message), "\(message)")
        }
        #expect(F.read("a.txt", in: root) == "a\na\n")

        // A run that fails on a file function shows its message in the chat.
        do {
            _ = try await F.run("FlowDown.replaceText('a.txt', 'a', 'b')", root: root)
            Issue.record("expected the run to fail")
        } catch {
            #expect(error.localizedDescription.hasPrefix("Error: The text to replace occurs 2 times in a.txt."))
        }
    }
}

/// Counts the changes a file function reports, from the script's thread.
private final class ChangeCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func add() { lock.withLock { count += 1 } }
}

private extension String {
    /// UTF-16, big-endian, with a byte order mark.
    var utf16BigEndianWithMark: [UInt8] {
        [0xFE, 0xFF] + utf16.flatMap { [UInt8($0 >> 8), UInt8($0 & 0xFF)] }
    }
}
