import ChatClientKit
import ConfigurableKit
import Foundation
import ScriptRuntime
import Storage

/// A function a script can call, as the Objective-C block `ScriptRunner` stores.
/// Host dictionaries are built with this type, not `ScriptHostFunction`: Swift does not
/// turn closures inside a dictionary into blocks when it bridges the dictionary, and the cast traps.
typealias ScriptHostBlock = @convention(block) @Sendable (ScriptHostCall) -> Any?

/// `flowdown_script`, shown to the user as Advanced Features: runs a short JavaScript snippet that reads
/// the user's conversations through `FlowDown` and talks to the app through Objective-C.
/// Each run asks the user first while Require Confirmation is on, like the other tools that are not `.general`.
/// Nothing the user sees calls it a script; the model-facing description still does.
final class MTFlowDownScriptTool: ConfigurableModelTool, @unchecked Sendable {
    static let name = "flowdown_script"
    static let defaultTimeout = 10
    static let timeoutRange = 1 ... 60

    struct Request: Equatable {
        let script: String
        let timeout: Int
    }

    var access: ModelToolAccess { .code }
    var toolName: String { Self.name }
    var toolDescription: String {
        """
        Run a short JavaScript snippet inside this app and get back the value of its last expression (a top-level return also works) plus anything it printed. Use it to look through the user's other conversations in this app, to read files in the current conversation folder, to give the user a file in this chat, to read and change files in the user's shared folder, or to read or change device and app state through Objective-C when no other tool can. Every run is shown to the user, who may be asked to approve it, so do what you need in one run.
        Globals: FlowDown, Chat, ObjC, console.log, print. JavaScript itself has no file, network, process or timer API, but Objective-C calls reach whatever the app can, including its files, settings and the network.
        \(Self.sharedFolderSentence)

        Conversations: FlowDown functions return plain objects and arrays right away, so one script can chain them; bad arguments throw. Deleted conversations never appear.
        - FlowDown.listConversations({limit, includeCurrent, favoritesOnly}) returns [{id, title, link, url, lastActive, messageCount, favorite, summary}], most recently active first (limit default 10, 1 to 50). The current conversation is left out unless includeCurrent is true, so the first item is the neighbouring conversation: the one the user used most recently besides this one. Start there when the user refers to "the other chat", "the previous conversation" or "next door".
        - FlowDown.searchConversations(query, {limit, includeCurrent}) finds conversations whose title or message text contains every space-separated keyword (case-insensitive), most recently active first (limit default 5, 1 to 20). Returns {matches: [{id, title, link, lastActive, matchingMessages, hits: [{role, time, snippet, link}]}], stoppedEarly, note}: up to 3 hits per conversation with the text around each, and a hit's link also scrolls to that message. A search that runs short of time returns what it found with stoppedEarly true. Use short keywords in the language the conversation was likely held in.
        - FlowDown.readConversation(idOrLink, {mode, offset, maxLength, includeReasoning}) also takes a list item, match or hit, and returns {title, link, lastActive, messageCount, text, nextOffset, note}. mode "all" (default) is the transcript from the start, "last_reply" only the latest assistant reply, "paged" maxLength characters (default 24000, 1000 to 60000) from offset. Text only: attachments appear as file names, and reasoning is left out unless includeReasoning is true. At most 64 KB per call; when nextOffset is not null, note says how to read on.
        \(ConversationToolsShared.linkInstruction)
        Example, finding the price agreed in the conversation next door:
        var next = FlowDown.listConversations({limit: 1})[0];
        if (!next) return 'No other conversations';
        var chat = FlowDown.readConversation(next.id);
        return next.link + ' (last active ' + next.lastActive + ')\\n' + chat.text;

        Files for the user: Chat.addFile(name, text) puts a text file such as page.html in this chat, where the user can open, share and save it. Use it whenever the user wants a file. A web page opens on its own, so put its CSS and JavaScript inside the .html file. It works on every device, returns {name, size}, and takes text only: up to \(ScriptChatFiles.maxCharacters) characters per file and \(ScriptChatFiles.maxFilesPerRun) files per run. It cannot make a PDF, an Office document or an archive, so say so when the user asks for one. To change a file you added before, add the whole new text again; the earlier card stays as it is.

        Conversation folder: these read-only Chat functions work on every device (iPhone, iPad and Mac) inside the current conversation folder, which holds files the user copied into this conversation in the Files app as well as the full original copies of truncated large text attachments. Paths are relative to the conversation folder ('' is the folder itself); absolute paths, .. parts, hidden dot-prefixed names and links outside the folder are refused. They return plain objects right away and throw on failure.
        - Chat.listFiles(path) returns [{name, path, type, size, modified}] for the files and folders in path (default ''), type being "file", "folder" or "link"; returns [] when the conversation folder has no files yet.
        - Chat.readFile(path, {startLine, lineCount}) returns {path, text, startLine, endLine, totalLines, nextStartLine}: lineCount lines (default all) from startLine (default 1). A long file comes back in parts; loop with while (nextStartLine) in a single run to search or scan large files without extra turns. It reads UTF-8 and UTF-16 text up to \(ScriptFileAPI.maxTextBytes / 1024 / 1024) MB.
        - Chat.readDocument(path, {startLine, lineCount, startPage}) returns the text of a PDF or of any text file, such as Markdown, CSV or source code, like readFile. A PDF without text is attached to this tool result as pictures instead, one per page from startPage (default 1). Word, Excel, PowerPoint, Pages, Numbers and Keynote files, rich text and archives are not supported yet.
        - Chat.readImage(path) attaches the picture to this tool result, so you see it after the run, and returns {path, width, height}.
        Pictures attached by Chat.readImage, Chat.readDocument, FlowDown.readImage and FlowDown.readDocument share the same limit of \(ScriptFileAPI.maxPicturesPerRun) pictures per run.
        Example, scanning a large log file in one run:
        var matches = [], start = 1;
        while (start) {
          var part = Chat.readFile('server.log', {startLine: start});
          part.text.split('\\n').forEach(function (line, i) { if (line.indexOf('ERROR') >= 0) matches.push((part.startLine + i) + ': ' + line); });
          start = part.nextStartLine;
        }
        return matches.slice(0, 50);

        Files: these FlowDown functions work in the shared folder only, with paths relative to it such as notes/a.txt ('' is the folder itself). Write there only when the user asks for it or the file is already there. Absolute paths, .. parts and links that lead out of the folder are refused, and so is a new name that differs from an existing one only in letter case. Like the conversation functions they return plain objects right away and throw on failure; on a Mac every one of them throws.
        - FlowDown.listFolder(path) returns [{name, path, type, size, modified}] for the files and folders in path, type being "file", "folder" or "link" (a link that leads out of the folder or nowhere); hidden files are left out.
        - FlowDown.readText(path, {startLine, lineCount}) returns {path, text, startLine, endLine, totalLines, nextStartLine}: lineCount lines (default all) from startLine (default 1, the first line). A long file comes back in parts: while nextStartLine is not null, call again with it as startLine. It reads UTF-8 and UTF-16 text up to \(ScriptFileAPI.maxTextBytes / 1024 / 1024) MB.
        - FlowDown.writeText(path, text) creates or overwrites a UTF-8 text file, and any missing folders above it, and returns {path, created, size}.
        - FlowDown.replaceText(path, oldText, newText) replaces oldText, which must occur exactly once in the file (copy it from readText), and returns {path, line, size}, line being where the change starts. The file keeps its text encoding.
        - FlowDown.moveItem(path, newPath) moves or renames a file, folder or link, creating missing folders above newPath, and returns {path, newPath}; nothing may be at newPath yet.
        - FlowDown.deleteItem(path) deletes a file, a link (not what it leads to), or a folder with everything in it, and returns {path, deleted}.
        - FlowDown.createFolder(path) creates a folder and any missing folders above it, and returns {path, created}, created being false when it was already there.
        - FlowDown.readImage(path) attaches the picture to this tool result, so you see it after the run, and returns {path, width, height}.
        - FlowDown.readDocument(path, {startLine, lineCount, startPage}) returns the text of a PDF or of any text file, such as Markdown, CSV or source code, like readText. A PDF without text is attached to this tool result as pictures instead, one per page from startPage (default 1). Word, Excel, PowerPoint, Pages, Numbers and Keynote files, rich text and archives are not supported yet.
        At most \(ScriptFileAPI.maxPicturesPerRun) pictures are attached per run, readImage and PDF pages together. Notes on what was attached or left out are added to this tool result.
        Example, writing several lines: quote each line and join them, since a line break inside quotes is an error.
        FlowDown.writeText('notes/plan.md', ['# Plan', '', "- Call Sam's office", '- Say "hi"'].join('\\n'));

        Objective-C: ObjC.use('UIScreen') or ObjC.classes.UIScreen gives a class. Methods are called by name: an underscore stands for a colon (dict.setValue_forKey_(1, 'k')), a bare name takes one colon per argument (array.objectAtIndex(0)), and a quoted selector is used as written (dict['setValue:forKey:'](1, 'k')). Methods ending in error: can be called without the error argument; a failure throws with Apple's message.
        Strings, numbers, booleans and dates come back as JavaScript values and nil as null; other objects stay wrapped: $value converts a collection, $class names the class, $isClass tells a class from an instance. JavaScript arrays and objects are converted where an object is expected.
        Structs of numbers come back as plain objects and are passed the same way: CGRect {origin: {x, y}, size: {width, height}} as in view.setFrame_({origin: {x: 0, y: 0}, size: {width: 100, height: 40}}), CGPoint {x, y}, CGSize {width, height}, NSRange {location, length}; other structs of numbers are arrays of their fields in order. An NSValue stays wrapped, and $value gives its struct as a plain object.
        Refused with an error: structs holding anything but numbers; pointer arguments other than null; blocks; variadic methods (stringWithFormat:, arrayWithObjects:, appendFormat:); retain, release, autorelease and dealloc; and calls that would block the app (run loops, wait, lock and sleep methods, synchronous URL loading such as dataWithContentsOfURL:). Integer arguments must be whole numbers that fit the parameter's type.
        Each Objective-C call runs on the main thread. A bad call can crash the app, so prefer read-only calls.
        Example: ObjC.use('UIScreen').mainScreen().brightness()
        """
    }
    /// Points the model at `FlowDown.sharedFolder()`. The same on every device, so the description never changes;
    /// the path itself only comes back from the call. The Chinese name is written as escapes because code in this
    /// repo stays free of CJK characters.
    static let sharedFolderSentence = "The user's shared folder is called FlowDown (\u{6D6E}\u{671B} in Chinese) in the Files app, and it is what the user means by the shared folder or files in the Files app: FlowDown.sharedFolder() returns its absolute path, or null on a Mac, where there is none."

