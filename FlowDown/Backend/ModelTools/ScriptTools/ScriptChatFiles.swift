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
    static let nameMessage = "Use a plain file name, such as page.html: not empty, without slashes, line breaks or a dot at the start, and at most 255 bytes long."
    static let textMessage = "addFile needs the text of the file as a string, such as Chat.addFile('notes.md', 'Hello')."
    static let emptyMessage = "The file would be empty. Pass its whole text as the second argument."
    static let lengthMessage = "The text is too long: a file in this chat can have at most \(maxCharacters) characters."
    static let countMessage = "At most \(maxFilesPerRun) files can be added per run. Add the others in another run."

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

    /// What the model reads about the files a run added, whether the run then succeeded, failed or was stopped.
    static func note(for files: [ModelToolOutput.TextFile]) -> String? {
        files.isEmpty ? nil : "Now in this chat, shown to the user below your answer: \(files.map(\.name).joined(separator: ", "))."
    }

    /// `Chat.addFile(name, text)`. The same name again in one run replaces the file; a later run adds another.
    func addFile(_ arguments: [Any]) throws -> [String: Any] {
        guard let name = (arguments.first as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), Self.isFileName(name) else {
            throw ScriptFileAPI.failure(Self.nameMessage)
        }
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
        !name.isEmpty && !ScriptFileAPI.isHidden(name) && name.utf8.count <= 255 && !name.unicodeScalars.contains {
            $0 == "/" || $0 == "\\" || [.control, .lineSeparator, .paragraphSeparator].contains($0.properties.generalCategory)
        }
    }
}
