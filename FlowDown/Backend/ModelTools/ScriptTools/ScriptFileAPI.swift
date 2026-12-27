import CoreGraphics
import Foundation
import ImageIO
import PDFKit
import ScriptRuntime
import UniformTypeIdentifiers

/// Thread-safe per-run collector for pictures and notes shared across `FlowDown.*` (shared folder)
/// and `Chat.*` (conversation folder) file APIs so both enforce one combined picture limit and
/// keep images and notes in call order.
final class ScriptFileRunState: @unchecked Sendable {
    /// Pictures one run attaches, those of `readImage` and the pages of PDFs without text together.
    static let maxPicturesPerRun = 10
    static let pictureLimitMessage = "At most \(maxPicturesPerRun) pictures can be attached per run. Read the others in another run."

    private struct CachedLinesEntry {
        let key: TextFileCacheKey
        let lines: [String]
    }

    private struct TextFileCacheKey: Equatable, Sendable {
        let path: String
        let dev: dev_t
        let ino: ino_t
        let size: off_t
        let mtimeSec: Int
        let mtimeNsec: Int

        init?(url: URL) {
            var info = stat()
            guard stat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
            path = url.standardizedFileURL.path
            dev = info.st_dev
            ino = info.st_ino
            size = info.st_size
            mtimeSec = info.st_mtimespec.tv_sec
            mtimeNsec = info.st_mtimespec.tv_nsec
        }
    }

    private let lock = NSLock()
    private var collectedImages: [ModelToolOutput.Attachment] = []
    private var collectedNotes: [String] = []
    private var cachedTextFiles: [CachedLinesEntry] = []

    func cachedLines(for url: URL) -> [String]? {
        guard let key = TextFileCacheKey(url: url) else { return nil }
        return lock.withLock {
            cachedTextFiles.first(where: { $0.key == key })?.lines
        }
    }

    func storeCachedLines(_ lines: [String], for url: URL) {
        guard let key = TextFileCacheKey(url: url) else { return }
        lock.withLock {
            cachedTextFiles.removeAll { $0.key.path == key.path }
            cachedTextFiles.append(CachedLinesEntry(key: key, lines: lines))
            if cachedTextFiles.count > 4 {
                cachedTextFiles.removeFirst(cachedTextFiles.count - 4)
            }
        }
    }

    func invalidateCachedLines(for url: URL) {
        let normalized = url.standardizedFileURL.path
        lock.withLock {
            cachedTextFiles.removeAll { $0.key.path == normalized }
        }
    }

    /// The pictures this run read, in order.
    var images: [ModelToolOutput.Attachment] { lock.withLock { collectedImages } }

    /// What the model should know about this run's reads beyond what the script returns, in order, each once.
    var notes: [String] { lock.withLock { collectedNotes } }

    func attach(_ attachments: [ModelToolOutput.Attachment]) {
        lock.withLock { collectedImages.append(contentsOf: attachments) }
    }

    /// How many more pictures this run may attach; throws, and notes it, when it may attach none.
    @discardableResult
    func reservePictureRoom(forPath path: String) throws -> Int {
        let room = Self.maxPicturesPerRun - lock.withLock { collectedImages.count }
        guard room > 0 else {
            addNote("\(path) was not attached. \(Self.pictureLimitMessage)")
            throw ScriptFileAPI.failure(Self.pictureLimitMessage)
        }
        return room
    }

    func addNote(_ note: String) {
        lock.withLock {
            if !collectedNotes.contains(note) { collectedNotes.append(note) }
        }
    }

    /// Keeps the note of a read's result for the output's text, then hands the result back.
    @discardableResult
    func remember(_ result: [String: Any]) -> [String: Any] {
        if let note = result["note"] as? String { addNote(note) }
        return result
    }
}

/// The file functions of the `FlowDown` global a `flowdown_script` run gets: list a folder, read, write and change
/// text files, move, delete and create, read a picture and read a document, all inside the shared folder (FlowDown in
/// the Files app). Paths are relative to that folder; absolute paths, `..` parts and anything that resolves outside it,
/// links included, are refused, and so are names that start with a dot, which Files hides. Without a folder, as on a
/// Mac, every function throws `noFolderMessage` and does nothing else.
///
/// Every message is fixed English, like everything else only the model reads. Pictures a run reads (`readImage`, and the
/// pages of a PDF without text) collect in `runState.images`, at most `maxPicturesPerRun` of them; they go out with the
/// call's output, where the conversation compresses them once and stores them as tool images, so later turns send the
/// stored bytes. What the model should know about them, such as pages left for another run, collects in `runState.notes`,
/// which go into the output's text. The folders a run changed collect in `changedFolders`, so Files is told once per
/// folder afterwards.
final class ScriptFileAPI: @unchecked Sendable {
    static let errorDomain = "FlowDownFiles"
    static let noFolderMessage = "No shared folder is available on this device."
    static let unsupportedFormatMessage = "This file format is not supported yet."
    static let relativePathMessage = Scope.sharedFolder.relativePathMessage
    static let outsideMessage = Scope.sharedFolder.outsideMessage
    static let hiddenNameMessage = Scope.sharedFolder.hiddenNameMessage
    static let rootChangeMessage = "The shared folder itself cannot be moved or deleted."
    /// Pictures one run attaches, those of `readImage` and the pages of PDFs without text together.
    static let maxPicturesPerRun = ScriptFileRunState.maxPicturesPerRun
    static let pictureLimitMessage = ScriptFileRunState.pictureLimitMessage
    /// The largest file the text functions read; a larger one is refused before anything of it is read.
    static let maxTextBytes = 32 * 1024 * 1024
    /// The largest file `readImage` attaches.
    static let maxPictureBytes = 32 * 1024 * 1024
    /// The most pixels `readImage` attaches, more than phone cameras and panoramas take. Checked on the size the
    /// picture's header gives, so a larger picture is refused before any of it is decoded.
    static let maxPicturePixels = 100_000_000
    /// Room for the text of one read, measured as JSON writes it, so the result stays within the 64K characters a tool's output keeps.
    static let textBudget = ConversationReader.maxBodyBytes

