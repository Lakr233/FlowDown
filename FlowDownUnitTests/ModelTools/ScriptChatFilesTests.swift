@testable import FlowDown
import Foundation
import Testing

/// `Chat.addFile`, which puts a text file in the conversation (`ScriptChatFiles`).
@Suite(.serialized)
struct ScriptChatFilesTests {
    typealias F = ScriptFileFixtures
    typealias File = ModelToolOutput.TextFile

    static let note = "Now in this chat, shown to the user below your answer: "

    @Test
    func `without a shared folder the files go with the output, and the model is told which`() async throws {
        let output = try await F.run("Chat.addFile(' a.html ', '<p>caf\u{E9}</p>'); Chat.addFile('b.csv', '1,2').size", root: nil)
        #expect(output.files == [File(name: "a.html", text: "<p>caf\u{E9}</p>"), File(name: "b.csv", text: "1,2")])
        #expect(output.text == "Notes:\n\(Self.note)a.html, b.csv.\n\nResult: 3")
        let none = try await F.run("1", root: nil)
        #expect(none.files.isEmpty && none.text == "Result: 1")

        // Nothing of it in the shared folder.
        let root = try F.makeRoot()
        defer { F.remove(root) }
        #expect(try await F.run("Chat.addFile('a.html', 'x').name", root: root).files.count == 1)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    @Test
    func `names that are no file name are refused`() throws {
        let chat = ScriptChatFiles()
        for name in ["", "  ", "a/b.html", "/a.html", "a\\b.html", ".html", " .env", "..", "a\nb.txt", "a\u{0}.txt", "a\u{2028}b", "a\u{202E}lmth.exe", "\u{2066}a.txt", String(repeating: "x", count: 201)] {
            #expect(F.message { try chat.addFile([name, "x"]) } == ScriptChatFiles.nameMessage, "\(name)")
        }
        #expect(F.message { try chat.addFile([]) } == ScriptChatFiles.nameMessage && F.message { try chat.addFile([5, "x"]) } == ScriptChatFiles.nameMessage)
        #expect(chat.files.isEmpty)
        for name in ["Makefile", "v1.2 notes.md", "\u{70DF}\u{82B1}.html", "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}.txt", String(repeating: "x", count: 200)] {
            #expect(try chat.addFile([name, "x"])["name"] as? String == name)
        }
        #expect(chat.files.count == 5)
    }

    @Test
    func `text under the name of a file that is not text is refused, and TypeScript is no video`() throws {
        let chat = ScriptChatFiles()
        for (name, kind) in [("report.pdf", "pdf"), ("Letter.DOCX", "docx"), ("a.tar.gz", "gz"), ("photo.jpeg", "jpeg"), ("song.mp3", "mp3"), ("clip.mov", "mov")] {
            #expect(F.message { try chat.addFile([name, "x"]) } == ScriptChatFiles.kindMessage(kind), "\(name)")
        }
        #expect(chat.files.isEmpty)
        for name in ["app.ts", "logo.svg", "data.json", "feed.xml", "report.pdf.html", "pdf", "main.py", "notes.rtf"] {
            #expect(try chat.addFile([name, "x"])["name"] as? String == name)
        }
        let message = ScriptChatFiles.kindMessage("pdf")
        #expect(!F.scriptWords.contains { message.localizedCaseInsensitiveContains($0) } && !F.containsCJK(message))
    }

    @Test
    func `a text that is missing, empty or longer than the user's own files may be is refused`() throws {
        let chat = ScriptChatFiles()
        #expect(F.message { try chat.addFile(["a.txt"]) } == ScriptChatFiles.textMessage && F.message { try chat.addFile(["a.txt", ["x"]]) } == ScriptChatFiles.textMessage)
        #expect(F.message { try chat.addFile(["a.txt", ""]) } == ScriptChatFiles.emptyMessage)
        #expect(F.message { try chat.addFile(["a.txt", String(repeating: "a", count: 1_000_001)]) } == ScriptChatFiles.lengthMessage)
        #expect(chat.files.isEmpty)
        #expect(try chat.addFile(["a.txt", String(repeating: "\u{E9}", count: 1_000_000)])["size"] as? Int == 2_000_000)
        for message in [ScriptChatFiles.nameMessage, ScriptChatFiles.textMessage, ScriptChatFiles.emptyMessage, ScriptChatFiles.lengthMessage, ScriptChatFiles.countMessage] {
            #expect(!F.scriptWords.contains { message.localizedCaseInsensitiveContains($0) } && !F.containsCJK(message), "\(message)")
        }
    }

    @Test
    func `the same name again in a run replaces the file, and a run adds ten at most`() async throws {
        let twice = try await F.run("Chat.addFile('a.txt', 'one'); Chat.addFile('b.txt', 'b'); Chat.addFile('a.txt', 'two'); 0", root: nil)
        #expect(twice.files == [File(name: "a.txt", text: "two"), File(name: "b.txt", text: "b")])
        do {
            let output = try await F.run("for (var i = 0; i < 11; i++) { Chat.addFile(i + '.txt', 'x'); }", root: nil)
            Issue.record("expected the run to fail, got \(output.text)")
        } catch let kept as ModelToolFilesKept {
            #expect(kept.files.map(\.name) == (0 ..< 10).map { "\($0).txt" } && kept.localizedDescription.contains(ScriptChatFiles.countMessage))
        }
    }

    @Test
    func `a run that fails or is stopped after adding a file keeps it and says so`() async throws {
        do {
            let output = try await F.run("Chat.addFile('a.txt', 'x'); print('here'); throw new Error('later')", root: nil)
            Issue.record("expected the run to fail, got \(output.text)")
        } catch let kept as ModelToolFilesKept {
            #expect(kept.files == [File(name: "a.txt", text: "x")] && !(kept.reason is CancellationError))
            #expect(kept.localizedDescription.hasPrefix("Error: later") && kept.localizedDescription.hasSuffix("Console output:\nhere\n\n\(Self.note)a.txt."), "\(kept.localizedDescription)")
        }
        // With no file, the error is what it was.
        do {
            _ = try await F.run("throw new Error('later')", root: nil)
            Issue.record("expected the run to fail")
        } catch {
            #expect(!(error is ModelToolFilesKept) && error.localizedDescription.hasPrefix("Error: later"))
        }

        let stopped = Task { try await F.run("Chat.addFile('a.txt', 'x'); while (true) {}", root: nil) }
        try await Task.sleep(for: .seconds(1))
        stopped.cancel()
        do {
            let output = try await stopped.value
            Issue.record("expected the run to stop, got \(output.text)")
        } catch let kept as ModelToolFilesKept {
            #expect(kept.reason is CancellationError && kept.files.map(\.name) == ["a.txt"])
        }
    }

    @Test
    func `the description offers it first, says when to use the shared folder, and stays the same on every device`() {
        let description = MTFlowDownScriptTool().toolDescription
        #expect(description == MTFlowDownScriptTool(sharedFolder: { nil }).toolDescription)
        #expect(description.contains("to give the user a file in this chat, to read and change files in the user's shared folder"))
        #expect(description.contains("Globals: FlowDown, Chat, ObjC, console.log, print."))
        #expect(description.contains("Chat.addFile(name, text) puts a text file such as page.html in this chat, where the user can open, share and save it. Use it whenever the user wants a file. A web page opens on its own, so put its CSS and JavaScript inside the .html file."))
        #expect(description.contains("Write there only when the user asks for it or the file is already there."))
        #expect(description.contains("up to 1000000 characters per file and 10 files per run") && description.contains("It cannot make a PDF, an Office document or an archive, so say so when the user asks for one."))
    }
}