    /// The shared folder the file functions work in; nil when there is none.
    private let sharedFolder: @Sendable () -> URL?
    /// Optional override for the current conversation's `files/` folder (used by tests); nil resolves from `context.session`.
    private let conversationFolder: (@Sendable () -> URL?)?
    /// Bounded wait for iCloud placeholders inside the conversation folder.
    private let conversationDownloadTimeout: TimeInterval
    /// Runs once after a run that changed files, with the folders whose contents changed ("" for the shared folder).
    private let filesDidChange: @Sendable ([String]) -> Void

    /// Works in the folder the Files app shows as FlowDown.
    convenience init() {
        self.init(sharedFolder: { MTFlowDownScriptTool.sharedFolderURL() }, filesDidChange: MTFlowDownScriptTool.signalFilesChanged)
    }

    /// Works in `sharedFolder` instead; tests pass a folder of their own, or nil for a device without one.
    init(
        sharedFolder: @escaping @Sendable () -> URL?,
        conversationFolder: (@Sendable () -> URL?)? = nil,
        conversationDownloadTimeout: TimeInterval = ScriptChatFolderAPI.defaultDownloadTimeout,
        filesDidChange: @escaping @Sendable ([String]) -> Void = { _ in },
    ) {
        self.sharedFolder = sharedFolder
        self.conversationFolder = conversationFolder
        self.conversationDownloadTimeout = conversationDownloadTimeout
        self.filesDidChange = filesDidChange
    }