    /// Wording scope shared between the shared folder (`FlowDown.*`) and the conversation folder (`Chat.*`).
    struct Scope: Sendable, Equatable {
        let folderLabel: String
        let apiPrefix: String
        let noFolderMessage: String

        static let sharedFolder = Scope(
            folderLabel: "shared folder",
            apiPrefix: "FlowDown",
            noFolderMessage: ScriptFileAPI.noFolderMessage,
        )

        static let conversationFolder = Scope(
            folderLabel: "conversation folder",
            apiPrefix: "Chat",
            noFolderMessage: "No conversation folder is available.",
        )

        var relativePathMessage: String {
            "Use a path relative to the \(folderLabel), such as notes/a.txt, without a leading / or .. parts."
        }

        var outsideMessage: String {
            "This path leads outside the \(folderLabel)."
        }

        var hiddenNameMessage: String {
            "Names that start with a dot are hidden in the Files app, so they cannot be used in the \(folderLabel)."
        }

        func emptyFilePathMessage(name: String) -> String {
            "\(name) must name a file inside the \(folderLabel), such as 'notes/a.txt'."
        }

        func describe(_ location: Location) -> String {
            location.isRoot ? "the \(folderLabel)" : location.path
        }

        func notFound(_ location: Location) -> NSError {
            ScriptFileAPI.failure("Nothing exists at \(describe(location)) in the \(folderLabel).")
        }

        func notPlainText(_ location: Location) -> NSError {
            ScriptFileAPI.failure("\(location.path) is not a plain text file. Read a PDF with \(apiPrefix).readDocument and a picture with \(apiPrefix).readImage.")
        }

        func isPictureUseReadImage(_ location: Location) -> NSError {
            ScriptFileAPI.failure("\(location.path) is a picture. Read it with \(apiPrefix).readImage.")
        }
    }

    /// One path inside a root folder: `path` as the script sees it ("" for the folder itself), `url` where it is.
    struct Location {
        let path: String
        let components: [String]
        let url: URL
        var isRoot: Bool { components.isEmpty }
        var name: String { components.last ?? "" }
        /// The folder the item is in, as a path ("" for the root folder).
        var parentPath: String { components.dropLast().joined(separator: "/") }
        func child(_ name: String) -> String { path.isEmpty ? name : "\(path)/\(name)" }
    }

    struct LineWindow: Equatable {
        var startLine = 1
        /// Nil reads as many lines as fit.
        var lineCount: Int?
    }

    struct TextFile {
        let text: String
        let encoding: String.Encoding
        let byteOrderMark: Bool
    }

    enum Kind { case file, folder }

    private let resolveRoot: @Sendable () -> URL?
    let runState: ScriptFileRunState
    private let lock = NSLock()
    private var resolvedRoot: URL??
    private var changed: Set<String> = []
    /// Moves one item; tests replace it to make a move fail.
    var moveItemAt: (URL, URL) throws -> Void = { try FileManager.default.moveItem(at: $0, to: $1) }

    /// `root` is asked once, at the first call that needs it; nil means there is no shared folder.
    init(root: @escaping @Sendable () -> URL?, runState: ScriptFileRunState = ScriptFileRunState()) {
        resolveRoot = root
        self.runState = runState
    }

    /// The pictures this run read, in order.
    var images: [ModelToolOutput.Attachment] { runState.images }

    /// What the model should know about this run's reads beyond what the script returns, in order, each once.
    var notes: [String] { runState.notes }

