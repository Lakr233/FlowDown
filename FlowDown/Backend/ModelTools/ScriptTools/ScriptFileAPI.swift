import CoreGraphics
import Foundation
import ImageIO
import PDFKit
import ScriptRuntime
import UniformTypeIdentifiers

/// The file functions of the `FlowDown` global a `flowdown_script` run gets: list a folder, read, write and change
/// text files, move, delete and create, read a picture and read a document, all inside the shared folder (FlowDown in
/// the Files app). Paths are relative to that folder; absolute paths, `..` parts and anything that resolves outside it,
/// links included, are refused. Without a folder, as on a Mac, every function throws `noFolderMessage` and does nothing else.
///
/// Every message is fixed English, like everything else only the model reads. Pictures a run reads (`readImage`, and the
/// pages of a PDF without text) collect in `images`; they go out with the call's output, where the conversation compresses
/// them once and stores them as tool images, so later turns send the stored bytes.
final class ScriptFileAPI: @unchecked Sendable {
    static let noFolderMessage = "No shared folder is available on this device."
    static let unsupportedFormatMessage = "This file format is not supported yet."
    static let relativePathMessage = "Use a path relative to the shared folder, such as notes/a.txt, without a leading / or .. parts."
    static let outsideMessage = "This path leads outside the shared folder."
    static let rootChangeMessage = "The shared folder itself cannot be moved or deleted."
    /// Pages of a PDF without text attached per `readDocument` call.
    static let maxPDFPages = 10
    /// Room for the text of one read, measured as JSON writes it, so the result stays within the 64K characters a tool's output keeps.
    static let textBudget = ConversationReader.maxBodyBytes

    /// One path inside the shared folder: `path` as the script sees it ("" for the folder itself), `url` where it is.
    struct Location {
        let path: String
        let components: [String]
        let url: URL
        var isRoot: Bool { components.isEmpty }
        var name: String { components.last ?? "" }
        func child(_ name: String) -> String { path.isEmpty ? name : "\(path)/\(name)" }
    }

    struct LineWindow: Equatable {
        var startLine = 1
        /// Nil reads as many lines as fit.
        var lineCount: Int?
    }

    private struct TextFile {
        let text: String
        let encoding: String.Encoding
        let byteOrderMark: Bool
    }

    private enum Kind { case file, folder }

    private let resolveRoot: @Sendable () -> URL?
    private let didChange: @Sendable () -> Void
    private let lock = NSLock()
    private var resolvedRoot: URL??
    private var collected: [ModelToolOutput.Attachment] = []

    /// `root` is asked once, at the first call that needs it; nil means there is no shared folder.
    /// `didChange` runs after every call that changed something, so Files can show it.
    init(root: @escaping @Sendable () -> URL?, didChange: @escaping @Sendable () -> Void = {}) {
        resolveRoot = root
        self.didChange = didChange
    }

    /// The pictures this run read, in order.
    var images: [ModelToolOutput.Attachment] { lock.withLock { collected } }

    var rootURL: URL? {
        lock.withLock {
            if let resolvedRoot { return resolvedRoot }
            let root = resolveRoot()
            resolvedRoot = .some(root)
            return root
        }
    }

    var functions: [String: ScriptHostBlock] {
        [
            "sharedFolder": { _ in self.rootURL.map { $0.path as Any } ?? NSNull() },
            "listFolder": { call in self.respond { try self.listFolder(call.arguments) } },
            "readText": { call in self.respond { try self.readText(call.arguments) } },
            "writeText": { call in self.respond { try self.writeText(call.arguments) } },
            "replaceText": { call in self.respond { try self.replaceText(call.arguments) } },
            "moveItem": { call in self.respond { try self.moveItem(call.arguments) } },
            "deleteItem": { call in self.respond { try self.deleteItem(call.arguments) } },
            "createFolder": { call in self.respond { try self.createFolder(call.arguments) } },
            "readImage": { call in self.respond { try self.readImage(call.arguments) } },
            "readDocument": { call in self.respond { try self.readDocument(call.arguments) { call.shouldStop } } },
        ]
    }