    /// The folder the Files app shows as FlowDown on iPhone and iPad, created when missing.
    /// Nil on Mac Catalyst, which has no such folder, and when the App Group container is unavailable.
    static func sharedFolderURL() -> URL? {
        #if targetEnvironment(macCatalyst)
            return nil
        #else
            guard let url = SharedFiles.folderURL() else { return nil }
            return try? SharedFiles.prepareFolder(at: url)
        #endif
    }

    static func sharedFolderPath() -> String? { sharedFolderURL()?.path }

    /// Tells Files to look again at the folders a run changed.
    static let signalFilesChanged: @Sendable ([String]) -> Void = { folders in
        #if !targetEnvironment(macCatalyst)
            SharedFilesDomain.signalChanges(inFolders: folders)
        #endif
    }

    /// The functions of the `FlowDown` global: the conversation functions, `sharedFolder` and the file functions.
    static func flowDownFunctions(_ conversations: ScriptConversationAPI, files: ScriptFileAPI) -> [String: ScriptHostBlock] {
        conversations.functions.merging(files.functions) { current, _ in current }
    }

    /// The functions of the `Chat` global: `addFile` and the read-only conversation folder functions.
    static func chatFunctions(_ chatFiles: ScriptChatFiles, folder: ScriptChatFolderAPI) -> [String: ScriptHostBlock] {
        chatFiles.functions.merging(folder.functions) { current, _ in current }
    }