    /// The folders whose contents this run changed, as paths ("" for the shared folder), sorted.
    var changedFolders: [String] { lock.withLock { changed.sorted() } }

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
        NSError(domain: errorDomain, code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    // MARK: Functions

    /// `FlowDown.listFolder(path)`: the visible files and folders in `path`, the shared folder itself when it is left out.
    /// A link is listed as what it leads to when that is inside the folder, and as a link otherwise.
    func listFolder(_ arguments: [Any]) throws -> [[String: Any]] {
        let root = try requireRoot()
        let location = try locate(arguments.first, in: root, allowsRoot: true)
        switch Self.kind(of: location.url) {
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
        let realRoot = Self.realPath(root.path)
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isPackageKey, .fileSizeKey, .contentModificationDateKey]
        return names.filter { !Self.isHidden($0) }
            .sorted(by: Self.listingOrder)
            .map { name in
                var item: [String: Any] = ["name": name, "path": location.child(name)]
                var target = location.url.appendingPathComponent(name)
                if Self.isLink(target) {
                    guard let realRoot, let real = Self.realPath(target.path), Self.isInside(real, realRoot) else {
                        item["type"] = "link"
                        return item
                    }
                    target = URL(fileURLWithPath: real)
                }
                let values = try? target.resourceValues(forKeys: keys)
                let isFolder = (values?.isDirectory ?? false) && !(values?.isPackage ?? false)
                item["type"] = isFolder ? "folder" : "file"
                if !isFolder { item["size"] = values?.fileSize ?? 0 }
                if let modified = values?.contentModificationDate { item["modified"] = ConversationToolsShared.timestamp(modified) }
                return item
            }
    }

    /// Names as Files sorts them, numbers by value and letter case aside; names equal that way keep a fixed order.
    static func listingOrder(_ first: String, _ second: String) -> Bool {
        let order = first.compare(second, options: [.caseInsensitive, .numeric])
        return order == .orderedSame ? first < second : order == .orderedAscending
    }

    /// `FlowDown.readText(path, {startLine, lineCount})`
    func readText(_ arguments: [Any]) throws -> [String: Any] {
        let root = try requireRoot()
        let location = try locate(arguments.first, in: root, allowsRoot: false)
        let options = try Options(arguments, at: 1, of: "readText", allowing: ["startLine", "lineCount"])
        let window = try options.lineWindow()
        let lines = try Self.readLinesAt(location.url, location: location, scope: .sharedFolder, runState: runState)
        return runState.remember(try Self.lines(ofLines: lines, path: location.path, window: window))
    }

    /// `FlowDown.writeText(path, text)`: creates or overwrites a UTF-8 text file, and the folders above it when missing.
    func writeText(_ arguments: [Any]) throws -> [String: Any] {
        let root = try requireRoot()
        let location = try locate(arguments.first, in: root, allowsRoot: false)
        guard arguments.count > 1, let text = arguments[1] as? String else {
            throw Self.failure("writeText needs the text to write as a string, such as writeText('notes/a.txt', 'Hello').")
        }
        try refuseCaseClash(location, in: root)
        let existing = Self.kind(of: location.url)
        if existing == .folder { throw Self.failure("\(location.path) is a folder, not a file.") }
        try createParent(of: location)
        let data = Data(text.utf8)
        do {
            try data.write(to: location.url, options: .atomic)
        } catch {
            throw Self.failure("Could not write \(location.path).")
        }
        runState.invalidateCachedLines(for: location.url)
        markChanged(location.parentPath)
        return ["path": location.path, "created": existing == nil, "size": data.count]
    }

    /// `FlowDown.replaceText(path, oldText, newText)`: `oldText` must occur exactly once, overlapping occurrences
    /// counted. A file with Windows line breaks also matches `oldText` written with plain ones, since that is how
    /// `readText` shows it, and both forms count together. The search stops at the second match, which already breaks
    /// the rule, so a short text that occurs everywhere in a large file is refused right away.
    func replaceText(_ arguments: [Any]) throws -> [String: Any] {
        let root = try requireRoot()
        let location = try locate(arguments.first, in: root, allowsRoot: false)
        guard arguments.count > 1, let oldText = arguments[1] as? String, !oldText.isEmpty else {
            throw Self.failure("replaceText needs the text to replace as a non-empty string.")
        }
        guard arguments.count > 2, let newText = arguments[2] as? String else {
            throw Self.failure("replaceText needs the new text as a string; pass '' to remove the old text.")
        }
        let file = try Self.readTextFileAt(location.url, location: location, scope: .sharedFolder)
        var forms = [(target: oldText, replacement: newText)]
        if oldText.contains("\n"), file.text.contains("\r\n") {
            let windows = (target: Self.windowsLineBreaks(oldText), replacement: Self.windowsLineBreaks(newText))
            if windows.target != oldText { forms.append(windows) }
        }
        var matches: [(range: Range<String.Index>, replacement: String)] = []
        for form in forms {
            for range in Self.occurrences(of: form.target, in: file.text, limit: 2) where matches.count < 2 && !matches.contains(where: { $0.range == range }) {
                matches.append((range, form.replacement))
            }
        }
        guard matches.count == 1, let match = matches.first else {
            if matches.isEmpty {
                throw Self.failure("The text to replace was not found in \(location.path). Read the file and copy the text exactly.")
            }
            throw Self.failure("The text to replace occurs more than once in \(location.path). Include more of the text around it so it occurs exactly once.")
        }
        let line = file.text[..<match.range.lowerBound].reduce(1) { $1 == "\n" || $1 == "\r\n" ? $0 + 1 : $0 }
        var updated = file.text
        updated.replaceSubrange(match.range, with: match.replacement)
        let size = try write(updated, like: file, to: location)
        runState.invalidateCachedLines(for: location.url)
        markChanged(location.parentPath)
        return ["path": location.path, "line": line, "size": size]
    }

    /// The first `limit` ranges where `target` occurs in `text`, overlapping ones included, so "aa" occurs twice in "aaa".
    static func occurrences(of target: String, in text: String, limit: Int = .max) -> [Range<String.Index>] {
        var found: [Range<String.Index>] = []
        var start = text.startIndex
        while found.count < limit, start < text.endIndex, let range = text[start...].firstRange(of: target) {
            found.append(range)
            start = text.index(after: range.lowerBound)
        }
        return found
    }

    /// `FlowDown.moveItem(path, newPath)`: moves or renames; nothing may be at `newPath` yet, except the item itself in
    /// other letter case. A link is moved itself, never what it leads to. A move that fails leaves everything as it was.
    func moveItem(_ arguments: [Any]) throws -> [String: Any] {
        let root = try requireRoot()
        let source = try locate(arguments.first, in: root, allowsRoot: true, followsLeaf: false)
        let destination = try locate(arguments.count > 1 ? arguments[1] : nil, in: root, allowsRoot: true, name: "newPath", followsLeaf: false)
        guard !source.isRoot else { throw Self.failure(Self.rootChangeMessage) }
        guard !destination.isRoot else { throw Self.failure("newPath must name the new file or folder, such as notes/b.txt.") }
        guard Self.exists(source.url) else { throw Self.notFound(source) }
        if destination.components.count > source.components.count, destination.components.starts(with: source.components) {
            throw Self.failure(Self.kind(of: source.url) == .folder ? "A folder cannot be moved into itself." : "\(source.path) is a file, not a folder.")
        }
        guard destination.path != source.path else { return ["path": source.path, "newPath": destination.path] }
        try refuseCaseClash(destination, in: root, except: source.path)
        let caseOnly = destination.path.lowercased() == source.path.lowercased()
        if Self.exists(destination.url), !(caseOnly && Self.sameItem(source.url, destination.url)) {
            throw Self.failure("Something already exists at \(destination.path).")
        }
        let created = try createParent(of: destination)
        var parked: URL?
        do {
            if caseOnly {
                // Through a temporary name, so a case-only rename also works where names ignore case.
                let temporary = source.url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString)")
                try moveItemAt(source.url, temporary)
                parked = temporary
                try moveItemAt(temporary, destination.url)
                parked = nil
            } else {
                try moveItemAt(source.url, destination.url)
            }
        } catch {
            if let parked { try? FileManager.default.moveItem(at: parked, to: source.url) }
            // Only empty folders go, so nothing that was there before is lost.
            for folder in created.reversed() {
                _ = rmdir(folder.path)
            }
            throw Self.failure("Could not move \(source.path) to \(destination.path).")
        }
        markChanged(source.parentPath)
        markChanged(destination.parentPath)
        return ["path": source.path, "newPath": destination.path]
    }

