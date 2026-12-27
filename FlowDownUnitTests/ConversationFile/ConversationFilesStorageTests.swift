import Darwin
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
            let placeholderURL = try F.placeholder(for: placeholderTarget)
            let besidePlaceholder = try await store.storeConversationFileWaitingForFile(data: Data("local csv".utf8), preferredName: "remote.csv")
            #expect(besidePlaceholder == "remote 2.csv")

            // Create nested and empty subdirectories and verify FDConvStore.copyPackage guards undownloaded placeholders
            // and copies all materialized files/subdirectories once downloaded.
            let emptySub = ConversationPackage.filesURL(package: store.packageURL).appendingPathComponent("empty-dir", isDirectory: true)
            try FileManager.default.createDirectory(at: emptySub, withIntermediateDirectories: true)
            let nestedFile = ConversationPackage.filesURL(package: store.packageURL).appendingPathComponent("nested/deep.txt")
            try Self.writeFile("deep", to: nestedFile)

            let copyURL = sandbox.folder.appendingPathComponent("copied.fdconv", isDirectory: true)
            #expect(throws: DataAreaError.self) {
                try FDConvStore.copyPackage(store.packageURL, to: copyURL)
            }
            try? FileManager.default.removeItem(at: copyURL)
            try FileManager.default.removeItem(at: placeholderURL)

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

            // A copied-out conversation folder (not .fdconv) with flat user files beside conversation.jsonl is still rejected,
            // even when it also holds a user-created attachments/ or files/ subfolder.
            let copiedOut = sandbox.folder.appendingPathComponent("My Chat", isDirectory: true)
            try FileManager.default.createDirectory(at: copiedOut, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: ConversationPackage.jsonlURL(package: existing), to: ConversationPackage.jsonlURL(package: copiedOut))
            try Self.writeFile("flat", to: copiedOut.appendingPathComponent("doc.txt"))
            #expect(throws: FilesChangeError.self) {
                _ = try FilesConversationChange.contents(ofConversationFromOutside: copiedOut)
            }
            try Self.writeFile("user-att", to: copiedOut.appendingPathComponent("attachments/notes.txt"))
            #expect(throws: FilesChangeError.self) {
                _ = try FilesConversationChange.contents(ofConversationFromOutside: copiedOut)
            }
            // Even without flat files beside conversation.jsonl, a user attachments/ folder holding arbitrary user files is rejected.
            try FileManager.default.removeItem(at: copiedOut.appendingPathComponent("doc.txt"))
            #expect(throws: FilesChangeError.self) {
                _ = try FilesConversationChange.contents(ofConversationFromOutside: copiedOut)
            }

            // Importing an external .fdconv package skips invalid files/conversation.jsonl entries.
            let withBadFile = sandbox.folder.appendingPathComponent("bad-user-file.fdconv", isDirectory: true)
            try FileManager.default.copyItem(at: existing, to: withBadFile)
            try Self.writeFile("shadow-jsonl", to: ConversationPackage.filesURL(package: withBadFile).appendingPathComponent("conversation.jsonl"))
            _ = try FilesConversationChange.importPackage(withBadFile, into: area)
            #expect(!F.exists(ConversationPackage.filesURL(package: existing).appendingPathComponent("conversation.jsonl")))
        }
    }

    // MARK: 7. Pre-Merge Review Hardening (Long Conflict Stems, ZWJ, Symlinks, Eviction, Per-File Conflicts, Requests)

    @Test
    func `filesAreContained matches truncated conflict stems for filenames exceeding 240 bytes`() throws {
        try Sandbox.with("long-conflict-stem") { sandbox in
            let id = F.newId()
            let src1 = try F.package(id: id, entries: ["m1"], root: sandbox.folder.appendingPathComponent("src1"))
            let src2 = try F.package(id: id, entries: ["m1"], root: sandbox.folder.appendingPathComponent("src2"))
            let dst = try F.package(id: id, entries: ["m1"], root: sandbox.folder.appendingPathComponent("dst"))

            // 246-byte ASCII stem + ".txt" = 250 bytes (> 240 bytes so conflictName truncates stem!).
            let longASCII = String(repeating: "a", count: 246) + ".txt"
            // Multi-byte UTF-8 filename > 240 bytes (82 3-byte chars = 246 bytes + ".log" = 250 bytes).
            let longUTF8 = String(repeating: "\u{2605}", count: 82) + ".log"

            try Self.writeFile("dst-ascii", to: ConversationPackage.filesURL(package: dst).appendingPathComponent(longASCII))
            try Self.writeFile("src1-ascii", to: ConversationPackage.filesURL(package: src1).appendingPathComponent(longASCII))
            try Self.writeFile("src2-ascii", to: ConversationPackage.filesURL(package: src2).appendingPathComponent(longASCII))
            try Self.writeFile("dst-utf8", to: ConversationPackage.filesURL(package: dst).appendingPathComponent(longUTF8))
            try Self.writeFile("src1-utf8", to: ConversationPackage.filesURL(package: src1).appendingPathComponent(longUTF8))

            try ConversationPackage.mergeFiles(from: src1, into: dst, preserveConflicts: true)
            try ConversationPackage.mergeFiles(from: src2, into: dst, preserveConflicts: true)

            #expect(ConversationPackage.filesAreContained(from: src1, in: dst))
            #expect(ConversationPackage.filesAreContained(from: src2, in: dst))
        }
    }

    @Test
    func `ZWJ emoji filenames are accepted while bidi override and control chars are rejected`() {
        let zwjName = "\u{1F469}\u{200D}\u{1F4BB} Notes.md"
        #expect(ConversationPackage.normalizedConversationFileRelativePath(zwjName) == zwjName)
        #expect(ConversationPackage.sanitizedConversationFileName(zwjName) == zwjName)

        // Explicit bidi override (Trojan Source) and ASCII control chars must be rejected.
        #expect(ConversationPackage.normalizedConversationFileRelativePath("bad\u{202E}txt.exe") == nil)
        #expect(ConversationPackage.normalizedConversationFileRelativePath("Icon\r") == nil)
        #expect(ConversationPackage.sanitizedConversationFileName("bad\u{202E}name.txt") == "bad-name.txt")
    }

    @Test
    func `symlinks are rejected or skipped across copy merge clone and duplicate refuses undownloaded files`() throws {
        try Sandbox.with("symlinks-and-duplicate") { sandbox in
            let id = F.newId()
            let src = try F.package(id: id, entries: ["m1"], root: sandbox.folder.appendingPathComponent("src"))
            let secret = sandbox.folder.appendingPathComponent("outside-secret.txt")
            try Self.writeFile("top-secret", to: secret)

            let srcFiles = ConversationPackage.filesURL(package: src)
            try Self.writeFile("safe", to: srcFiles.appendingPathComponent("safe.txt"))
            let linkURL = srcFiles.appendingPathComponent("escape.txt")
            try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: secret)

            // FilesCopy.clone refuses symlinks directly with ELOOP.
            #expect(throws: POSIXError.self) {
                try FilesCopy.clone(linkURL, to: sandbox.folder.appendingPathComponent("cloned-link.txt"))
            }
            // copyTreeStreaming refuses symlinks.
            #expect(throws: FilesChangeError.self) {
                try ConversationPackage.copyTreeStreaming(from: srcFiles, to: sandbox.folder.appendingPathComponent("tree-out"))
            }
            // clonePackage & mergeFiles & copyFilesDirectory skip symlinks without copying outside target.
            let clonedPkg = sandbox.folder.appendingPathComponent("cloned.fdconv", isDirectory: true)
            _ = try FilesCopy.clonePackage(src, to: clonedPkg)
            #expect(F.exists(ConversationPackage.filesURL(package: clonedPkg).appendingPathComponent("safe.txt")))
            #expect(!F.exists(ConversationPackage.filesURL(package: clonedPkg).appendingPathComponent("escape.txt")))

            let mergedDst = try F.package(id: id, entries: ["m1"], root: sandbox.folder.appendingPathComponent("merged"))
            try ConversationPackage.mergeFiles(from: src, into: mergedDst)
            #expect(F.exists(ConversationPackage.filesURL(package: mergedDst).appendingPathComponent("safe.txt")))
            #expect(!F.exists(ConversationPackage.filesURL(package: mergedDst).appendingPathComponent("escape.txt")))

            // copyFilesDirectory refuses undownloaded .icloud placeholders instead of cloning them into a duplicated package.
            try FileManager.default.removeItem(at: linkURL)
            _ = try F.placeholder(for: srcFiles.appendingPathComponent("evicted.log"))
            let dupDst = sandbox.folder.appendingPathComponent("dup.fdconv", isDirectory: true)
            let err = #expect(throws: DataAreaError.self) {
                try FDConvStore.copyPackage(src, to: dupDst)
            }
            if case .notDownloaded? = err {
                // expected
            } else {
                Issue.record("expected DataAreaError.notDownloaded, got \(String(describing: err))")
            }
            #expect(!F.exists(dupDst))
        }
    }

    @Test
    func `DataAreaItems unwraps CocoaError POSIX underlying errors and ConversationConflicts resolves per-file versions in files`() throws {
        // Unwrapping CocoaError wrapping NSPOSIXErrorDomain EDEADLK & ENOENT.
        let cocoaEDEADLK = NSError(
            domain: NSCocoaErrorDomain,
            code: NSFileReadUnknownError,
            userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(EDEADLK))],
        )
        let cocoaENOENT = NSError(
            domain: NSCocoaErrorDomain,
            code: NSFileReadNoSuchFileError,
            userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT))],
        )
        #expect(DataAreaItems.isEvicted(cocoaEDEADLK))
        #expect(DataAreaItems.isEvictedOrMissing(cocoaEDEADLK))
        #expect(DataAreaItems.isEvictedOrMissing(cocoaENOENT))
        #expect(!DataAreaItems.isEvicted(cocoaENOENT))
        #expect(DataAreaItems.isEvicted(POSIXError(.EDEADLK)))

        // Per-file NSFileVersion conflict inside files/.
        try Sandbox.with("per-file-conflict") { sandbox in
            let versions = FakeVersionProvider()
            let area = try ConvArea.area(sandbox, versions: versions)
            let id = F.newId()
            let pkg = try F.package(id: id, entries: ["m1"], root: area.conversationsURL)
            let targetFile = ConversationPackage.filesURL(package: pkg).appendingPathComponent("notes/spec.md")
            try Self.writeFile("local-spec", to: targetFile)
            let conflictCopy = sandbox.folder.appendingPathComponent("spec-conflict.md")
            try Self.writeFile("remote-spec", to: conflictCopy)
            versions.add(DataAreaConflictVersion(id: "v-file-1", url: conflictCopy, modificationDate: nil, savingComputer: "Mac"), of: targetFile)

            #expect(try ConversationConflicts.resolve(package: pkg, versions: versions))
            #expect(versions.conflictVersions(of: targetFile).isEmpty)
            #expect(try String(contentsOf: targetFile, encoding: .utf8) == "local-spec")
            let conflictSibling = targetFile.deletingLastPathComponent().appendingPathComponent("spec (conflict).md")
            #expect(try String(contentsOf: conflictSibling, encoding: .utf8) == "remote-spec")
        }
    }

    @Test
    func `FilesRequestArchive hardens case-only rename recovery, ancestor conflicts, type mismatch, and FilesUnsavedFolder keeps user fdmodel directories`() throws {
        try Sandbox.with("requests-harden") { sandbox in
            let area = try ConvArea.area(sandbox)
            let id = F.newId()
            let pkg = try F.package(id: id, entries: ["m1"], root: area.conversationsURL)
            let relPkg = try #require(FDConvStore.relativePath(ofPackage: pkg, root: area.conversationsURL))
            let filesDir = ConversationPackage.filesURL(package: pkg)
            let secretStore = SecretStore(backend: FakeKeychainBackend())

            // 1. Deterministic crash recovery for same-parent case-only rename.
            let renameReq = FilesRequest(
                id: "req-case-1",
                areaId: "a1",
                createdMs: F.creationMs + 10,
                action: .moveConversationFile,
                path: relPkg,
                conversationId: id,
                subpath: "notes.txt",
                destinationSubpath: "Notes.txt",
            )
            try Self.writeFile("recovered-body", to: filesDir.appendingPathComponent(".fd-rename-\(renameReq.id)"))
            let recovered = try FilesRequestArchive.carryOut(renameReq, payload: sandbox.folder, in: area, secretStore: secretStore)
            if case .done = recovered {} else { Issue.record("expected .done on rename recovery, got \(recovered)") }
            #expect(try String(contentsOf: filesDir.appendingPathComponent("Notes.txt"), encoding: .utf8) == "recovered-body")

            // 2. Write payload refuses replacing an existing directory with a regular file.
            try FileManager.default.createDirectory(at: filesDir.appendingPathComponent("folder", isDirectory: true), withIntermediateDirectories: true)
            let filePayload = sandbox.folder.appendingPathComponent("single.txt")
            try Self.writeFile("not-a-dir", to: filePayload)
            let writeOverDirReq = FilesRequest(
                areaId: "a1",
                createdMs: F.creationMs + 20,
                action: .writeConversationFile,
                path: relPkg,
                conversationId: id,
                subpath: "folder",
                payloadIsDirectory: false,
            )
            let typeConflict = try FilesRequestArchive.carryOut(writeOverDirReq, payload: filePayload, in: area, secretStore: secretStore)
            if case .superseded = typeConflict {} else { Issue.record("expected .superseded when file overwrites dir, got \(typeConflict)") }

            // 3. Ancestor regular file conflict supersedes cleanly instead of failing repeatedly.
            try Self.writeFile("blocking-file", to: filesDir.appendingPathComponent("blocker"))
            let underBlockerReq = FilesRequest(
                areaId: "a1",
                createdMs: F.creationMs + 30,
                action: .createConversationDirectory,
                path: relPkg,
                conversationId: id,
                subpath: "blocker/child",
            )
            let ancestorConflict = try FilesRequestArchive.carryOut(underBlockerReq, payload: sandbox.folder, in: area, secretStore: secretStore)
            if case .superseded = ancestorConflict {} else { Issue.record("expected .superseded on non-dir ancestor, got \(ancestorConflict)") }

            // 4. Evicted ancestor returns .waiting on delete instead of silently dropping the delete.
            let evictedParent = filesDir.appendingPathComponent("evicted-dir")
            _ = try F.placeholder(for: evictedParent)
            let deleteInEvictedReq = FilesRequest(
                areaId: "a1",
                createdMs: F.creationMs + 40,
                action: .deleteConversationFile,
                path: relPkg,
                conversationId: id,
                subpath: "evicted-dir/item.txt",
            )
            let deleteWaiting = try FilesRequestArchive.carryOut(deleteInEvictedReq, payload: sandbox.folder, in: area, secretStore: secretStore)
            if case .waiting = deleteWaiting {} else { Issue.record("expected .waiting for evicted ancestor, got \(deleteWaiting)") }

            // 5. FilesUnsavedFolder with secretStripping == .none preserves a directory named *.fdmodel without EISDIR.
            let userModelDir = sandbox.folder.appendingPathComponent("custom.fdmodel", isDirectory: true)
            try Self.writeFile("inside-dir", to: userModelDir.appendingPathComponent("readme.txt"))
            let stateDir = sandbox.folder.appendingPathComponent("State", isDirectory: true)
            try FilesUnsavedFolder.keep(userModelDir, as: "custom.fdmodel", atMs: 123, stateFolder: stateDir, secretStripping: .none)
            let unsavedDir = stateDir.appendingPathComponent(FileProviderBridgeContract.unsavedFolderName, isDirectory: true)
            let kept = try FileManager.default.contentsOfDirectory(atPath: unsavedDir.path)
            #expect(kept.count == 1 && kept[0].hasSuffix("-custom.fdmodel"))
        }
    }

    // MARK: 8. Final Review Edge Cases (Conflicts, Containment, Case-Only Collision, Exclusive Copy)

    @Test
    func `ConversationConflicts preserves invalid-path and symlink per-file conflict versions and mergeSingleFile reports resolution`() throws {
        try Sandbox.with("invalid-conflict-preserved") { sandbox in
            let versions = FakeVersionProvider()
            let area = try ConvArea.area(sandbox, versions: versions)
            let id = F.newId()
            let pkg = try F.package(id: id, entries: ["m1"], root: area.conversationsURL)
            let filesDir = ConversationPackage.filesURL(package: pkg)

            // 1. Invalid top-level path (`files/conversation.jsonl`) conflict version must NEVER be deleted.
            let invalidFile = filesDir.appendingPathComponent("conversation.jsonl")
            try Self.writeFile("local-shadow", to: invalidFile)
            let invalidConflictCopy = sandbox.folder.appendingPathComponent("invalid-conflict.jsonl")
            try Self.writeFile("remote-shadow", to: invalidConflictCopy)
            versions.add(
                DataAreaConflictVersion(id: "v-invalid", url: invalidConflictCopy, modificationDate: nil, savingComputer: "Mac"),
                of: invalidFile,
            )

            #expect(try ConversationConflicts.resolve(package: pkg, versions: versions) == false)
            #expect(versions.conflictVersions(of: invalidFile).count == 1, "unmerged invalid-path conflict version must stay")
            #expect(try ConversationPackage.mergeSingleFile(from: invalidConflictCopy, relativePath: "conversation.jsonl", into: pkg) == false)

            // 2. Symlink conflict source on a valid file must NOT be marked resolved or removed.
            let validFile = filesDir.appendingPathComponent("real.txt")
            try Self.writeFile("local-real", to: validFile)
            let outsideTarget = sandbox.folder.appendingPathComponent("outside.txt")
            try Self.writeFile("outside-bytes", to: outsideTarget)
            let symlinkConflict = sandbox.folder.appendingPathComponent("symlink-conflict.txt")
            try FileManager.default.createSymbolicLink(at: symlinkConflict, withDestinationURL: outsideTarget)
            versions.add(
                DataAreaConflictVersion(id: "v-symlink", url: symlinkConflict, modificationDate: nil, savingComputer: "Mac"),
                of: validFile,
            )

            #expect(try ConversationPackage.mergeSingleFile(from: symlinkConflict, relativePath: "real.txt", into: pkg) == false)
            #expect(try ConversationConflicts.resolve(package: pkg, versions: versions) == false)
            #expect(versions.conflictVersions(of: validFile).count == 1, "symlink conflict version must stay unremoved")
            #expect(!F.exists(filesDir.appendingPathComponent("real (conflict).txt")))
        }
    }

    @Test
    func `filesAreContained skips symlinks and invalid-path names matching mergeFiles`() throws {
        try Sandbox.with("contained-skips-invalid-and-symlinks") { sandbox in
            let id = F.newId()
            let src = try F.package(id: id, entries: ["m1"], root: sandbox.folder.appendingPathComponent("src"))
            let dst = try F.package(id: id, entries: ["m1"], root: sandbox.folder.appendingPathComponent("dst"))
            let srcFiles = ConversationPackage.filesURL(package: src)

            let outsideDir = sandbox.folder.appendingPathComponent("outside-dir", isDirectory: true)
            try Self.writeFile("secret", to: outsideDir.appendingPathComponent("secret.txt"))
            try Self.writeFile("ok", to: srcFiles.appendingPathComponent("sub/ok.txt"))
            try Self.writeFile("shadow-jsonl", to: srcFiles.appendingPathComponent("conversation.jsonl"))
            try FileManager.default.createSymbolicLink(
                at: srcFiles.appendingPathComponent("escape.txt"),
                withDestinationURL: outsideDir.appendingPathComponent("secret.txt"),
            )
            try FileManager.default.createSymbolicLink(
                at: srcFiles.appendingPathComponent("escape-dir"),
                withDestinationURL: outsideDir,
            )

            try ConversationPackage.mergeFiles(from: src, into: dst, preserveConflicts: true, validatePaths: true)
            #expect(F.exists(ConversationPackage.filesURL(package: dst).appendingPathComponent("sub/ok.txt")))
            #expect(!F.exists(ConversationPackage.filesURL(package: dst).appendingPathComponent("conversation.jsonl")))
            #expect(!F.exists(ConversationPackage.filesURL(package: dst).appendingPathComponent("escape.txt")))
            #expect(!F.exists(ConversationPackage.filesURL(package: dst).appendingPathComponent("escape-dir")))
            #expect(ConversationPackage.filesAreContained(from: src, in: dst))

            // Symlinked `files/` root is also skipped cleanly by filesAreContained.
            let symlinkRootPkg = try F.package(id: id, entries: ["m1"], root: sandbox.folder.appendingPathComponent("symroot"))
            let emptyDst = try F.package(id: id, entries: ["m1"], root: sandbox.folder.appendingPathComponent("empty-dst"))
            try FileManager.default.createSymbolicLink(at: ConversationPackage.filesURL(package: symlinkRootPkg), withDestinationURL: outsideDir)
            #expect(ConversationPackage.filesAreContained(from: symlinkRootPkg, in: emptyDst))
        }
    }

    @Test
    func `FilesRequestArchive case-only same-parent rename guards notDownloaded placeholder and distinct-inode target`() throws {
        try Sandbox.with("case-only-collision") { sandbox in
            let area = try ConvArea.area(sandbox)
            let id = F.newId()
            let pkg = try F.package(id: id, entries: ["m1"], root: area.conversationsURL)
            let relPkg = try #require(FDConvStore.relativePath(ofPackage: pkg, root: area.conversationsURL))
            let filesDir = ConversationPackage.filesURL(package: pkg)
            let secretStore = SecretStore(backend: FakeKeychainBackend())

            let srcURL = filesDir.appendingPathComponent("notes.txt")
            let dstURL = filesDir.appendingPathComponent("Notes.txt")
            try Self.writeFile("source-body", to: srcURL)
            let placeholderURL = try F.placeholder(for: dstURL)

            // 1. Target `.Notes.txt.icloud` placeholder -> returns .waiting(dstURL) and leaves source untouched.
            let renameReq = FilesRequest(
                id: "req-case-collide-1",
                areaId: "a1",
                createdMs: F.creationMs + 10,
                action: .moveConversationFile,
                path: relPkg,
                conversationId: id,
                subpath: "notes.txt",
                destinationSubpath: "Notes.txt",
            )
            let waiting = try FilesRequestArchive.carryOut(renameReq, payload: sandbox.folder, in: area, secretStore: secretStore)
            #expect(waiting == .waiting(dstURL))
            #expect(try String(contentsOf: srcURL, encoding: .utf8) == "source-body")
            #expect(FilesRequestArchive.caseOnlySameParentConflict(srcURL: srcURL, dstURL: dstURL, dstStatus: .notDownloaded) == .waiting(dstURL))
            try FileManager.default.removeItem(at: placeholderURL)

            // 2. Distinct inode target occupying the destination -> returns .superseded instead of throwing fileWriteFileExists.
            let otherFile = filesDir.appendingPathComponent("distinct.txt")
            try Self.writeFile("existing-target", to: otherFile)
            let distinctConflict = FilesRequestArchive.caseOnlySameParentConflict(srcURL: srcURL, dstURL: otherFile, dstStatus: .downloaded)
            if case .superseded? = distinctConflict {} else {
                Issue.record("expected .superseded for distinct inode target, got \(String(describing: distinctConflict))")
            }
            // Same inode (case-insensitive alias to self) has no conflict.
            #expect(FilesRequestArchive.caseOnlySameParentConflict(srcURL: srcURL, dstURL: srcURL, dstStatus: .downloaded) == nil)

            // On genuinely case-sensitive APFS where case-differing siblings can coexist with distinct inodes,
            // verify carryOut itself returns .superseded end-to-end (iOS Simulator on a case-insensitive host
            // simulates ENOENT on lstat("A") while rejecting open("A", O_CREAT) with EEXIST).
            let probeDir = sandbox.folder.appendingPathComponent("case-probe", isDirectory: true)
            let probeLower = probeDir.appendingPathComponent("a")
            let probeUpper = probeDir.appendingPathComponent("A")
            try Self.writeFile("a", to: probeLower)
            let canCoexistDistinctCase: Bool = {
                guard (try? Self.writeFile("A", to: probeUpper)) != nil else { return false }
                var lowerStat = stat(), upperStat = stat()
                guard lstat(probeLower.path, &lowerStat) == 0, lstat(probeUpper.path, &upperStat) == 0 else {
                    return false
                }
                return lowerStat.st_ino != upperStat.st_ino
            }()
            if canCoexistDistinctCase {
                try Self.writeFile("existing-upper", to: dstURL)
                let outcome = try FilesRequestArchive.carryOut(renameReq, payload: sandbox.folder, in: area, secretStore: secretStore)
                if case .superseded = outcome {} else {
                    Issue.record("expected .superseded on case-sensitive distinct target, got \(outcome)")
                }
                #expect(try String(contentsOf: srcURL, encoding: .utf8) == "source-body")
                #expect(try String(contentsOf: dstURL, encoding: .utf8) == "existing-upper")
            }
        }
    }

    @Test
    func `FilesCopy clone and copyFileExclusive preserve existing destination on EEXIST`() throws {
        try Sandbox.with("copyfile-excl") { sandbox in
            let src = sandbox.folder.appendingPathComponent("src.txt")
            let existingDst = sandbox.folder.appendingPathComponent("existing.txt")
            let freshDst = sandbox.folder.appendingPathComponent("fresh.txt")
            try Self.writeFile("new-bytes", to: src)
            try Self.writeFile("keep-existing", to: existingDst)

            let cloneErr = #expect(throws: POSIXError.self) {
                try FilesCopy.clone(src, to: existingDst)
            }
            #expect(cloneErr?.code == .EEXIST)
            #expect(try String(contentsOf: existingDst, encoding: .utf8) == "keep-existing")

            let fallbackErr = #expect(throws: POSIXError.self) {
                try FilesCopy.copyFileExclusive(src, to: existingDst)
            }
            #expect(fallbackErr?.code == .EEXIST)
            #expect(try String(contentsOf: existingDst, encoding: .utf8) == "keep-existing", "copyFileExclusive must never unlink or overwrite existing destination on EEXIST")

            try FilesCopy.copyFileExclusive(src, to: freshDst)
            #expect(try String(contentsOf: freshDst, encoding: .utf8) == "new-bytes")
        }
    }
}