    private func respond(_ work: () throws -> Any) -> Any? {
        do {
            return try work()
        } catch {
            return error as NSError
        }
    }

    static func failure(_ message: String) -> NSError {
        NSError(domain: "FlowDownFiles", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    // MARK: Functions

    /// `FlowDown.listFolder(path)`: the visible files and folders in `path`, the shared folder itself when it is left out.
    func listFolder(_ arguments: [Any]) throws -> [[String: Any]] {
        let root = try requireRoot()
        let location = try locate(arguments.first, in: root, allowsRoot: true)
        switch kind(of: location.url) {
        case nil: throw Self.notFound(location)
        case .file: throw Self.failure("\(location.path) is a file, not a folder.")
        case .folder: break
        }
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: location.url.path)
        } catch {
            throw Self.failure("Could not list \(Self.describe(location)).")
        }
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isPackageKey, .fileSizeKey, .contentModificationDateKey]
        return names.filter { !$0.hasPrefix(".") }
            .sorted { $0.compare($1, options: [.caseInsensitive, .numeric]) == .orderedAscending }
            .map { name in
                let values = try? location.url.appendingPathComponent(name).resourceValues(forKeys: keys)
                let isFolder = (values?.isDirectory ?? false) && !(values?.isPackage ?? false)
                var item: [String: Any] = ["name": name, "path": location.child(name), "type": isFolder ? "folder" : "file"]
                if !isFolder { item["size"] = values?.fileSize ?? 0 }
                if let modified = values?.contentModificationDate { item["modified"] = ConversationToolsShared.timestamp(modified) }
                return item
            }
    }

    /// `FlowDown.readText(path, {startLine, lineCount})`
    func readText(_ arguments: [Any]) throws -> [String: Any] {
        let root = try requireRoot()
        let location = try locate(arguments.first, in: root, allowsRoot: false)
        let options = try Options(arguments, at: 1, of: "readText", allowing: ["startLine", "lineCount"])
        let window = try options.lineWindow()
        let data = try readFile(location)
        guard let file = Self.decodeText(data) else {
            throw Self.failure("\(location.path) is not a plain text file. Read a PDF with FlowDown.readDocument and a picture with FlowDown.readImage.")
        }
        return try Self.lines(of: file.text, path: location.path, window: window)
    }

    /// `FlowDown.writeText(path, text)`: creates or overwrites a UTF-8 text file, and the folders above it when missing.
    func writeText(_ arguments: [Any]) throws -> [String: Any] {
        let root = try requireRoot()
        let location = try locate(arguments.first, in: root, allowsRoot: false)
        guard arguments.count > 1, let text = arguments[1] as? String else {
            throw Self.failure("writeText needs the text to write as a string, such as writeText('notes/a.txt', 'Hello').")
        }
        let existing = kind(of: location.url)
        if existing == .folder { throw Self.failure("\(location.path) is a folder, not a file.") }
        try createParent(of: location)
        let data = Data(text.utf8)
        do {
            try data.write(to: location.url, options: .atomic)
        } catch {
            throw Self.failure("Could not write \(location.path).")
        }
        didChange()
        return ["path": location.path, "created": existing == nil, "size": data.count]
    }

    /// `FlowDown.replaceText(path, oldText, newText)`: `oldText` must occur exactly once. A file with Windows line
    /// breaks also matches `oldText` written with plain ones, since that is how `readText` shows it.
    func replaceText(_ arguments: [Any]) throws -> [String: Any] {
        let root = try requireRoot()
        let location = try locate(arguments.first, in: root, allowsRoot: false)
        guard arguments.count > 1, let oldText = arguments[1] as? String, !oldText.isEmpty else {
            throw Self.failure("replaceText needs the text to replace as a non-empty string.")
        }
        guard arguments.count > 2, let newText = arguments[2] as? String else {
            throw Self.failure("replaceText needs the new text as a string; pass '' to remove the old text.")
        }
        let file = try readTextFile(location)
        var target = oldText
        var replacement = newText
        var ranges = file.text.ranges(of: target)
        if ranges.isEmpty, file.text.contains("\r\n"), oldText.contains("\n") {
            target = Self.windowsLineBreaks(oldText)
            replacement = Self.windowsLineBreaks(newText)
            ranges = file.text.ranges(of: target)
        }
        guard ranges.count == 1, let range = ranges.first else {
            if ranges.isEmpty {
                throw Self.failure("The text to replace was not found in \(location.path). Read the file and copy the text exactly.")
            }
            throw Self.failure("The text to replace occurs \(ranges.count) times in \(location.path). Include more of the text around it so it occurs exactly once.")
        }
        let line = file.text[..<range.lowerBound].reduce(1) { $1 == "\n" || $1 == "\r\n" ? $0 + 1 : $0 }
        var updated = file.text
        updated.replaceSubrange(range, with: replacement)
        let size = try write(updated, like: file, to: location)
        didChange()
        return ["path": location.path, "line": line, "size": size]
    }

    /// `FlowDown.moveItem(path, newPath)`: moves or renames; nothing may be at `newPath` yet, except the item itself in other letter case.
    func moveItem(_ arguments: [Any]) throws -> [String: Any] {
        let root = try requireRoot()
        let source = try locate(arguments.first, in: root, allowsRoot: true)
        let destination = try locate(arguments.count > 1 ? arguments[1] : nil, in: root, allowsRoot: true, name: "newPath")
        guard !source.isRoot else { throw Self.failure(Self.rootChangeMessage) }
        guard !destination.isRoot else { throw Self.failure("newPath must name the new file or folder, such as notes/b.txt.") }
        guard Self.exists(source.url) else { throw Self.notFound(source) }
        if destination.components.count > source.components.count, destination.components.starts(with: source.components) {
            throw Self.failure(kind(of: source.url) == .folder ? "A folder cannot be moved into itself." : "\(source.path) is a file, not a folder.")
        }
        guard destination.path != source.path else { return ["path": source.path, "newPath": destination.path] }
        let caseOnly = destination.path.lowercased() == source.path.lowercased()
        if Self.exists(destination.url), !(caseOnly && Self.sameItem(source.url, destination.url)) {
            throw Self.failure("Something already exists at \(destination.path).")
        }
        try createParent(of: destination)
        do {
            if caseOnly {
                // Through a temporary name, so a case-only rename also works where names ignore case.
                let temporary = source.url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString)")
                try FileManager.default.moveItem(at: source.url, to: temporary)
                try FileManager.default.moveItem(at: temporary, to: destination.url)
            } else {
                try FileManager.default.moveItem(at: source.url, to: destination.url)
            }
        } catch {
            throw Self.failure("Could not move \(source.path) to \(destination.path).")
        }
        didChange()
        return ["path": source.path, "newPath": destination.path]
    }

    /// `FlowDown.deleteItem(path)`: a file, or a folder with everything in it.
    func deleteItem(_ arguments: [Any]) throws -> [String: Any] {
        let root = try requireRoot()
        let location = try locate(arguments.first, in: root, allowsRoot: true)
        guard !location.isRoot else { throw Self.failure(Self.rootChangeMessage) }
        guard Self.exists(location.url) else { throw Self.notFound(location) }
        do {
            try FileManager.default.removeItem(at: location.url)
        } catch {
            throw Self.failure("Could not delete \(location.path).")
        }
        didChange()
        return ["path": location.path, "deleted": true]
    }

    /// `FlowDown.createFolder(path)`: with any missing folders above it; an existing folder is left as it is.
    func createFolder(_ arguments: [Any]) throws -> [String: Any] {
        let root = try requireRoot()
        let location = try locate(arguments.first, in: root, allowsRoot: true)
        switch kind(of: location.url) {
        case .folder:
            return ["path": location.path, "created": false]
        case .file:
            throw Self.failure("\(location.path) is a file, not a folder.")
        case nil:
            do {
                try FileManager.default.createDirectory(at: location.url, withIntermediateDirectories: true)
            } catch {
                throw Self.failure("Could not create the folder \(location.path).")
            }
            didChange()
            return ["path": location.path, "created": true]
        }
    }

    /// `FlowDown.readImage(path)`: the picture goes with this call's result as it is in the file; the conversation
    /// compresses it once when it stores it. Returns the picture's size in pixels, upright.
    func readImage(_ arguments: [Any]) throws -> [String: Any] {
        let root = try requireRoot()
        let location = try locate(arguments.first, in: root, allowsRoot: false)
        let data = try readFile(location)
        guard let picture = Self.picture(in: data) else { throw Self.failure("\(location.path) is not a picture that can be read.") }
        attach(.init(name: location.name, data: data, mimeType: picture.mimeType))
        return ["path": location.path, "width": picture.width, "height": picture.height]
    }

    /// `FlowDown.readDocument(path, {startLine, lineCount, startPage})`: the text of a PDF, plain text, Markdown or source
    /// code file, returned like `readText`. A PDF without text comes back as pictures of up to `maxPDFPages` pages.
    func readDocument(_ arguments: [Any], shouldStop: () -> Bool = { false }) throws -> [String: Any] {
        let root = try requireRoot()
        let location = try locate(arguments.first, in: root, allowsRoot: false)
        let options = try Options(arguments, at: 1, of: "readDocument", allowing: ["startLine", "lineCount", "startPage"])
        let window = try options.lineWindow()
        let startPage = try options.positiveInt("startPage") ?? 1
        let type = UTType(filenameExtension: location.url.pathExtension)
        if kind(of: location.url) == .folder, type?.conforms(to: .package) == true { throw Self.failure(Self.unsupportedFormatMessage) }
        let data = try readFile(location)
        if type?.conforms(to: .pdf) == true || data.starts(with: Array("%PDF-".utf8)) {
            return try readPDF(data, location: location, window: window, startPage: startPage, shouldStop: shouldStop)
        }
        if Self.picture(in: data) != nil { throw Self.failure("\(location.path) is a picture. Read it with FlowDown.readImage.") }
        guard Self.readsAsText(type), let file = Self.decodeText(data) else { throw Self.failure(Self.unsupportedFormatMessage) }
        return try Self.lines(of: file.text, path: location.path, window: window)
    }

    private func readPDF(_ data: Data, location: Location, window: LineWindow, startPage: Int, shouldStop: () -> Bool) throws -> [String: Any] {
        guard let document = PDFDocument(data: data) else { throw Self.failure("\(location.path) could not be opened as a PDF.") }
        guard !document.isLocked else { throw Self.failure("\(location.path) is protected with a password.") }
        let pageCount = document.pageCount
        let text = document.string ?? ""
        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            var result = try Self.lines(of: text, path: location.path, window: window)
            result["pages"] = pageCount
            return result
        }
        guard pageCount > 0 else { throw Self.failure("\(location.path) has no pages.") }
        guard startPage <= pageCount else {
            throw Self.failure("startPage \(startPage) is past the end of \(location.path), which has \(pageCount) pages.")
        }
        let lastPage = min(pageCount, startPage + Self.maxPDFPages - 1)
        var pages: [ModelToolOutput.Attachment] = []
        for number in startPage ... lastPage {
            if shouldStop() { throw ScriptConversationAPI.stoppedError }
            guard let page = document.page(at: number - 1)?.pageRef, let png = Self.render(page) else {
                throw Self.failure("Page \(number) of \(location.path) could not be drawn.")
            }
            pages.append(.init(name: "\(location.name) page \(number).png", data: png, mimeType: "image/png"))
        }
        pages.forEach(attach)
        return ["path": location.path, "pages": pageCount, "attachedPages": Array(startPage ... lastPage), "note": Self.scannedNote(first: startPage, last: lastPage, of: pageCount)]
    }

    /// What a read of a PDF without text says about the pages it attached.
    static func scannedNote(first: Int, last: Int, of count: Int) -> String {
        var note = first == last
            ? "This PDF has no text, so page \(first) of \(count) is attached to this tool result as a picture."
            : "This PDF has no text, so pages \(first) to \(last) of \(count) are attached to this tool result as pictures."
        if last < count {
            note += " At most \(maxPDFPages) pages are attached per call; call readDocument again with startPage \(last + 1) for the next ones."
        }
        return note
    }

    private func attach(_ attachment: ModelToolOutput.Attachment) {
        lock.withLock { collected.append(attachment) }
    }

    // MARK: Paths

    private func requireRoot() throws -> URL {
        guard let root = rootURL else { throw Self.failure(Self.noFolderMessage) }
        return root
    }

    /// Checks a path the script passed and finds it inside `root`. Every part of it that exists is resolved, links
    /// included, and must stay inside the folder; parts that do not exist yet cannot lead anywhere else.
    func locate(_ value: Any?, in root: URL, allowsRoot: Bool, name: String = "path") throws -> Location {
        let raw: String
        switch value {
        case nil, is NSNull: raw = ""
        case let text as String: raw = text
        default: throw Self.failure("\(name) must be a string, such as 'notes/a.txt'.")
        }
        guard !raw.hasPrefix("/"), raw != "~", !raw.hasPrefix("~/"), !raw.contains("\0") else { throw Self.failure(Self.relativePathMessage) }
        let components = raw.split(separator: "/", omittingEmptySubsequences: true).map(String.init).filter { $0 != "." }
        guard !components.contains("..") else { throw Self.failure(Self.relativePathMessage) }
        guard allowsRoot || !components.isEmpty else {
            throw Self.failure("\(name) must name a file inside the shared folder, such as 'notes/a.txt'.")
        }
        guard let realRoot = Self.realPath(root.path) else { throw Self.failure(Self.noFolderMessage) }
        var current = realRoot
        for component in components {
            let next = (current as NSString).appendingPathComponent(component)
            var info = stat()
            guard lstat(next, &info) == 0 else { break }
            guard let real = Self.realPath(next), real == realRoot || real.hasPrefix(realRoot + "/") else { throw Self.failure(Self.outsideMessage) }
            current = real
        }
        let url = components.reduce(root) { $0.appendingPathComponent($1) }
        return Location(path: components.joined(separator: "/"), components: components, url: url)
    }

    static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private static func describe(_ location: Location) -> String {
        location.isRoot ? "the shared folder" : location.path
    }

    private static func notFound(_ location: Location) -> NSError {
        failure("Nothing exists at \(describe(location)) in the shared folder.")
    }

    /// Whether anything is at `url`, a link that leads nowhere included.
    private static func exists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
    }

    private static func sameItem(_ first: URL, _ second: URL) -> Bool {
        let key: Set<URLResourceKey> = [.fileResourceIdentifierKey]
        guard let a = (try? first.resourceValues(forKeys: key))?.fileResourceIdentifier as? NSObject,
              let b = (try? second.resourceValues(forKeys: key))?.fileResourceIdentifier as? NSObject
        else { return false }
        return a.isEqual(b)
    }

    private func kind(of url: URL) -> Kind? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return nil }
        return isDirectory.boolValue ? .folder : .file
    }

    private func createParent(of location: Location) throws {
        let parent = location.url.deletingLastPathComponent()
        let parentPath = location.components.dropLast().joined(separator: "/")
        switch kind(of: parent) {
        case .folder: return
        case .file: throw Self.failure("\(parentPath) is a file, not a folder.")
        case nil:
            do {
                try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            } catch {
                throw Self.failure("Could not create the folder \(parentPath).")
            }
        }
    }

    // MARK: Reading and writing

    private func readFile(_ location: Location) throws -> Data {
        switch kind(of: location.url) {
        case nil: throw Self.notFound(location)
        case .folder: throw Self.failure("\(location.path) is a folder, not a file.")
        case .file: break
        }
        do {
            return try Data(contentsOf: location.url)
        } catch {
            throw Self.failure("Could not read \(location.path).")
        }
    }

    private func readTextFile(_ location: Location) throws -> TextFile {
        guard let file = Self.decodeText(try readFile(location)) else {
            throw Self.failure("\(location.path) is not a plain text file.")
        }
        return file
    }

    /// Writes `text` back the way `file` was stored: UTF-8 with or without a byte order mark, or UTF-16.
    private func write(_ text: String, like file: TextFile, to location: Location) throws -> Int {
        var data = file.encoding == .utf8 ? Data(text.utf8) : (text.data(using: file.encoding) ?? Data(text.utf8))
        if file.encoding == .utf8, file.byteOrderMark { data.insert(contentsOf: [0xEF, 0xBB, 0xBF], at: 0) }
        do {
            try data.write(to: location.url, options: .atomic)
        } catch {
            throw Self.failure("Could not write \(location.path).")
        }
        return data.count
    }

    /// UTF-8 text without NUL characters, or UTF-16 text that starts with a byte order mark.
    private static func decodeText(_ data: Data) -> TextFile? {
        if data.starts(with: [0xEF, 0xBB, 0xBF]) {
            return String(data: data.dropFirst(3), encoding: .utf8).map { TextFile(text: $0, encoding: .utf8, byteOrderMark: true) }
        }
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            return String(data: data, encoding: .utf16).map { TextFile(text: $0, encoding: .utf16, byteOrderMark: true) }
        }
        guard let text = String(data: data, encoding: .utf8), !text.contains("\0") else { return nil }
        return TextFile(text: text, encoding: .utf8, byteOrderMark: false)
    }

    /// Types `readDocument` reads as text: plain text, Markdown, source code and other text, but not rich text, and
    /// files whose type is unknown, which are read as text only when they decode as text.
    private static func readsAsText(_ type: UTType?) -> Bool {
        guard let type, !type.isDynamic else { return true }
        return type.conforms(to: .text) && !type.conforms(to: .rtf) && !type.conforms(to: .rtfd)
    }

    private static func windowsLineBreaks(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n", with: "\r\n")
    }

    /// Lines `[startLine, startLine + lineCount)` of `text`, counted from 1 and joined with plain line breaks, cut short
    /// before they would take more than `textBudget` as JSON. A line too long on its own comes back cut, with a note.
    static func lines(of text: String, path: String, window: LineWindow) throws -> [String: Any] {
        var lines = text.split(omittingEmptySubsequences: false) { $0 == "\n" || $0 == "\r\n" }
        if lines.last?.isEmpty == true { lines.removeLast() }
        let total = lines.count
        guard total > 0 else {
            return ["path": path, "text": "", "startLine": 1, "endLine": 0, "totalLines": 0, "nextStartLine": NSNull()]
        }
        guard window.startLine <= total else {
            throw failure("startLine \(window.startLine) is past the end of \(path), which has \(total) lines.")
        }
        let first = window.startLine - 1
        let end = window.lineCount.map { first + min($0, total - first) } ?? total
        var kept: [Substring] = []
        var bytes = 0
        var note: String?
        for index in first ..< end {
            let line = lines[index]
            let size = line.reduce(kept.isEmpty ? 0 : 2) { $0 + ConversationReader.jsonSize(of: $1) }
            if bytes + size > textBudget {
                if kept.isEmpty {
                    kept.append(Substring(ConversationReader.slice(String(line), offset: 0, maxCharacters: .max, maxBytes: textBudget).text))
                    note = "Line \(index + 1) is too long to show whole, so only its start is included."
                }
                break
            }
            kept.append(line)
            bytes += size
        }
        let endLine = first + kept.count
        var result: [String: Any] = [
            "path": path, "text": kept.joined(separator: "\n"), "startLine": window.startLine, "endLine": endLine, "totalLines": total,
            "nextStartLine": endLine < total ? endLine + 1 : NSNull(),
        ]
        if let note { result["note"] = note }
        return result
    }

    // MARK: Pictures

    /// A picture ImageIO can read: its MIME type and its upright size in pixels.
    private static func picture(in data: Data) -> (mimeType: String?, width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0,
              let rawType = CGImageSourceGetType(source), let type = UTType(rawType as String), type.conforms(to: .image),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0
        else { return nil }
        let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        let turned = (5 ... 8).contains(orientation)
        return (type.preferredMIMEType, turned ? height : width, turned ? width : height)
    }

    /// One PDF page on white, upright, `ImageAttachmentProcessor.maxPixelSize` on its long side, as a PNG: lossless,
    /// so storing it as a tool image compresses it only once.
    static func render(_ page: CGPDFPage) -> Data? {
        let box = page.getBoxRect(.cropBox)
        guard box.width > 0, box.height > 0, let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let quarterTurns = ((Int(page.rotationAngle) % 360 + 360) % 360) / 90
        let size = quarterTurns % 2 == 1 ? CGSize(width: box.height, height: box.width) : box.size
        let scale = CGFloat(ImageAttachmentProcessor.maxPixelSize) / max(size.width, size.height)
        let width = max(1, Int((size.width * scale).rounded()))
        let height = max(1, Int((size.height * scale).rounded()))
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue,
        ) else { return nil }
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.interpolationQuality = .high
        context.scaleBy(x: CGFloat(width) / size.width, y: CGFloat(height) / size.height)
        context.concatenate(page.getDrawingTransform(.cropBox, rect: CGRect(origin: .zero, size: size), rotate: 0, preserveAspectRatio: true))
        context.clip(to: box)
        context.drawPDFPage(page)
        guard let image = context.makeImage() else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }

    // MARK: Options

    /// The options object a function takes after its path; unknown names are refused so a typo does not pass silently.
    struct Options {
        let function: String
        let values: [String: Any]

        init(_ arguments: [Any], at index: Int, of function: String, allowing allowed: [String]) throws {
            self.function = function
            let raw = index < arguments.count ? arguments[index] : NSNull()
            if raw is NSNull {
                values = [:]
                return
            }
            let names = allowed.joined(separator: ", ")
            guard let object = raw as? [String: Any] else {
                throw ScriptFileAPI.failure("The options of \(function) must be an object with any of: \(names).")
            }
            if let unknown = object.keys.sorted().first(where: { !allowed.contains($0) }) {
                throw ScriptFileAPI.failure("\(function) has no option \"\(unknown)\". Use any of: \(names).")
            }
            values = object.filter { !($0.value is NSNull) }
        }

        /// A whole number of 1 or more; one beyond `Int` counts as `Int.max`.
        func positiveInt(_ key: String) throws -> Int? {
            guard let value = values[key] else { return nil }
            guard let number = ModelToolArguments.extractSaturatingInt(value), number >= 1 else {
                throw ScriptFileAPI.failure("\(key) must be a whole number of 1 or more.")
            }
            return number
        }

        func lineWindow() throws -> LineWindow {
            try LineWindow(startLine: positiveInt("startLine") ?? 1, lineCount: positiveInt("lineCount"))
        }
    }
}