    /// `FlowDown.deleteItem(path)`: a file, a link (never what it leads to), or a folder with everything in it.
    func deleteItem(_ arguments: [Any]) throws -> [String: Any] {
        let root = try requireRoot()
        let location = try locate(arguments.first, in: root, allowsRoot: true, followsLeaf: false)
        guard !location.isRoot else { throw Self.failure(Self.rootChangeMessage) }
        guard Self.exists(location.url) else { throw Self.notFound(location) }
        do {
            try FileManager.default.removeItem(at: location.url)
        } catch {
            throw Self.failure("Could not delete \(location.path).")
        }
        markChanged(location.parentPath)
        return ["path": location.path, "deleted": true]
    }

    /// `FlowDown.createFolder(path)`: with any missing folders above it; an existing folder is left as it is.
    func createFolder(_ arguments: [Any]) throws -> [String: Any] {
        let root = try requireRoot()
        let location = try locate(arguments.first, in: root, allowsRoot: true)
        try refuseCaseClash(location, in: root)
        switch Self.kind(of: location.url) {
        case .folder:
            return ["path": location.path, "created": false]
        case .file:
            throw Self.failure("\(location.path) is a file, not a folder.")
        case nil:
            try makeFolders(location.components, at: location.url)
            return ["path": location.path, "created": true]
        }
    }

    /// `FlowDown.readImage(path)`: the picture goes with this call's result as it is in the file; the conversation
    /// compresses it once when it stores it. Returns the picture's size in pixels, upright.
    func readImage(_ arguments: [Any]) throws -> [String: Any] {
        let root = try requireRoot()
        let location = try locate(arguments.first, in: root, allowsRoot: false)
        return try Self.readImageAt(location.url, location: location, scope: .sharedFolder, runState: runState)
    }

    static func readImageAt(
        _ url: URL,
        location: Location,
        scope: Scope,
        runState: ScriptFileRunState,
    ) throws -> [String: Any] {
        let size = try regularFileSize(at: url, location: location, scope: scope)
        let notPicture = failure("\(location.path) is not a picture that can be read.")
        if let type = UTType(filenameExtension: location.url.pathExtension), !type.isDynamic, !type.conforms(to: .image) { throw notPicture }
        try runState.reservePictureRoom(forPath: location.path)
        guard size <= maxPictureBytes else {
            throw failure("\(location.path) is larger than \(megabytes(maxPictureBytes)), too large to attach as a picture.")
        }
        let data = try readData(at: url, location: location, mapped: false)
        guard let picture = picture(in: data) else { throw notPicture }
        guard picture.width * picture.height <= maxPicturePixels else {
            throw failure("\(location.path) is \(picture.width) by \(picture.height) pixels, too large to attach as a picture.")
        }
        guard decodes(data) else {
            throw failure("\(location.path) could not be decoded as a picture. The file may be damaged or incomplete.")
        }
        runState.attach([.init(name: location.name, data: data, mimeType: picture.mimeType)])
        return ["path": location.path, "width": picture.width, "height": picture.height]
    }

    /// `FlowDown.readDocument(path, {startLine, lineCount, startPage})`: the text of a PDF or of any text file, returned
    /// like `readText`. A PDF without text comes back as pictures of its pages, as many as the run may still attach.
    /// Office documents, rich text and archives are refused by type before anything is read; other files are read as
    /// text when they decode as text, which keeps source code whose extension the system knows as something else.
    func readDocument(_ arguments: [Any], shouldStop: () -> Bool = { false }) throws -> [String: Any] {
        let root = try requireRoot()
        let location = try locate(arguments.first, in: root, allowsRoot: false)
        let options = try Options(arguments, at: 1, of: "readDocument", allowing: ["startLine", "lineCount", "startPage"])
        let window = try options.lineWindow()
        let startPage = try options.positiveInt("startPage") ?? 1
        return try Self.readDocumentAt(
            location.url,
            location: location,
            window: window,
            startPage: startPage,
            scope: .sharedFolder,
            runState: runState,
            shouldStop: shouldStop,
        )
    }

