import Foundation
@testable import Storage
import Testing

/// Phase 1 Storage invariants for `.fdconv/files/` and shared `BlockFD` / `Attachment` contracts.
@Suite(.serialized, .globalAppState)
struct ConversationFilesStorageTests {
    typealias F = DataAreaFixtures
    typealias Sandbox = DataAreaSandbox

    private static func writeFile(_ content: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(content.utf8).write(to: url)
    }

    // MARK: 1. BlockFD, Attachment & ConversationAttachmentReference Contracts

    @Test
    func `BlockFD decodes legacy 6.0.4 JSON and round-trips new optional fields into display rows`() throws {
        // Legacy 6.0.4 JSON without the new keys decodes cleanly with nil defaults.
        let legacyJSON = #"{"kind":"document","file":"abc.txt","name":"note.txt","bytes":12}"#
        let legacy = try JSONDecoder().decode(BlockFD.self, from: Data(legacyJSON.utf8))
        #expect(legacy.kind == "document")
        #expect(legacy.file == "abc.txt")
        #expect(legacy.conversationFile == nil)
        #expect(legacy.truncated == nil)
        #expect(legacy.totalLines == nil)
        #expect(legacy.totalCharacters == nil)

        // New fields round-trip cleanly and populate Storage.Attachment in-memory metadata.
        let fd = BlockFD(
            kind: "document",
            file: "excerpt.txt",
            name: "server.log",
            bytes: 1_234_567,
            id: "11111111-1111-4111-8111-111111111111",
            conversationFile: "server.log",
            truncated: true,
            totalLines: 50_000,
            totalCharacters: 1_200_000,
        )
        let encoded = try JSONEncoder().encode(fd)
        let decoded = try JSONDecoder().decode(BlockFD.self, from: encoded)
        #expect(decoded == fd)

        let id = F.newId()
        let entry = ConversationEntry(
            id: "u1",
            parentId: nil,
            timestamp: ConversationTimestamp.string(milliseconds: F.creationMs + 1000),
            body: .message(.user(PIUserMessage(
                content: .blocks([
                    .text(PITextContent(text: "check log")),
                    .text(PITextContent(text: "", fd: fd)),
                ]),
                timestamp: F.creationMs + 1000,
            ))),
        )
        var jsonl = try F.jsonl(id: id, entries: [])
        jsonl = try ConversationFileWriter.appending(entry, to: jsonl)

        let tree = ConversationTree(contents: ConversationFileContents.parse(jsonl))
        let rows = FDConvDisplayRows.rows(of: tree, conversationId: id) { name in
            name == "excerpt.txt" ? Data("head\n...\ntail".utf8) : nil
        }
        let att = try #require(rows.attachments["u1"]?.first)
        #expect(att.name == "server.log")
        #expect(att.representedDocument == "head\n...\ntail")
        #expect(att.conversationFile == "server.log")
        #expect(att.isTruncated == true)
        #expect(att.totalLines == 50_000)
        #expect(att.totalCharacters == 1_200_000)
        #expect(att.originalByteCount == 1_234_567)

        // SQLite CodingKeys remain untouched: encoding/decoding Attachment ignores the in-memory metadata.
        let sqliteEncoded = try JSONEncoder().encode(att)
        let sqliteDecoded = try JSONDecoder().decode(Attachment.self, from: sqliteEncoded)
        #expect(sqliteDecoded.conversationFile == nil)
        #expect(sqliteDecoded.isTruncated == false)
        #expect(sqliteDecoded.totalLines == nil)
        #expect(sqliteDecoded.totalCharacters == nil)
        #expect(sqliteDecoded.originalByteCount == nil)

        // ConversationAttachmentReference extracts conversationFile.
        let refs = ConversationAttachmentReference.all(in: jsonl)
        #expect(refs.count == 1)
        #expect(refs[0].conversationFile == "server.log")
        #expect(refs[0].bytes == 1_234_567)
    }

    // MARK: 2. ConversationPackage Path Validation & Sanitization