    var parameters: [ModelToolParameter] {
        [
            .str("script", "JavaScript source to run.", required: true),
            .int("timeout", "Seconds before the script is stopped (default: 10, range: 1 to 60)."),
        ]
    }
    /// Off until the user turns it on, on fresh installs and upgrades alike.
    static var isEnabledByDefault: Bool { defaultEnabled(fallback: false) }
    static var controlObject: ConfigurableObject {
        toggleObject(
            "curlybraces", "Advanced Features",
            "Lets the language model read and write app data as FlowDown, with FlowDown's permissions, in a defined way.",
            "wiki.qaq.ModelTools.FlowDownScriptTool.enabled", defaultValue: false,
        )
    }

    /// The card shows the time limit that will apply, after clamping, and keeps the script itself behind View Details.
    func approvalSummary(for arguments: ModelToolArguments) async -> String? {
        guard let request = try? Self.parse(arguments) else { return nil }
        return String(localized: "Time limit: \(request.timeout) seconds")
    }

    func approvalCode(for arguments: ModelToolArguments) -> String? {
        try? Self.parse(arguments).script
    }

    private func resolveConversationFolder(for context: ModelToolContext) async -> @Sendable () -> URL? {
        if let conversationFolder { return conversationFolder }
        let store: FDConvStore? = await MainActor.run {
            guard let engine = context.session?.engine,
                  !engine.isOpening,
                  engine.openError == nil,
                  !engine.store.isClosed
            else { return nil }
            return engine.store
        }
        return {
            guard let store, !store.isClosed else { return nil }
            return ConversationPackage.filesURL(package: store.packageURL)
        }
    }

