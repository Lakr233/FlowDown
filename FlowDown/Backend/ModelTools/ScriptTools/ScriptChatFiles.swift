import Foundation
import ScriptRuntime

/// The `Chat` global a `flowdown_script` run gets: `Chat.addFile(name, text)` puts a text file in this conversation, also
/// where there is no shared folder, as on a Mac. Apart from `FlowDown`, whose file functions work in that folder only.
/// The files collect in `files` and go out with the call's output, or with its error when the run fails after writing
/// them; the conversation stores each with the call's result.
///
/// Every message is fixed English, like everything else only the model reads.
final class ScriptChatFiles: @unchecked Sendable {
    static let globalName = "Chat"
    static let maxFilesPerRun = 10
    static let maxCharacters = RichEditorView.Object.Attachment.maxTextCharacters
    /// Shorter than a file system takes: a copy saved elsewhere may get an ending or a number added.
    static let maxNameBytes = 200
    static let nameMessage = "Use a plain file name, such as page.html: not empty, without slashes, line breaks, text direction marks or a dot at the start, and at most \(maxNameBytes) bytes long."
    static let textMessage = "addFile needs the text of the file as a string, such as Chat.addFile('notes.md', 'Hello')."
    static let emptyMessage = "The file would be empty. Pass its whole text as the second argument."
    static let lengthMessage = "The text is too long: a file in this chat can have at most \(maxCharacters) characters."
    static let countMessage = "At most \(maxFilesPerRun) files can be added per run. Add the others in another run."

    /// Endings of files that are not text: text under such a name is a file no app opens. A list and not the system's
    /// types, which take TypeScript's `.ts` for a video and differ between devices.
    private static let otherKinds: Set<String> = [
        "pdf", "doc", "docx", "docm", "dotx", "odt", "pages", "xls", "xlsx", "xlsm", "xlsb", "ods", "numbers", "ppt", "pptx", "pptm", "odp", "keynote", "epub", "mobi",
        "zip", "rar", "7z", "tar", "gz", "tgz", "bz2", "xz", "zst", "jar", "apk", "ipa", "dmg", "iso", "pkg", "exe", "dll",
        "png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "avif", "bmp", "tif", "tiff", "ico", "icns", "psd",
        "mp3", "m4a", "aac", "wav", "aif", "aiff", "flac", "ogg", "opus", "mid", "midi", "caf", "wma",
        "mp4", "m4v", "mov", "avi", "mkv", "webm", "mpg", "mpeg", "wmv", "flv", "3gp",
        "ttf", "otf", "woff", "woff2",
    ]

    static func kindMessage(_ pathExtension: String) -> String {
        "Files ending in .\(pathExtension) are not text, so this one would not open. Add a text file, such as .html, .md, .csv, .svg or code, or tell the user that you cannot make this kind of file."
    }

    private let lock = NSLock()
    private var collected: [ModelToolOutput.TextFile] = []

    /// The files this run added, in order.
    var files: [ModelToolOutput.TextFile] { lock.withLock { collected } }

    var functions: [String: ScriptHostBlock] {
        ["addFile": { call in
            do {
                return try self.addFile(call.arguments)
            } catch {
                return error as NSError
            }
        }]
    }

    /// What the model reads about the files a run added, whether the run then succeeded, failed or was stopped. `lost` are
    /// those the conversation could not store.
    static func note(for files: [ModelToolOutput.TextFile], lost: [ModelToolOutput.TextFile] = []) -> String? {
        func names(_ files: [ModelToolOutput.TextFile]) -> String { files.map(\.name).joined(separator: ", ") }
        var notes: [String] = []
        if !files.isEmpty { notes.append("Now in this chat, shown to the user below your answer: \(names(files)).") }
        if !lost.isEmpty { notes.append("Not in this chat, because the device could not store it: \(names(lost)). Tell the user; the device may be out of space.") }
        return notes.isEmpty ? nil : notes.joined(separator: " ")
    }

    /// The collected files with each stored in the conversation, and those it could not store. Also after a stop: what was
    /// written before it stays.
    func stored(by context: ModelToolContext) async -> (files: [ModelToolOutput.TextFile], lost: [ModelToolOutput.TextFile]) {
        guard let storeFile = context.storeFile else { return (files, []) }
        var stored: [ModelToolOutput.TextFile] = []
        var lost: [ModelToolOutput.TextFile] = []
        for file in files {
            do {
                try await storeFile(file)
                stored.append(file)
            } catch {
                Logger.app.errorFile("[KWWK] cannot store a file the model wrote: \(error.logCode)")
                lost.append(file)
            }
        }
        return (stored, lost)
    }

    /// `Chat.addFile(name, text)`. The same name again in one run replaces the file; a later run adds another.
    func addFile(_ arguments: [Any]) throws -> [String: Any] {
        guard let name = (arguments.first as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), Self.isFileName(name) else {
            throw ScriptFileAPI.failure(Self.nameMessage)
        }
        let pathExtension = URL(fileURLWithPath: name).pathExtension.lowercased()
        guard !Self.otherKinds.contains(pathExtension) else { throw ScriptFileAPI.failure(Self.kindMessage(pathExtension)) }
        guard arguments.count > 1, var text = arguments[1] as? String else { throw ScriptFileAPI.failure(Self.textMessage) }
        text.makeContiguousUTF8()
        guard !text.isEmpty else { throw ScriptFileAPI.failure(Self.emptyMessage) }
        guard text.count <= Self.maxCharacters else { throw ScriptFileAPI.failure(Self.lengthMessage) }
        let file = ModelToolOutput.TextFile(name: name, text: text)
        try lock.withLock {
            if let index = collected.firstIndex(where: { $0.name == name }) {
                collected[index] = file
            } else {
                guard collected.count < Self.maxFilesPerRun else { throw ScriptFileAPI.failure(Self.countMessage) }
                collected.append(file)
            }
        }
        return ["name": name, "size": text.utf8.count]
    }

    private static func isFileName(_ name: String) -> Bool {
        !name.isEmpty && !ScriptFileAPI.isHidden(name) && name.utf8.count <= maxNameBytes && !name.unicodeScalars.contains {
            // Direction marks can make a name look as if it had another ending.
            $0 == "/" || $0 == "\\" || $0.properties.isBidiControl || [.control, .lineSeparator, .paragraphSeparator].contains($0.properties.generalCategory)
        }
    }
}