    static func readDocumentAt(
        _ url: URL,
        location: Location,
        window: LineWindow,
        startPage: Int,
        scope: Scope,
        runState: ScriptFileRunState,
        shouldStop: () -> Bool = { false },
    ) throws -> [String: Any] {
        let type = UTType(filenameExtension: location.url.pathExtension)
        if kind(of: url) == .folder, type?.conforms(to: .package) == true { throw failure(unsupportedFormatMessage) }
        let size = try regularFileSize(at: url, location: location, scope: scope)
        if type?.conforms(to: .pdf) == true || starts(url, with: Array("%PDF-".utf8)) {
            return try readPDFAt(url, location: location, window: window, startPage: startPage, runState: runState, shouldStop: shouldStop)
        }
        if let type, isRefusedDocument(type) { throw failure(unsupportedFormatMessage) }
        let isPicture = scope.isPictureUseReadImage(location)
        guard size <= maxTextBytes else {
            if type?.conforms(to: .image) == true { throw isPicture }
            throw readsAsText(type) ? textTooLarge(location) : failure(unsupportedFormatMessage)
        }
        if let cached = runState.cachedLines(for: url) {
            return runState.remember(try lines(ofLines: cached, path: location.path, window: window))
        }
        let data = try readData(at: url, location: location, mapped: true)
        if let file = decodeText(data) {
            let split = splitLines(of: file.text)
            runState.storeCachedLines(split, for: url)
            return runState.remember(try lines(ofLines: split, path: location.path, window: window))
        }
        if picture(in: data) != nil { throw isPicture }
        throw readsAsText(type) && !containsNUL(data) ? notTextEncoding(location) : failure(unsupportedFormatMessage)
    }