    @Test
    func `ConversationPackage validates relative paths and sanitizes filenames safely`() {
        #expect(ConversationFileFormat.filesDirectoryName == "files")

        // Valid relative paths (including nested conversation.jsonl).
        #expect(ConversationPackage.normalizedConversationFileRelativePath("notes.txt") == "notes.txt")
        #expect(ConversationPackage.normalizedConversationFileRelativePath("sub/dir/report.pdf") == "sub/dir/report.pdf")
        #expect(ConversationPackage.normalizedConversationFileRelativePath("sub//dir/file.txt") == "sub/dir/file.txt")
        #expect(ConversationPackage.normalizedConversationFileRelativePath("sub/conversation.jsonl") == "sub/conversation.jsonl")
        #expect(ConversationPackage.normalizedConversationFileRelativePath("a..b.txt") == "a..b.txt")

        // Rejected relative paths.
        for bad in [
            "",
            "/",
            "/etc/passwd",
            "..",
            ".",
            "sub/../escape.txt",
            "sub/./file.txt",
            ".hidden",
            "sub/.hidden",
            "a\\b.txt",
            "a\0b.txt",
            "line\nbreak.txt",
            "bell\u{0007}.txt",
            "conversation.jsonl",
            "CONVERSATION.JSONL",
            "Conversation.Jsonl/sub.txt",
        ] {
            #expect(ConversationPackage.normalizedConversationFileRelativePath(bad) == nil, "should reject \(bad.debugDescription)")
        }

        let pkg = URL(fileURLWithPath: "/tmp/test.fdconv", isDirectory: true)
        #expect(ConversationPackage.filesURL(package: pkg).lastPathComponent == "files")
        #expect(ConversationPackage.conversationFileURL(package: pkg, relativePath: "sub/a.txt")?.path == "/tmp/test.fdconv/files/sub/a.txt")
        #expect(ConversationPackage.conversationFileURL(package: pkg, relativePath: "conversation.jsonl") == nil)
        #expect(ConversationPackage.conversationFileURL(package: pkg, relativePath: "../escape.txt") == nil)

        // Filename sanitization.
        #expect(ConversationPackage.sanitizedConversationFileName(nil) == "attachment.txt")
        #expect(ConversationPackage.sanitizedConversationFileName("   ...  ") == "attachment.txt")
        #expect(ConversationPackage.sanitizedConversationFileName(".secret.log") == "secret.log")
        #expect(ConversationPackage.sanitizedConversationFileName("a/b:c\\d.txt") == "a-b-c-d.txt")
        #expect(ConversationPackage.sanitizedConversationFileName("conversation.jsonl") != "conversation.jsonl")
        #expect(ConversationPackage.sanitizedConversationFileName("CONVERSATION.JSONL").lowercased() != "conversation.jsonl")
        #expect(ConversationPackage.sanitizedConversationFileName("conversation.jsonl").hasSuffix(".jsonl"))

        let longName = String(repeating: "a", count: 260) + ".log"
        let clamped = ConversationPackage.sanitizedConversationFileName(longName)
        #expect(clamped.utf8.count <= 200)
        #expect(clamped.hasSuffix(".log"))
        #expect(ConversationPackage.normalizedConversationFileRelativePath(clamped) == clamped)
    }

    // MARK: 3. FDConvStore Conversation File Storage & copyPackage