    func execute(_ arguments: ModelToolArguments, context: ModelToolContext) async throws -> ModelToolOutput {
        let request = try Self.parse(arguments)
        await ConversationManager.shared.conversationFilesListed()
        await FilesRequestRunner.shared.drainPendingRequests(waitingAtMost: 5)
        let conversations = ScriptConversationAPI(currentID: ConversationToolsShared.currentConversationID(context))
        let runState = ScriptFileRunState()
        let files = ScriptFileAPI(root: sharedFolder, runState: runState)
        let chatFiles = ScriptChatFiles()
        let chatFolder = ScriptChatFolderAPI(
            root: await resolveConversationFolder(for: context),
            runState: runState,
            downloadTimeout: conversationDownloadTimeout,
        )
        let outcome = await Self.run(request, globals: [
            ScriptConversationAPI.globalName: Self.flowDownFunctions(conversations, files: files),
            ScriptChatFiles.globalName: Self.chatFunctions(chatFiles, folder: chatFolder),
        ])
        // Whatever became of the run, Files hears once about each folder it changed.
        let changedFolders = files.changedFolders
        if !changedFolders.isEmpty { filesDidChange(changedFolders) }
        let (written, lost) = await chatFiles.stored(by: context)
        let writtenNote = ScriptChatFiles.note(for: written, lost: lost)
        do {
            try Task.checkCancellation()
            var output = try Self.output(
                for: outcome, timeout: request.timeout, citesConversations: conversations.returnedConversations,
                notes: runState.notes + [writtenNote].compactMap(\.self),
            )
            // Pictures the run read go with its result; the conversation compresses and stores them once, as tool images.
            output.images = runState.images
            output.files = written
            return output
        } catch {
            guard let writtenNote else { throw error }
            throw ModelToolFilesKept(reason: error, files: written, note: writtenNote)
        }
    }

    static func parse(_ arguments: ModelToolArguments) throws -> Request {
        let script = try arguments.requireNonEmpty("script", error: String(localized: "Nothing to run was provided."))
        let timeout = try arguments.presentInt("timeout", clampedTo: timeoutRange, error: String(localized: "timeout must be an integer.")) ?? defaultTimeout
        return Request(script: script, timeout: timeout)
    }

    /// Never blocks the calling thread: the script runs on a thread of its own and sends its Objective-C messages on the main thread.
    static func run(_ request: Request, globals: [String: [String: ScriptHostBlock]] = [:]) async -> ScriptOutcome {
        let runner = ScriptRunner(source: request.script, timeout: TimeInterval(request.timeout), globals: globals)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                runner.start { continuation.resume(returning: $0) }
            }
        } onCancel: {
            runner.cancel()
        }
    }

    /// When the script got conversations back, the output starts with the reminder to cite them as links, and the
    /// notes of the file functions follow, such as which pages of a PDF are attached, both ahead of the console output
    /// and the result, so cutting a long result never cuts them and the model sees them whatever the script returned.
    static func output(for outcome: ScriptOutcome, timeout: Int, citesConversations: Bool = false, notes: [String] = []) throws -> ModelToolOutput {
        let console = outcome.console.trimmingCharacters(in: .newlines)
        let printed = console.isEmpty ? nil : "Console output:\n\(console)"
        switch outcome.status {
        case .succeeded:
            let reminder = citesConversations ? ConversationToolsShared.linkInstruction : nil
            let fileNotes = notes.isEmpty ? nil : "Notes:\n\(notes.joined(separator: "\n"))"
            return ModelToolOutput(text: [reminder, fileNotes, printed, "Result: \(outcome.text)"].compactMap(\.self).joined(separator: "\n\n"))
        case .failed:
            throw ModelToolError.failure([outcome.text, printed].compactMap(\.self).joined(separator: "\n\n"))
        case .timedOut:
            // Not halted: the script is stuck in a call the time limit cannot interrupt.
            let message = outcome.halted
                ? String(localized: "Did not finish within \(timeout) seconds and was stopped.")
                : String(localized: "Did not finish within \(timeout) seconds and could not be stopped. It may still be running.")
            throw ModelToolError.failure([message, printed].compactMap(\.self).joined(separator: "\n\n"))
        case .cancelled:
            throw CancellationError()
        @unknown default:
            throw ModelToolError.failure(outcome.text)
        }
    }
}