    private static func readPDFAt(
        _ url: URL,
        location: Location,
        window: LineWindow,
        startPage: Int,
        runState: ScriptFileRunState,
        shouldStop: () -> Bool,
    ) throws -> [String: Any] {
        guard let document = PDFDocument(url: url) else { throw failure("\(location.path) could not be opened as a PDF.") }
        guard !document.isLocked else { throw failure("\(location.path) is protected with a password.") }
        let pageCount = document.pageCount
        var texts: [String] = []
        var textless: [Int] = []
        for index in 0 ..< pageCount {
            if shouldStop() { throw ScriptConversationAPI.stoppedError }
            let text = document.page(at: index)?.string ?? ""
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                textless.append(index + 1)
            } else {
                texts.append(text)
            }
        }
        if !texts.isEmpty {
            var result = try lines(of: texts.joined(separator: "\n"), path: location.path, window: window)
            result["pages"] = pageCount
            if !textless.isEmpty {
                let note = textlessPagesNote(path: location.path, pages: textless, of: pageCount)
                result["note"] = [result["note"] as? String, note].compactMap(\.self).joined(separator: " ")
            }
            return runState.remember(result)
        }
        guard pageCount > 0 else { throw failure("\(location.path) has no pages.") }
        guard startPage <= pageCount else {
            throw failure("startPage \(startPage) is past the end of \(location.path), which has \(pageCount) pages.")
        }
        let room = try runState.reservePictureRoom(forPath: location.path)
        let lastPage = min(pageCount, startPage + room - 1)
        var pages: [ModelToolOutput.Attachment] = []
        for number in startPage ... lastPage {
            if shouldStop() { throw ScriptConversationAPI.stoppedError }
            guard let page = document.page(at: number - 1)?.pageRef, let png = render(page) else {
                throw failure("Page \(number) of \(location.path) could not be drawn.")
            }
            pages.append(.init(name: "\(location.name) page \(number).png", data: png, mimeType: "image/png"))
        }
        runState.attach(pages)
        let note = scannedNote(path: location.path, first: startPage, last: lastPage, of: pageCount)
        runState.addNote(note)
        return ["path": location.path, "pages": pageCount, "attachedPages": Array(startPage ... lastPage), "note": note]
    }

    /// What a read of a PDF without text says about the pages it attached.
    static func scannedNote(path: String, first: Int, last: Int, of count: Int) -> String {
        var note = first == last
            ? "\(path) has no text, so page \(first) of \(count) is attached to this tool result as a picture."
            : "\(path) has no text, so pages \(first) to \(last) of \(count) are attached to this tool result as pictures."
        if last < count {
            note += " At most \(maxPicturesPerRun) pictures are attached per run; to see page \(last + 1) onward, call readDocument with startPage \(last + 1) in another run."
        }
        return note
    }

    /// What a read of a PDF with text says about its pages without text, which its text leaves out.
    static func textlessPagesNote(path: String, pages: [Int], of count: Int) -> String {
        let shown = pages.prefix(10).map(String.init)
        let list: String
        if pages.count > shown.count {
            list = shown.joined(separator: ", ") + " and \(pages.count - shown.count) more"
        } else if let last = shown.last, shown.count > 1 {
            list = shown.dropLast().joined(separator: ", ") + " and " + last
        } else {
            list = shown.first ?? ""
        }
        return pages.count == 1
            ? "Page \(list) of the \(count) pages of \(path) has no text, so this text leaves it out."
            : "Pages \(list) of the \(count) pages of \(path) have no text, so this text leaves them out."
    }

    // MARK: Run state

    private func markChanged(_ folder: String) {
        lock.withLock { _ = changed.insert(folder) }
    }

    // MARK: Paths

    private func requireRoot() throws -> URL {
        guard let root = rootURL else { throw Self.failure(Self.noFolderMessage) }
        return root
    }

    /// Validates a script-supplied relative path at the unicode-scalar/byte level (rejecting leading `/`, `~`, `\0`,
    /// `..`, and dot-prefixed hidden components) without touching the filesystem.
    static func parseRelativeComponents(
        _ value: Any?,
        allowsRoot: Bool,
        name: String = "path",
        scope: Scope = .sharedFolder,
    ) throws -> [String] {
        let raw: String
        switch value {
        case nil, is NSNull: raw = ""
        case let text as String: raw = text
        default: throw failure("\(name) must be a string, such as 'notes/a.txt'.")
        }
        let scalars = raw.unicodeScalars
        guard scalars.first != "/", raw != "~", !scalars.starts(with: "~/".unicodeScalars), !scalars.contains("\0") else {
            throw failure(scope.relativePathMessage)
        }
        let components = scalars.split(separator: "/", omittingEmptySubsequences: true)
            .map { String(String.UnicodeScalarView($0)) }
            .filter { !$0.utf8.elementsEqual(".".utf8) }
        guard !components.contains(where: { $0.utf8.elementsEqual("..".utf8) }) else {
            throw failure(scope.relativePathMessage)
        }
        guard !components.contains(where: isHidden) else {
            throw failure(scope.hiddenNameMessage)
        }
        guard allowsRoot || !components.isEmpty else {
            throw failure(scope.emptyFilePathMessage(name: name))
        }
        return components
    }

    /// Checks a path the script passed and finds it inside `root`. The path is split on the "/" byte itself, as the
    /// system reads it: split by characters, a "/" followed by a combining mark or a joiner would stay inside one part
    /// and hide a `..` from the check. Every part of it that exists is resolved, links included, and must stay inside
    /// the folder; parts that do not exist yet cannot lead anywhere else, and the whole path, its `.` and `..` parts
    /// worked out, must still be inside the folder. Without `followsLeaf`, a link as the last part is taken as itself,
    /// so it can be moved or deleted wherever it leads.
    func locate(_ value: Any?, in root: URL, allowsRoot: Bool, name: String = "path", followsLeaf: Bool = true) throws -> Location {
        let components = try Self.parseRelativeComponents(value, allowsRoot: allowsRoot, name: name, scope: .sharedFolder)
        guard let realRoot = Self.realPath(root.path) else { throw Self.failure(Self.noFolderMessage) }
        var current = realRoot
        for (index, component) in components.enumerated() {
            let next = (current as NSString).appendingPathComponent(component)
            var info = stat()
            guard lstat(next, &info) == 0 else { break }
            if !followsLeaf, index == components.count - 1, info.st_mode & S_IFMT == S_IFLNK { break }
            guard let real = Self.realPath(next) else {
                throw Self.failure("\(components[...index].joined(separator: "/")) is a link that leads nowhere.")
            }
            guard Self.isInside(real, realRoot) else { throw Self.failure(Self.outsideMessage) }
            current = real
        }
        let url = components.reduce(root) { $0.appendingPathComponent($1) }
        guard Self.isWithin(url, root: root) else { throw Self.failure(Self.outsideMessage) }
        return Location(path: components.joined(separator: "/"), components: components, url: url)
    }

    /// Whether `url` is `root` or inside it once the `.` and `..` parts of both are worked out by name, compared byte
    /// by byte as the system compares paths.
    static func isWithin(_ url: URL, root: URL) -> Bool {
        isInside(url.standardized.path, root.standardized.path)
    }

    /// A name Files hides: one that starts with a dot.
    static func isHidden(_ name: String) -> Bool {
        name.utf8.first == UInt8(ascii: ".")
    }

    static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// Byte by byte: compared as text, a "/" followed by a combining mark is a different character from "/".
    static func isInside(_ path: String, _ root: String) -> Bool {
        let path = Array(path.utf8)
        var prefix = Array(root.utf8)
        if path == prefix { return true }
        if prefix.last != UInt8(ascii: "/") { prefix.append(UInt8(ascii: "/")) }
        return path.starts(with: prefix)
    }

    /// The existing item a new name in `components` would differ from only in letter case, as a path, or nil. Parts
    /// are checked from the top down to the first that does not exist yet, against what `contents` lists in the folder
    /// above them, so the answer is the same where the volume ignores case and where it does not, as on a device.
    /// `except` is the item being renamed, which may change its own letter case.
    static func caseClash(_ components: [String], except: String? = nil, contents: (String) -> [String]?) -> String? {
        var parent: [String] = []
        for component in components {
            let parentPath = parent.joined(separator: "/")
            guard let names = contents(parentPath) else { return nil }
            if names.contains(component) {
                parent.append(component)
                continue
            }
            guard let clash = names.first(where: { $0.caseInsensitiveCompare(component) == .orderedSame }) else { return nil }
            let clashPath = parentPath.isEmpty ? clash : "\(parentPath)/\(clash)"
            return clashPath == except ? nil : clashPath
        }
        return nil
    }

    /// Refuses a name that differs from an existing one only in letter case, as the Files app does.
    private func refuseCaseClash(_ location: Location, in root: URL, except: String? = nil) throws {
        let clash = Self.caseClash(location.components, except: except) { folder in
            try? FileManager.default.contentsOfDirectory(atPath: (folder.isEmpty ? root : root.appendingPathComponent(folder)).path)
        }
        if let clash {
            throw Self.failure("\(clash) already exists, and names in the shared folder cannot differ from it only in letter case.")
        }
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

    static func isLink(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFLNK
    }

    private static func sameItem(_ first: URL, _ second: URL) -> Bool {
        let key: Set<URLResourceKey> = [.fileResourceIdentifierKey]
        guard let a = (try? first.resourceValues(forKeys: key))?.fileResourceIdentifier as? NSObject,
              let b = (try? second.resourceValues(forKeys: key))?.fileResourceIdentifier as? NSObject
        else { return false }
        return a.isEqual(b)
    }

    static func kind(of url: URL) -> Kind? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return nil }
        return isDirectory.boolValue ? .folder : .file
    }

    /// Creates the missing folders above `location` and returns them, top down.
    @discardableResult
    private func createParent(of location: Location) throws -> [URL] {
        try makeFolders(Array(location.components.dropLast()), at: location.url.deletingLastPathComponent())
    }

    /// Creates the folder at `url`, whose path is `components`, and the missing folders above it, and returns the
    /// folders it created, top down. The folder that gains the first of them counts as changed.
    @discardableResult
    private func makeFolders(_ components: [String], at url: URL) throws -> [URL] {
        var existing = components.count
        var probe = url
        var missing: [URL] = []
        while existing > 0, !Self.exists(probe) {
            missing.insert(probe, at: 0)
            probe = probe.deletingLastPathComponent()
            existing -= 1
        }
        let base = components.prefix(existing).joined(separator: "/")
        if existing > 0, Self.kind(of: probe) != .folder { throw Self.failure("\(base) is a file, not a folder.") }
        guard !missing.isEmpty else { return [] }
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            throw Self.failure("Could not create the folder \(components.joined(separator: "/")).")
        }
        markChanged(base)
        return missing
    }

    // MARK: Reading and writing

    /// The size of the file at `url`, which must be a regular file, read through a link inside the folder.
    /// Nothing of the file is read, so a folder, a pipe or a device is refused without waiting on it.
    static func regularFileSize(at url: URL, location: Location, scope: Scope = .sharedFolder) throws -> Int {
        var info = stat()
        guard stat(url.path, &info) == 0 else { throw scope.notFound(location) }
        switch info.st_mode & S_IFMT {
        case S_IFREG: return Int(info.st_size)
        case S_IFDIR: throw failure("\(location.path) is a folder, not a file.")
        default: throw failure("\(location.path) is not a regular file.")
        }
    }

    /// Mapped data is read from the file as it is used, so a large file is never loaded whole for nothing.
    static func readData(at url: URL, location: Location, mapped: Bool) throws -> Data {
        do {
            return try Data(contentsOf: url, options: mapped ? .mappedIfSafe : [])
        } catch {
            throw failure("Could not read \(location.path).")
        }
    }

    static func readTextFileAt(_ url: URL, location: Location, scope: Scope = .sharedFolder) throws -> TextFile {
        guard try regularFileSize(at: url, location: location, scope: scope) <= maxTextBytes else { throw textTooLarge(location) }
        let data = try readData(at: url, location: location, mapped: true)
        if let file = decodeText(data) { return file }
        if containsNUL(data) || picture(in: data) != nil {
            throw scope.notPlainText(location)
        }
        throw notTextEncoding(location)
    }

    private static func textTooLarge(_ location: Location) -> NSError {
        failure("\(location.path) is larger than \(megabytes(maxTextBytes)), too large to read as text.")
    }

    private static func notTextEncoding(_ location: Location) -> NSError {
        failure("\(location.path) is not UTF-8 or UTF-16 text, so it cannot be read as text.")
    }

    private static func megabytes(_ bytes: Int) -> String {
        "\(bytes / 1024 / 1024) MB"
    }

    /// Writes `text` back the way `file` was stored: UTF-8 with or without a byte order mark, or UTF-16.
    private func write(_ text: String, like file: TextFile, to location: Location) throws -> Int {
        guard var data = file.encoding == .utf8 ? Optional(Data(text.utf8)) : text.data(using: file.encoding) else {
            throw Self.failure("The new text cannot be stored in the text encoding of \(location.path).")
        }
        if file.encoding == .utf8, file.byteOrderMark { data.insert(contentsOf: [0xEF, 0xBB, 0xBF], at: 0) }
        do {
            try data.write(to: location.url, options: .atomic)
        } catch {
            throw Self.failure("Could not write \(location.path).")
        }
        return data.count
    }

    /// UTF-8 text without NUL characters, or UTF-16 text that starts with a byte order mark. Other encodings are not
    /// guessed: text in one of them often decodes in another as the wrong characters, and replaceText would write
    /// those back over the file.
    static func decodeText(_ data: Data) -> TextFile? {
        if data.starts(with: [0xEF, 0xBB, 0xBF]) {
            return String(data: data.dropFirst(3), encoding: .utf8).map { TextFile(text: $0, encoding: .utf8, byteOrderMark: true) }
        }
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            return String(data: data, encoding: .utf16).map { TextFile(text: $0, encoding: .utf16, byteOrderMark: true) }
        }
        guard !containsNUL(data) else { return nil }
        return String(data: data, encoding: .utf8).map { TextFile(text: $0, encoding: .utf8, byteOrderMark: false) }
    }

    private static func containsNUL(_ data: Data) -> Bool {
        data.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress, buffer.count > 0 else { return false }
            return memchr(base, 0, buffer.count) != nil
        }
    }

    /// Whether the file at `url` starts with `prefix`, reading only that much of it.
    private static func starts(_ url: URL, with prefix: [UInt8]) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: prefix.count) else { return false }
        return Array(head) == prefix
    }

    /// Types `readDocument` reads as text: plain text, Markdown, source code and other text, but not rich text, and
    /// files whose type is unknown, which are read as text only when they decode as text.
    private static func readsAsText(_ type: UTType?) -> Bool {
        guard let type, !type.isDynamic else { return true }
        return type.conforms(to: .text) && !type.conforms(to: .rtf) && !type.conforms(to: .rtfd)
    }

    /// Office documents, rich text and archives, which `readDocument` refuses without reading them. Comma and tab
    /// separated values are text and stay readable.
    private static let refusedDocumentTypes: [UTType] = {
        let named: [UTType] = [.rtf, .rtfd, .flatRTFD, .archive, .spreadsheet, .presentation]
        let identifiers = [
            "org.openxmlformats.wordprocessingml.document", "com.microsoft.word.doc", "org.openxmlformats.spreadsheetml.sheet",
            "com.microsoft.excel.xls", "org.openxmlformats.presentationml.presentation", "com.microsoft.powerpoint.ppt",
            "com.apple.iwork.pages.sffpages", "com.apple.iwork.pages.pages", "com.apple.iwork.numbers.sffnumbers",
            "com.apple.iwork.numbers.numbers", "com.apple.iwork.keynote.sffkey", "com.apple.iwork.keynote.key",
            "org.oasis-open.opendocument.text", "org.oasis-open.opendocument.spreadsheet", "org.oasis-open.opendocument.presentation",
        ]
        return named + identifiers.compactMap { UTType($0) }
    }()

    static func isRefusedDocument(_ type: UTType) -> Bool {
        guard !type.conforms(to: .delimitedText) else { return false }
        return refusedDocumentTypes.contains { type.conforms(to: $0) }
    }

    private static func windowsLineBreaks(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n", with: "\r\n")
    }

    static func readLinesAt(
        _ url: URL,
        location: Location,
        scope: Scope = .sharedFolder,
        runState: ScriptFileRunState,
    ) throws -> [String] {
        if let cached = runState.cachedLines(for: url) {
            return cached
        }
        let file = try readTextFileAt(url, location: location, scope: scope)
        let split = splitLines(of: file.text)
        runState.storeCachedLines(split, for: url)
        return split
    }

    static func splitLines(of text: String) -> [String] {
        var parts = text.split(omittingEmptySubsequences: false) { $0 == "\n" || $0 == "\r\n" || $0 == "\r" }
        if parts.last?.isEmpty == true { parts.removeLast() }
        return parts.map(String.init)
    }

    /// Lines `[startLine, startLine + lineCount)` of `text`, counted from 1 and joined with plain line breaks, cut short
    /// before they would take more than `textBudget` as JSON. A line too long on its own comes back cut, with a note.
    static func lines(of text: String, path: String, window: LineWindow) throws -> [String: Any] {
        try lines(ofLines: splitLines(of: text), path: path, window: window)
    }

    static func lines(ofLines lines: [String], path: String, window: LineWindow) throws -> [String: Any] {
        let total = lines.count
        guard total > 0 else {
            return ["path": path, "text": "", "startLine": 1, "endLine": 0, "totalLines": 0, "nextStartLine": NSNull()]
        }
        guard window.startLine <= total else {
            throw failure("startLine \(window.startLine) is past the end of \(path), which has \(total) lines.")
        }
        let first = window.startLine - 1
        let end = window.lineCount.map { first + min($0, total - first) } ?? total
        var kept: [String] = []
        var bytes = 0
        var note: String?
        for index in first ..< end {
            let line = lines[index]
            let size = line.reduce(kept.isEmpty ? 0 : 2) { $0 + ConversationReader.jsonSize(of: $1) }
            if bytes + size > textBudget {
                if kept.isEmpty {
                    kept.append(ConversationReader.slice(line, offset: 0, maxCharacters: .max, maxBytes: textBudget).text)
                    note = "Line \(index + 1) of \(path) is too long to show whole, so only its start is included."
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

    /// Whether the picture decodes, as ImageIO reports it and checked on a small thumbnail made from its full image, so
    /// a damaged file is refused before it is stored and sent on every later turn. Every chunk of a PNG must also carry
    /// the checksum of its data up to the end chunk, since ImageIO draws a PNG damaged in the middle anyway. The
    /// thumbnail asks ImageIO for 64 pixels, and `readImage` refuses a picture over `maxPicturePixels` before this.
    static func decodes(_ data: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetStatus(source) == .statusComplete, CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete
        else { return false }
        if CGImageSourceGetType(source).flatMap({ UTType($0 as String) }) == .png, !pngChunksIntact(data) {
            return false
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 64,
            kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) != nil
    }

    /// Whether a PNG is whole: each chunk after the signature fits in the file and matches its CRC, through `IEND`.
    static func pngChunksIntact(_ data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            let bytes = raw.bindMemory(to: UInt8.self)
            func word(at index: Int) -> UInt32 {
                UInt32(bytes[index]) << 24 | UInt32(bytes[index + 1]) << 16 | UInt32(bytes[index + 2]) << 8 | UInt32(bytes[index + 3])
            }
            var offset = 8
            while offset + 12 <= bytes.count {
                let length = Int(word(at: offset))
                let end = offset + 8 + length
                guard length <= 0x7FFF_FFFF, end + 4 <= bytes.count,
                      crc32(UnsafeBufferPointer(rebasing: bytes[offset + 4 ..< end])) == word(at: end)
                else { return false }
                if word(at: offset + 4) == 0x4945_4E44 { return true }
                offset = end + 4
            }
            return false
        }
    }

    private static let crcTable: [UInt32] = (0 ..< 256).map { (index: Int) -> UInt32 in
        var value = UInt32(index)
        for _ in 0 ..< 8 {
            value = value & 1 == 1 ? 0xEDB8_8320 ^ (value >> 1) : value >> 1
        }
        return value
    }

    /// The CRC-32 that PNG chunks carry, over the chunk type and data.
    static func crc32(_ bytes: UnsafeBufferPointer<UInt8>) -> UInt32 {
        let table = crcTable
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in bytes {
            crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
        }
        return crc ^ 0xFFFF_FFFF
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