    @Test @MainActor
    func `FDConvStore stores conversation files with dedup, auto-numbering, and preserves files in copyPackage`() async throws {
        try await Sandbox.withAsync("fdconv-store-files") { sandbox in
            let area = try ConvArea.area(sandbox)
            let id = F.newId()
            let store = try FDConvStore.open(conversationId: id, creation: ConvArea.creation(), root: area.conversationsURL)
            defer { store.close() }

            // Write from Data.
            let first = try await store.storeConversationFileWaitingForFile(data: Data("hello world".utf8), preferredName: "server.log")
            #expect(first == "server.log")
            #expect(store.conversationFileURLIfPresent(relativePath: first) != nil)

            // Same content reuses the existing file (SHA-256 dedup).
            let reused = try await store.storeConversationFileWaitingForFile(data: Data("hello world".utf8), preferredName: "server.log")
            #expect(reused == "server.log")

            // Different content auto-numbers to "server 2.log" and "server 3.log".
            let second = try await store.storeConversationFileWaitingForFile(data: Data("version two".utf8), preferredName: "server.log")
            #expect(second == "server 2.log")
            let sourceFile = sandbox.folder.appendingPathComponent("external.log")
            try Data("version three".utf8).write(to: sourceFile)
            let third = try await store.storeConversationFileWaitingForFile(from: sourceFile, preferredName: "server.log")
            #expect(third == "server 3.log")

            // Streaming from URL with same bytes as "server 2.log" reuses "server 2.log".
            let sourceTwo = sandbox.folder.appendingPathComponent("external2.log")
            try Data("version two".utf8).write(to: sourceTwo)
            let reusedTwo = try await store.storeConversationFileWaitingForFile(from: sourceTwo, preferredName: "server.log")
            #expect(reusedTwo == "server 2.log")

            // Avoids conversation.jsonl case-insensitively.
            let guarded = try await store.storeConversationFileWaitingForFile(data: Data("user jsonl".utf8), preferredName: "CONVERSATION.JSONL")
            #expect(guarded.lowercased() != "conversation.jsonl")
            #expect(guarded.hasSuffix(".jsonl"))

            // Avoids overwriting an undownloaded iCloud placeholder.
            let placeholderTarget = ConversationPackage.filesURL(package: store.packageURL).appendingPathComponent("remote.csv")
            _ = try F.placeholder(for: placeholderTarget)
            let besidePlaceholder = try await store.storeConversationFileWaitingForFile(data: Data("local csv".utf8), preferredName: "remote.csv")
            #expect(besidePlaceholder == "remote 2.csv")

            // Create nested and empty subdirectories and verify FDConvStore.copyPackage copies everything.
            let emptySub = ConversationPackage.filesURL(package: store.packageURL).appendingPathComponent("empty-dir", isDirectory: true)
            try FileManager.default.createDirectory(at: emptySub, withIntermediateDirectories: true)
            let nestedFile = ConversationPackage.filesURL(package: store.packageURL).appendingPathComponent("nested/deep.txt")
            try Self.writeFile("deep", to: nestedFile)

            let copyURL = sandbox.folder.appendingPathComponent("copied.fdconv", isDirectory: true)
            try FDConvStore.copyPackage(store.packageURL, to: copyURL)
            #expect(try Data(contentsOf: ConversationPackage.filesURL(package: copyURL).appendingPathComponent("server.log")) == Data("hello world".utf8))
            #expect(try Data(contentsOf: ConversationPackage.filesURL(package: copyURL).appendingPathComponent("server 2.log")) == Data("version two".utf8))
            #expect(try Data(contentsOf: ConversationPackage.filesURL(package: copyURL).appendingPathComponent("nested/deep.txt")) == Data("deep".utf8))
            var isDir: ObjCBool = false
            #expect(FileManager.default.fileExists(atPath: ConversationPackage.filesURL(package: copyURL).appendingPathComponent("empty-dir").path, isDirectory: &isDir) && isDir.boolValue)
        }
    }

    // MARK: 4. ConversationConflicts `files/` Merge

    @Test
    func `ConversationConflicts merges files recursively, preserves differing bytes with conflict suffix, and guards undownloaded`() throws {
        try Sandbox.with("conflict-files") { sandbox in
            let versions = FakeVersionProvider()
            let area = try ConvArea.area(sandbox, versions: versions)
            let id = F.newId()
            let base = try F.jsonl(id: id, entries: ["m1"])
            let ours = try ConversationFileWriter.appending(ConvArea.user("ours", parent: "m1", ms: F.creationMs + 10, text: "ours"), to: base)
            let theirs = try ConversationFileWriter.appending(ConvArea.user("theirs", parent: "m1", ms: F.creationMs + 20, text: "theirs"), to: base)
            let package = ConversationPackage.packageURL(root: area.conversationsURL, conversationId: id, creationMilliseconds: F.creationMs)
            try ConversationPackage.write(jsonl: ours, attachments: [:], to: package)
            try Self.writeFile("ours-shared", to: ConversationPackage.filesURL(package: package).appendingPathComponent("shared.txt"))
            try Self.writeFile("same-content", to: ConversationPackage.filesURL(package: package).appendingPathComponent("identical.txt"))

            let version = try ConversationConflictTests.version(sandbox, "v-files", jsonl: theirs, attachments: [:])
            let vFiles = ConversationPackage.filesURL(package: version.url)
            try Self.writeFile("theirs-shared", to: vFiles.appendingPathComponent("shared.txt"))
            try Self.writeFile("same-content", to: vFiles.appendingPathComponent("identical.txt"))
            try Self.writeFile("only-theirs", to: vFiles.appendingPathComponent("sub/only.txt"))
            try FileManager.default.createDirectory(at: vFiles.appendingPathComponent("empty-theirs"), withIntermediateDirectories: true)

            // First test undownloaded guard: a placeholder in conflict version's files/ must throw notDownloaded before mutating.
            let undownloadedPlaceholder = try F.placeholder(for: vFiles.appendingPathComponent("waiting.bin"))
            versions.add(version, of: package)
            let beforeFiles = Sandbox.snapshot(of: ConversationPackage.filesURL(package: package))
            let err = #expect(throws: DataAreaError.self) {
                try ConversationConflicts.resolve(package: package, versions: versions)
            }
            if case .notDownloaded? = err {
                // expected
            } else {
                Issue.record("expected notDownloaded, got \(String(describing: err))")
            }
            #expect(Sandbox.snapshot(of: ConversationPackage.filesURL(package: package)) == beforeFiles)
            #expect(versions.conflictVersions(of: package).count == 1)

            // Once downloaded, merge succeeds and preserves BOTH differing versions of shared.txt.
            try FileManager.default.removeItem(at: undownloadedPlaceholder)
            try Self.writeFile("arrived", to: vFiles.appendingPathComponent("waiting.bin"))
            #expect(try ConversationConflicts.resolve(package: package, versions: versions))
            let pkgFiles = ConversationPackage.filesURL(package: package)
            #expect(try Data(contentsOf: pkgFiles.appendingPathComponent("shared.txt")) == Data("ours-shared".utf8))
            #expect(try Data(contentsOf: pkgFiles.appendingPathComponent("shared (conflict).txt")) == Data("theirs-shared".utf8))
            #expect(try Data(contentsOf: pkgFiles.appendingPathComponent("sub/only.txt")) == Data("only-theirs".utf8))
            #expect(try Data(contentsOf: pkgFiles.appendingPathComponent("waiting.bin")) == Data("arrived".utf8))
            #expect(!F.exists(pkgFiles.appendingPathComponent("identical (conflict).txt")))
            var isDir: ObjCBool = false
            #expect(FileManager.default.fileExists(atPath: pkgFiles.appendingPathComponent("empty-theirs").path, isDirectory: &isDir) && isDir.boolValue)

            // Idempotent: re-resolving the same conflict version does not create "shared (conflict 2).txt".
            versions.add(version, of: package)
            #expect(try ConversationConflicts.resolve(package: package, versions: versions))
            #expect(!F.exists(pkgFiles.appendingPathComponent("shared (conflict 2).txt")))
        }
    }

    // MARK: 5. FilesCopy.clonePackage with `files/`

    @Test
    func `FilesCopy.clonePackage clones files recursively including empty subdirs and placeholders`() throws {
        try Sandbox.with("clone-files") { sandbox in
            let id = F.newId()
            let src = try F.package(id: id, entries: ["m1"], root: sandbox.folder.appendingPathComponent("src"))
            let srcFiles = ConversationPackage.filesURL(package: src)
            try Self.writeFile("root-data", to: srcFiles.appendingPathComponent("a.txt"))
            try Self.writeFile("nested-data", to: srcFiles.appendingPathComponent("sub/b.txt"))
            try FileManager.default.createDirectory(at: srcFiles.appendingPathComponent("empty"), withIntermediateDirectories: true)

            let fullDst = sandbox.folder.appendingPathComponent("full.fdconv", isDirectory: true)
            let fullIncomplete = try FilesCopy.clonePackage(src, to: fullDst)
            #expect(fullIncomplete == false)
            #expect(try Data(contentsOf: ConversationPackage.filesURL(package: fullDst).appendingPathComponent("a.txt")) == Data("root-data".utf8))
            #expect(try Data(contentsOf: ConversationPackage.filesURL(package: fullDst).appendingPathComponent("sub/b.txt")) == Data("nested-data".utf8))
            var isDir: ObjCBool = false
            #expect(FileManager.default.fileExists(atPath: ConversationPackage.filesURL(package: fullDst).appendingPathComponent("empty").path, isDirectory: &isDir) && isDir.boolValue)

            // With an undownloaded file inside files/sub/, clonePackage marks isIncomplete = true and writes a placeholder.
            _ = try F.placeholder(for: srcFiles.appendingPathComponent("sub/missing.pdf"))
            let partialDst = sandbox.folder.appendingPathComponent("partial.fdconv", isDirectory: true)
            let partialIncomplete = try FilesCopy.clonePackage(src, to: partialDst)
            #expect(partialIncomplete == true)
            let dstPlaceholder = FilesCopy.placeholderURL(for: ConversationPackage.filesURL(package: partialDst).appendingPathComponent("sub/missing.pdf"))
            #expect(F.exists(dstPlaceholder))
        }
    }

    // MARK: 6. FilesConversationChange Import & Merge with `files/`

    @Test
    func `FilesConversationChange merges files even when jsonl has nothingNew and accepts packages with files`() throws {
        try Sandbox.with("outside-files") { sandbox in
            let area = try ConvArea.area(sandbox)
            let id = F.newId()
            let existing = try F.package(id: id, entries: ["m1"], root: area.conversationsURL)
            try Self.writeFile("local-v1", to: ConversationPackage.filesURL(package: existing).appendingPathComponent("doc.txt"))

            // Export copy with identical jsonl, one brand-new file, and a differing version of doc.txt.
            let incoming = sandbox.folder.appendingPathComponent("incoming.fdconv", isDirectory: true)
            try FileManager.default.copyItem(at: existing, to: incoming)
            try Self.writeFile("incoming-v2", to: ConversationPackage.filesURL(package: incoming).appendingPathComponent("doc.txt"))
            try Self.writeFile("brand-new", to: ConversationPackage.filesURL(package: incoming).appendingPathComponent("extra/new.csv"))

            let step = try FilesConversationChange.importPackage(incoming, into: area)
            guard case let .imported(imported) = step else {
                Issue.record("expected .imported")
                return
            }
            #expect(imported.conversationId == id)
            let mergedFiles = ConversationPackage.filesURL(package: existing)
            #expect(try Data(contentsOf: mergedFiles.appendingPathComponent("doc.txt")) == Data("local-v1".utf8))
            #expect(try Data(contentsOf: mergedFiles.appendingPathComponent("doc (conflict).txt")) == Data("incoming-v2".utf8))
            #expect(try Data(contentsOf: mergedFiles.appendingPathComponent("extra/new.csv")) == Data("brand-new".utf8))

            // A copied-out conversation folder (not .fdconv) with flat user files beside conversation.jsonl is still rejected.
            let copiedOut = sandbox.folder.appendingPathComponent("My Chat", isDirectory: true)
            try FileManager.default.createDirectory(at: copiedOut, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: ConversationPackage.jsonlURL(package: existing), to: ConversationPackage.jsonlURL(package: copiedOut))
            try Self.writeFile("flat", to: copiedOut.appendingPathComponent("doc.txt"))
            #expect(throws: FilesChangeError.self) {
                _ = try FilesConversationChange.contents(ofConversationFromOutside: copiedOut)
            }
        }
    }
}
