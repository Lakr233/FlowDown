import CryptoKit
import Darwin
import Foundation
import os

/// The `.fdconv` file package (mapping v2 section 1):
///
///     <root>/2026-12/2026-12-15/08-04-27-a1b2c3d4.fdconv/
///         conversation.jsonl
///         attachments/<sha256>.<ext>
///
/// Folder and package names come from the conversation's creation time in UTC and the app never changes them;
/// the user can, so a package is found by the id in its header when it is not at its path (`FDConvStore.locatePackage`).
public enum ConversationPackage {
    public static let deletedDirectoryName = "Deleted"

    /// `<first 8 of the lowercased id without hyphens>`.
    public static func shortId(_ conversationId: String) -> String {
        String(conversationId.lowercased().filter { $0 != "-" }.prefix(8))
    }

    /// `yyyy-MM/yyyy-MM-dd/HH-mm-ss-<id8>.fdconv`, UTC.
    public static func relativePath(conversationId: String, creationMilliseconds ms: Int64) -> String {
        let c = ConversationTimestamp.components(milliseconds: ms)
        let pad = ConversationTimestamp.pad
        let month = pad(c.year, 4) + "-" + pad(c.month, 2)
        let day = month + "-" + pad(c.day, 2)
        let name = pad(c.hour, 2) + "-" + pad(c.minute, 2) + "-" + pad(c.second, 2) + "-" + shortId(conversationId)
        return month + "/" + day + "/" + name + "." + ConversationFileFormat.packageExtension
    }

    /// Whether `name` (without its extension) has the form the app gives packages, `HH-mm-ss-<8 of an id>`; any other name was
    /// given by the user.
    static func isAppGivenName(_ name: String) -> Bool {
        let parts = name.split(separator: "-", omittingEmptySubsequences: false)
        return parts.count == 4 && parts[0 ..< 3].allSatisfy { $0.count == 2 && $0.allSatisfy(\.isNumber) } && parts[3].count == 8
    }

    public static func packageURL(root: URL, conversationId: String, creationMilliseconds ms: Int64) -> URL {
        root.appendingPathComponent(relativePath(conversationId: conversationId, creationMilliseconds: ms), isDirectory: true)
    }

    /// The `yyyy-MM` month folder component of a package relative path, or empty when it does not follow the layout.
    public static func monthKey(fromRelativePath relativePath: String) -> String {
        let first = relativePath.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: true).first
        return first.map(String.init) ?? ""
    }

    /// Parses the UTC creation timestamp (milliseconds, second precision) from a package relative path
    /// `yyyy-MM/yyyy-MM-dd/HH-mm-ss-<id8>.fdconv`. Used to display a date and newest-first order for a package
    /// that is not downloaded yet and whose jsonl header has not been read.
    public static func creationMilliseconds(fromRelativePath relativePath: String) -> Int64? {
        let parts = relativePath.split(separator: "/", omittingEmptySubsequences: true)
        guard parts.count >= 3 else { return nil }
        let dayParts = parts[parts.count - 2].split(separator: "-")
        let name = parts[parts.count - 1]
        let timeParts = name.split(separator: "-")
        guard dayParts.count == 3, timeParts.count >= 3,
              let year = Int(dayParts[0]), let month = Int(dayParts[1]), let day = Int(dayParts[2]),
              let hour = Int(timeParts[0]), let minute = Int(timeParts[1]), let second = Int(timeParts[2]),
              (1 ... 12).contains(month), (1 ... 31).contains(day),
              (0 ... 23).contains(hour), (0 ... 59).contains(minute), (0 ... 59).contains(second)
        else { return nil }
        var components = DateComponents()
        components.calendar = Calendar(identifier: .gregorian)
        components.timeZone = TimeZone(secondsFromGMT: 0)
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        components.second = second
        guard let date = components.date else { return nil }
        return ConversationTimestamp.milliseconds(of: date)
    }

    /// The deletion marker `Deleted/<conversation id>` beside the root: `{"deletedAt":<ms>}`, or an empty file (written
    /// before step 3, or by hand), which says no time (`ConversationDeletion`).
    public static func deletedMarkerURL(root: URL, conversationId: String) -> URL {
        root.deletingLastPathComponent()
            .appendingPathComponent(deletedDirectoryName, isDirectory: true)
            .appendingPathComponent(conversationId.lowercased(), isDirectory: false)
    }

    public static func jsonlURL(package: URL) -> URL {
        package.appendingPathComponent(ConversationFileFormat.jsonlFileName, isDirectory: false)
    }

    public static func attachmentURL(package: URL, fileName: String) -> URL {
        package.appendingPathComponent(ConversationFileFormat.attachmentsDirectoryName, isDirectory: true)
            .appendingPathComponent(fileName, isDirectory: false)
    }

    public static func filesURL(package: URL) -> URL {
        package.appendingPathComponent(ConversationFileFormat.filesDirectoryName, isDirectory: true)
    }

    /// Rejects true Unicode control characters (`Cc`) and explicit bidirectional override/isolate controls
    /// while permitting harmless format joiners such as ZWJ (`U+200D`) and ZWNJ (`U+200C`) used in emoji sequences.
    public static func isForbiddenControlScalar(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.properties.generalCategory == .control { return true }
        switch scalar.value {
        case 0x061C, // ARABIC LETTER MARK
             0x200E, // LEFT-TO-RIGHT MARK
             0x200F, // RIGHT-TO-LEFT MARK
             0x202A ... 0x202E, // BIDI EMBEDDING / OVERRIDE / PDF
             0x2066 ... 0x2069: // BIDI ISOLATES / PDI
            return true
        default:
            return false
        }
    }

    /// Validates and normalizes a relative path under a conversation package's `files/` folder.
    /// Rejects empty paths, leading `/`, backslashes, NUL or control/bidi characters, `.` / `..`, hidden dot-prefixed
    /// segments, overlong segments (> 255 UTF-8 bytes), and top-level `conversation.jsonl` (case-insensitive).
    public static func normalizedConversationFileRelativePath(_ raw: String) -> String? {
        guard !raw.isEmpty, !raw.hasPrefix("/"), !raw.contains("\\"), !raw.contains("\0") else { return nil }
        guard !raw.unicodeScalars.contains(where: isForbiddenControlScalar) else { return nil }
        let parts = raw.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !parts.isEmpty else { return nil }
        for part in parts {
            guard !part.isEmpty, part != ".", part != "..", !part.hasPrefix("."), part.utf8.count <= 255 else {
                return nil
            }
        }
        if parts[0].caseInsensitiveCompare(ConversationFileFormat.jsonlFileName) == .orderedSame {
            return nil
        }
        return parts.joined(separator: "/")
    }

    /// Resolves a validated relative path inside `<package>/files/`. Returns nil if the path is invalid.
    public static func conversationFileURL(package: URL, relativePath: String) -> URL? {
        guard let normalized = normalizedConversationFileRelativePath(relativePath) else { return nil }
        let base = filesURL(package: package)
        let parts = normalized.split(separator: "/").map(String.init)
        var url = base
        for (index, part) in parts.enumerated() {
            url.appendPathComponent(part, isDirectory: index < parts.count - 1)
        }
        return url
    }

    /// Sanitizes a preferred filename for storage at the top level of `<package>/files/`.
    /// Strips illegal path/control characters, trims leading/trailing dots and spaces, avoids `conversation.jsonl`
    /// case-insensitively, and clamps the UTF-8 byte length to at most 200 bytes while preserving the file extension.
    public static func sanitizedConversationFileName(_ preferredName: String?, fallback: String = "attachment.txt") -> String {
        let maxUTF8Bytes = 200
        func clean(_ input: String) -> String {
            let nfc = input.precomposedStringWithCanonicalMapping
            var scalars = String.UnicodeScalarView()
            scalars.reserveCapacity(nfc.unicodeScalars.count)
            for scalar in nfc.unicodeScalars {
                if scalar == "/" || scalar == ":" || scalar == "\\" || scalar.value == 0 || isForbiddenControlScalar(scalar) {
                    scalars.append("-")
                } else {
                    scalars.append(scalar)
                }
            }
            var result = String(scalars)
            while let first = result.first, first == "." || first.isWhitespace {
                result.removeFirst()
            }
            while let last = result.last, last == "." || last.isWhitespace {
                result.removeLast()
            }
            return result
        }
        func truncateUTF8(_ text: String, limit: Int) -> String {
            guard limit > 0 else { return "" }
            if text.utf8.count <= limit { return text }
            var out = ""
            var used = 0
            for ch in text {
                let count = ch.utf8.count
                if used + count > limit { break }
                out.append(ch)
                used += count
            }
            while let last = out.last, last == "." || last.isWhitespace {
                out.removeLast()
            }
            return out
        }
        func clamp(_ name: String) -> String {
            let ns = name as NSString
            let ext = ns.pathExtension
            let stem = ns.deletingPathExtension
            let hasExt = !ext.isEmpty && ext.utf8.count <= 20 && !stem.isEmpty
            if hasExt {
                let suffix = ".\(ext)"
                let budget = max(1, maxUTF8Bytes - suffix.utf8.count)
                let trimmedStem = truncateUTF8(stem, limit: budget)
                let safeStem = trimmedStem.isEmpty ? "attachment" : trimmedStem
                return safeStem + suffix
            }
            let trimmed = truncateUTF8(name, limit: maxUTF8Bytes)
            return trimmed.isEmpty ? "attachment.txt" : trimmed
        }

        let cleanedFallback = clean(fallback)
        let safeFallback = cleanedFallback.isEmpty ? "attachment.txt" : clamp(cleanedFallback)
        var candidate = clean(preferredName ?? "")
        if candidate.isEmpty || candidate == "." || candidate == ".." {
            candidate = safeFallback
        } else {
            candidate = clamp(candidate)
        }
        if candidate.caseInsensitiveCompare(ConversationFileFormat.jsonlFileName) == .orderedSame {
            candidate = "conversation-file.jsonl"
        }
        if normalizedConversationFileRelativePath(candidate) == nil {
            return "attachment.txt"
        }
        return candidate
    }

    // MARK: Streaming `files/` Operations

    /// Copies a regular file into `destination` atomically via `itemReplacementDirectory` and `FilesCopy.clone`,
    /// never loading the file into memory.
    public static func writeFileAtomically(from source: URL, to destination: URL) throws {
        let manager = FileManager.default
        try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let folder = try manager.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: destination, create: true)
        defer { try? manager.removeItem(at: folder) }
        let temporary = folder.appendingPathComponent(destination.lastPathComponent, isDirectory: false)
        try FilesCopy.clone(source, to: temporary)
        let fd = open(temporary.path, O_RDONLY)
        if fd >= 0 {
            _ = fsync(fd)
            close(fd)
        }
        guard rename(temporary.path, destination.path) == 0 else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: destination.path, NSUnderlyingErrorKey: POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)])
        }
    }

    public static func isSymbolicLink(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFLNK
    }

    /// Copies a regular file or directory tree from `source` to non-existent `destination` streaming file by file.
    /// Refuses symbolic links so traversal never loops or escapes outside the source tree.
    public static func copyTreeStreaming(from source: URL, to destination: URL) throws {
        let manager = FileManager.default
        guard !isSymbolicLink(source) else {
            throw FilesChangeError.invalidDocument("symbolic links are not supported")
        }
        var isDir: ObjCBool = false
        guard manager.fileExists(atPath: source.path, isDirectory: &isDir) else {
            throw CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: source.path])
        }
        if !isDir.boolValue {
            try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FilesCopy.clone(source, to: destination)
            return
        }
        try manager.createDirectory(at: destination, withIntermediateDirectories: true)
        let names = try manager.contentsOfDirectory(atPath: source.path).sorted()
        for name in names where !name.hasPrefix(".") {
            try copyTreeStreaming(from: source.appendingPathComponent(name), to: destination.appendingPathComponent(name))
        }
    }

    /// Recursively copies `sourcePackage/files/` into `destinationPackage/files/` (preserving empty subdirectories,
    /// streaming regular files via `FilesCopy.clone`, never filtering through `AttachmentCleanup`, never following
    /// symlinks, and never cloning bare `.icloud` placeholders). Throws `DataAreaError.notDownloaded` before mutating
    /// if any item under `sourcePackage/files/` is not downloaded yet.
    static func copyFilesDirectory(from sourcePackage: URL, to destinationPackage: URL) throws {
        let manager = FileManager.default
        let sourceFiles = filesURL(package: sourcePackage)
        guard !isSymbolicLink(sourceFiles) else { return }
        let sourceStatus = DataAreaItems.withoutMaterializing { DataAreaItems.status(of: sourceFiles) }
        switch sourceStatus {
        case .missing:
            return
        case .notDownloaded:
            throw DataAreaError.notDownloaded(path: sourceFiles.path)
        case .downloaded:
            break
        }
        if let firstMissing = try undownloadedFiles(in: sourcePackage).first {
            throw DataAreaError.notDownloaded(path: firstMissing.path)
        }
        let destinationFiles = filesURL(package: destinationPackage)
        func copyFolder(_ src: URL, to dst: URL) throws {
            guard !isSymbolicLink(src) else { return }
            try manager.createDirectory(at: dst, withIntermediateDirectories: true)
            let items: [DataAreaItem]
            do {
                items = try DataAreaItems.withoutMaterializing { try DataAreaItems.contents(of: src) }
            } catch {
                if DataAreaItems.isEvicted(error) {
                    throw DataAreaError.notDownloaded(path: src.path)
                }
                throw error
            }
            for item in items {
                guard item.status == .downloaded else {
                    throw DataAreaError.notDownloaded(path: item.url.path)
                }
                guard !isSymbolicLink(item.url) else { continue }
                let dstItem = dst.appendingPathComponent(item.name, isDirectory: item.isDirectory)
                if item.isDirectory {
                    try copyFolder(item.url, to: dstItem)
                } else {
                    do {
                        try FilesCopy.clone(item.url, to: dstItem)
                    } catch {
                        if DataAreaItems.isEvicted(error) {
                            throw DataAreaError.notDownloaded(path: item.url.path)
                        }
                        throw error
                    }
                }
            }
        }
        try copyFolder(sourceFiles, to: destinationFiles)
    }

    /// Lists every entry inside `package/files/` that is not downloaded yet (recursive, without materializing).
    static func undownloadedFiles(in package: URL) throws -> [URL] {
        try DataAreaItems.withoutMaterializing {
            let root = filesURL(package: package)
            guard !isSymbolicLink(root) else { return [] }
            switch DataAreaItems.status(of: root) {
            case .missing: return []
            case .notDownloaded: return [root]
            case .downloaded: break
            }
            var missing: [URL] = []
            func walk(_ dir: URL) throws {
                guard !isSymbolicLink(dir) else { return }
                let items: [DataAreaItem]
                do {
                    items = try DataAreaItems.contents(of: dir)
                } catch CocoaError.fileReadNoSuchFile {
                    return
                } catch {
                    if DataAreaItems.isEvicted(error) {
                        missing.append(dir)
                        return
                    }
                    throw error
                }
                for item in items {
                    if item.status == .notDownloaded {
                        missing.append(item.url)
                    } else if item.isDirectory, !isSymbolicLink(item.url) {
                        try walk(item.url)
                    }
                }
            }
            try walk(root)
            return missing
        }
    }

    private static func splitConflictName(_ name: String) -> (stem: String, ext: String) {
        let ns = name as NSString
        let ext = ns.pathExtension
        let stem = ns.deletingPathExtension
        if !ext.isEmpty, ext.utf8.count <= 20, !stem.isEmpty {
            return (stem, ext)
        }
        return (name, "")
    }

    private static func conflictName(for originalName: String, index: Int) -> String {
        let (stem, ext) = splitConflictName(originalName)
        let suffix = index == 1 ? " (conflict)" : " (conflict \(index))"
        let extPart = ext.isEmpty ? "" : ".\(ext)"
        let budget = max(1, 255 - suffix.utf8.count - extPart.utf8.count)
        var trimmed = stem
        if trimmed.utf8.count > budget {
            var out = ""
            var used = 0
            for ch in trimmed {
                let count = ch.utf8.count
                if used + count > budget { break }
                out.append(ch)
                used += count
            }
            trimmed = out.isEmpty ? "file" : out
        }
        return trimmed + suffix + extPart
    }

    private static func isConflictSibling(_ candidate: String, of original: String) -> Bool {
        let (_, ext) = splitConflictName(original)
        let (cStem, cExt) = splitConflictName(candidate)
        guard cExt.caseInsensitiveCompare(ext) == .orderedSame else { return false }
        if cStem.hasSuffix(" (conflict)") {
            return candidate.caseInsensitiveCompare(conflictName(for: original, index: 1)) == .orderedSame
        }
        guard let markerRange = cStem.range(of: " (conflict ", options: .backwards),
              cStem.hasSuffix(")")
        else { return false }
        let digits = cStem[markerRange.upperBound ..< cStem.index(before: cStem.endIndex)]
        guard let index = Int(digits), index >= 2 else { return false }
        return candidate.caseInsensitiveCompare(conflictName(for: original, index: index)) == .orderedSame
    }

    /// Merges a single regular file (such as a per-file `NSFileVersion` conflict version inside `files/`)
    /// into `destinationPackage/files/<relativePath>`, preserving differing bytes alongside as `<stem> (conflict).<ext>`.
    /// Returns `true` if `sourceFile` was resolved into `destinationPackage/files/`, or `false` when skipped
    /// (such as for a symbolic link or invalid relative path) so unmerged conflict versions are never deleted.
    @discardableResult
    static func mergeSingleFile(
        from sourceFile: URL,
        relativePath: String,
        into destinationPackage: URL,
        preserveConflicts: Bool = true,
    ) throws -> Bool {
        guard !isSymbolicLink(sourceFile),
              let dstItem = conversationFileURL(package: destinationPackage, relativePath: relativePath)
        else { return false }
        let manager = FileManager.default
        let dstDir = dstItem.deletingLastPathComponent()
        try manager.createDirectory(at: dstDir, withIntermediateDirectories: true)
        let dstStatus = DataAreaItems.withoutMaterializing { DataAreaItems.status(of: dstItem) }
        var dstIsDir: ObjCBool = false
        let dstExists = dstStatus == .downloaded && manager.fileExists(atPath: dstItem.path, isDirectory: &dstIsDir)
        if dstStatus == .missing {
            try writeFileAtomically(from: sourceFile, to: dstItem)
            return true
        } else if dstExists, !dstIsDir.boolValue {
            if try !ConversationAttachmentFile.filesHaveEqualContent(sourceFile, dstItem) {
                guard preserveConflicts else { return false }
                try writeConflictFile(from: sourceFile, originalName: dstItem.lastPathComponent, into: dstDir)
            }
            return true
        } else if preserveConflicts {
            try writeConflictFile(from: sourceFile, originalName: dstItem.lastPathComponent, into: dstDir)
            return true
        }
        return false
    }

    private static func writeConflictFile(from srcFile: URL, originalName: String, into dstDir: URL) throws {
        let manager = FileManager.default
        let srcHash = try ConversationAttachmentFile.sha256Hex(fileAt: srcFile)
        var index = 1
        while true {
            let candidateName = conflictName(for: originalName, index: index)
            let candidateURL = dstDir.appendingPathComponent(candidateName, isDirectory: false)
            let status = DataAreaItems.withoutMaterializing { DataAreaItems.status(of: candidateURL) }
            if status == .missing {
                try writeFileAtomically(from: srcFile, to: candidateURL)
                return
            }
            var isDir: ObjCBool = false
            if status == .downloaded, manager.fileExists(atPath: candidateURL.path, isDirectory: &isDir), !isDir.boolValue {
                if (try? ConversationAttachmentFile.sha256Hex(fileAt: candidateURL)) == srcHash {
                    return
                }
            }
            index += 1
        }
    }

    /// Recursively merges `sourcePackage/files/` into `destinationPackage/files/` using streaming copies and SHA-256
    /// comparisons (never loading large files into memory and never following symbolic links).
    /// - When `skipUndownloaded` is false, throws `DataAreaError.notDownloaded` before mutating if any entry under
    ///   `sourcePackage/files/` is undownloaded.
    /// - When `skipUndownloaded` is true, records skipped relative paths and continues merging downloaded entries.
    /// - When `validatePaths` is true, skips entries whose relative path fails `normalizedConversationFileRelativePath`
    ///   (such as top-level `files/conversation.jsonl` in externally imported packages).
    /// - When the same relative path exists in both with differing bytes and `preserveConflicts` is true, preserves BOTH
    ///   files by writing the source copy alongside as `<stem> (conflict).<ext>` / `<stem> (conflict 2).<ext>` (skipping
    ///   duplicates with matching SHA-256).
    @discardableResult
    static func mergeFiles(
        from sourcePackage: URL,
        into destinationPackage: URL,
        preserveConflicts: Bool = true,
        skipUndownloaded: Bool = false,
        validatePaths: Bool = false,
    ) throws -> [String] {
        let manager = FileManager.default
        let sourceFiles = filesURL(package: sourcePackage)
        let destinationFiles = filesURL(package: destinationPackage)
        guard !isSymbolicLink(sourceFiles) else { return [] }

        let sourceStatus = DataAreaItems.withoutMaterializing { DataAreaItems.status(of: sourceFiles) }
        switch sourceStatus {
        case .missing:
            return []
        case .notDownloaded:
            if skipUndownloaded { return [ConversationFileFormat.filesDirectoryName] }
            throw DataAreaError.notDownloaded(path: sourceFiles.path)
        case .downloaded:
            break
        }

        if !skipUndownloaded {
            let missing = try undownloadedFiles(in: sourcePackage)
            if let first = missing.first {
                throw DataAreaError.notDownloaded(path: first.path)
            }
        }

        try manager.createDirectory(at: destinationFiles, withIntermediateDirectories: true)
        var skipped: [String] = []

        func conflictDirectoryURL(for originalName: String, in dstDir: URL) throws -> URL {
            var index = 1
            while true {
                let candidateName = Self.conflictName(for: originalName, index: index)
                let candidateURL = dstDir.appendingPathComponent(candidateName, isDirectory: true)
                let status = DataAreaItems.withoutMaterializing { DataAreaItems.status(of: candidateURL) }
                if status == .missing {
                    try manager.createDirectory(at: candidateURL, withIntermediateDirectories: true)
                    return candidateURL
                }
                var isDir: ObjCBool = false
                if status == .downloaded, manager.fileExists(atPath: candidateURL.path, isDirectory: &isDir), isDir.boolValue {
                    return candidateURL
                }
                index += 1
            }
        }

        func mergeFolder(_ srcDir: URL, into dstDir: URL, prefix: String) throws {
            guard !isSymbolicLink(srcDir) else { return }
            let items: [DataAreaItem]
            do {
                items = try DataAreaItems.withoutMaterializing { try DataAreaItems.contents(of: srcDir) }
            } catch CocoaError.fileReadNoSuchFile {
                return
            } catch {
                if skipUndownloaded, DataAreaItems.isEvictedOrMissing(error) {
                    skipped.append(prefix.isEmpty ? ConversationFileFormat.filesDirectoryName : prefix)
                    return
                }
                if DataAreaItems.isEvicted(error) {
                    throw DataAreaError.notDownloaded(path: srcDir.path)
                }
                throw error
            }

            for item in items {
                let rel = prefix.isEmpty ? item.name : "\(prefix)/\(item.name)"
                if validatePaths, normalizedConversationFileRelativePath(rel) == nil {
                    continue
                }
                if item.status == .notDownloaded {
                    if skipUndownloaded {
                        skipped.append(rel)
                        continue
                    }
                    throw DataAreaError.notDownloaded(path: item.url.path)
                }
                guard !isSymbolicLink(item.url) else { continue }
                let dstItem = dstDir.appendingPathComponent(item.name, isDirectory: item.isDirectory)
                let dstStatus = DataAreaItems.withoutMaterializing { DataAreaItems.status(of: dstItem) }
                if item.isDirectory {
                    var dstIsDir: ObjCBool = false
                    let dstExists = dstStatus == .downloaded && manager.fileExists(atPath: dstItem.path, isDirectory: &dstIsDir)
                    if dstStatus == .missing {
                        try manager.createDirectory(at: dstItem, withIntermediateDirectories: true)
                        try mergeFolder(item.url, into: dstItem, prefix: rel)
                    } else if dstExists, dstIsDir.boolValue {
                        try mergeFolder(item.url, into: dstItem, prefix: rel)
                    } else if preserveConflicts {
                        let conflictDir = try conflictDirectoryURL(for: item.name, in: dstDir)
                        try mergeFolder(item.url, into: conflictDir, prefix: rel)
                    }
                } else {
                    do {
                        var dstIsDir: ObjCBool = false
                        let dstExists = dstStatus == .downloaded && manager.fileExists(atPath: dstItem.path, isDirectory: &dstIsDir)
                        if dstStatus == .missing {
                            try writeFileAtomically(from: item.url, to: dstItem)
                        } else if dstExists, !dstIsDir.boolValue {
                            if try !ConversationAttachmentFile.filesHaveEqualContent(item.url, dstItem), preserveConflicts {
                                try Self.writeConflictFile(from: item.url, originalName: item.name, into: dstDir)
                            }
                        } else if preserveConflicts {
                            try Self.writeConflictFile(from: item.url, originalName: item.name, into: dstDir)
                        }
                    } catch {
                        if skipUndownloaded, DataAreaItems.isEvictedOrMissing(error) {
                            skipped.append(rel)
                            continue
                        }
                        if DataAreaItems.isEvicted(error) {
                            throw DataAreaError.notDownloaded(path: item.url.path)
                        }
                        throw error
                    }
                }
            }
        }

        try mergeFolder(sourceFiles, into: destinationFiles, prefix: "")
        return skipped
    }

    /// Returns true if every valid, non-symlink file and directory under `sourcePackage/files/` is downloaded and
    /// preserved inside `destinationPackage/files/` (either at the same relative path with equal content or as a
    /// conflict sibling with matching SHA-256). Skips symbolic links and entries failing
    /// `normalizedConversationFileRelativePath` to match `mergeFiles(validatePaths: true)`.
    static func filesAreContained(from sourcePackage: URL, in destinationPackage: URL) -> Bool {
        let manager = FileManager.default
        let sourceFiles = filesURL(package: sourcePackage)
        let destinationFiles = filesURL(package: destinationPackage)
        return DataAreaItems.withoutMaterializing {
            if isSymbolicLink(sourceFiles) { return true }
            let sourceStatus = DataAreaItems.status(of: sourceFiles)
            if sourceStatus == .missing { return true }
            if sourceStatus == .notDownloaded { return false }

            func checkFolder(_ srcDir: URL, in dstDir: URL, prefix: String) -> Bool {
                if isSymbolicLink(srcDir) { return true }
                guard let items = try? DataAreaItems.contents(of: srcDir) else { return false }
                let relevantItems = items.filter { item in
                    let rel = prefix.isEmpty ? item.name : "\(prefix)/\(item.name)"
                    guard normalizedConversationFileRelativePath(rel) != nil else { return false }
                    return !isSymbolicLink(item.url)
                }
                if prefix.isEmpty, relevantItems.isEmpty { return true }
                var dstDirExists: ObjCBool = false
                guard !isSymbolicLink(dstDir),
                      manager.fileExists(atPath: dstDir.path, isDirectory: &dstDirExists),
                      dstDirExists.boolValue
                else {
                    return false
                }
                for item in relevantItems {
                    guard item.status == .downloaded else { return false }
                    let rel = prefix.isEmpty ? item.name : "\(prefix)/\(item.name)"
                    let dstItem = dstDir.appendingPathComponent(item.name, isDirectory: item.isDirectory)
                    if item.isDirectory {
                        var isDir: ObjCBool = false
                        if !isSymbolicLink(dstItem),
                           DataAreaItems.status(of: dstItem) == .downloaded,
                           manager.fileExists(atPath: dstItem.path, isDirectory: &isDir),
                           isDir.boolValue,
                           checkFolder(item.url, in: dstItem, prefix: rel)
                        {
                            continue
                        }
                        let siblings = (try? DataAreaItems.contents(of: dstDir)) ?? []
                        let matchedConflictDir = siblings.contains { sib in
                            sib.isDirectory && sib.status == .downloaded && !isSymbolicLink(sib.url)
                                && Self.isConflictSibling(sib.name, of: item.name)
                                && checkFolder(item.url, in: sib.url, prefix: rel)
                        }
                        if !matchedConflictDir { return false }
                    } else {
                        var isDir: ObjCBool = false
                        if !isSymbolicLink(dstItem),
                           DataAreaItems.status(of: dstItem) == .downloaded,
                           manager.fileExists(atPath: dstItem.path, isDirectory: &isDir),
                           !isDir.boolValue,
                           (try? ConversationAttachmentFile.filesHaveEqualContent(item.url, dstItem)) == true
                        {
                            continue
                        }
                        guard let srcHash = try? ConversationAttachmentFile.sha256Hex(fileAt: item.url) else { return false }
                        let siblings = (try? DataAreaItems.contents(of: dstDir)) ?? []
                        let matchedConflictFile = siblings.contains { sib in
                            !sib.isDirectory && sib.status == .downloaded && !isSymbolicLink(sib.url)
                                && Self.isConflictSibling(sib.name, of: item.name)
                                && (try? ConversationAttachmentFile.sha256Hex(fileAt: sib.url)) == srcHash
                        }
                        if !matchedConflictFile { return false }
                    }
                }
                return true
            }

            return checkFolder(sourceFiles, in: destinationFiles, prefix: "")
        }
    }

    public enum WriteError: Error, Equatable, CustomStringConvertible {
        /// The package already holds another conversation (two conversations created in the same second whose ids
        /// start alike, or a wrong path). Nothing was written.
        case sessionMismatch(existing: String?, writing: String?)

        public var description: String {
            switch self {
            case let .sessionMismatch(existing, writing):
                "the package holds conversation \(existing ?? "<no header>"), not \(writing ?? "<no header>")"
            }
        }
    }

    /// Writes a package: any attachment file that is not there yet (names are content hashes), then the jsonl. A jsonl
    /// already in the package is never overwritten: when both have a header they must have the same session id
    /// (`WriteError.sessionMismatch` otherwise, before anything is written), and the new file is merged into it
    /// (`ConversationMerge`), so writing over a package that already synced in loses nothing. A jsonl on disk whose first
    /// line is broken takes the new file's header; it does not block later writes. The files of messages deleted long ago
    /// (`AttachmentCleanup.expired`) are left out.
    public static func write(jsonl: Data, attachments: [String: Data], to package: URL) throws {
        let manager = FileManager.default
        let url = jsonlURL(package: package)
        var output = jsonl
        var existing: Data?
        var inputs = [jsonl]
        if manager.fileExists(atPath: url.path) {
            let data = try Data(contentsOf: url)
            existing = data
            let existingContents = ConversationFileContents.parse(data)
            if existingContents.header != nil || !existingContents.lines.isEmpty {
                let existingId = existingContents.header?.id
                let writingId = ConversationFileContents.parse(jsonl).header?.id
                if let existingId, let writingId, existingId != writingId { throw WriteError.sessionMismatch(existing: existingId, writing: writingId) }
                inputs = [data, jsonl]
                let merged = try ConversationMerge.merge(inputs)
                // Going through old data again must not write, and upload, every file 6.0.1 made once more.
                output = ConversationInfo.onlyDatesDiffer(merged.contents, from: existingContents) ? data : merged.data
            }
        }
        try manager.createDirectory(at: package, withIntermediateDirectories: true)
        try writeAttachments(attachments, merging: inputs, to: package)
        if output != existing { try output.write(to: url, options: .atomic) }
    }

    /// The ones that are not there yet, but for those `jsonls` together have done without for long enough.
    static func writeAttachments(_ attachments: [String: Data], merging jsonls: [Data], to package: URL) throws {
        guard !attachments.isEmpty else { return }
        let folder = package.appendingPathComponent(ConversationFileFormat.attachmentsDirectoryName, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let expired = AttachmentCleanup.expired(merging: jsonls, in: package)
        for (name, data) in attachments.sorted(by: { $0.key < $1.key }) where !expired.contains(name) {
            let fileURL = folder.appendingPathComponent(name, isDirectory: false)
            if DataAreaItems.status(of: fileURL) == .missing { try data.write(to: fileURL, options: .atomic) }
        }
    }

    /// Before `write` makes a package readable again whose jsonl has no header: keeps that jsonl, and the attachment files that
    /// do not have the bytes they are to have, as `<name>.corrupt-<milliseconds>-<random>` in the package.
    static func keepDamagedFiles(of package: URL, attachments: [String: Data]) throws {
        let manager = FileManager.default
        let url = jsonlURL(package: package)
        if manager.fileExists(atPath: url.path) {
            let data = try Data(contentsOf: url)
            guard ConversationFileContents.parse(Data(data.prefix { $0 != UInt8(ascii: "\n") })).header == nil else { return }
            let aside = LocalStateFiles.asideURL(for: url)
            try manager.copyItem(at: url, to: aside)
            Logger.database.errorFile("[Migration] \(SyncLog.package(package)) cannot be read, its file is kept as \(aside.lastPathComponent)")
        }
        for (name, data) in attachments {
            let file = attachmentURL(package: package, fileName: name)
            guard DataAreaItems.status(of: file) == .downloaded, try Data(contentsOf: file) != data else { continue }
            try manager.moveItem(at: file, to: LocalStateFiles.asideURL(for: package.appendingPathComponent(name, isDirectory: false)))
        }
    }

    /// Reads a package's jsonl and attachment files.
    public static func read(package: URL) throws -> (jsonl: Data, attachments: [String: Data]) {
        let jsonl = try Data(contentsOf: jsonlURL(package: package))
        var attachments: [String: Data] = [:]
        let folder = package.appendingPathComponent(ConversationFileFormat.attachmentsDirectoryName, isDirectory: true)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        for name in names where !name.hasPrefix(".") {
            attachments[name] = try Data(contentsOf: folder.appendingPathComponent(name, isDirectory: false))
        }
        return (jsonl, attachments)
    }
}

/// Attachment file naming: `<sha256 hex>.<ext>`, extension and MIME type from the leading bytes.
public enum ConversationAttachmentFile {
    public struct FileType: Hashable, Sendable {
        public let fileExtension: String
        public let mimeType: String
    }

    public static let text = FileType(fileExtension: "txt", mimeType: "text/plain")
    public static let unknown = FileType(fileExtension: "bin", mimeType: "application/octet-stream")

    public static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { byte in
            let hex = String(byte, radix: 16)
            return byte < 16 ? "0" + hex : hex
        }.joined()
    }

    /// Computes SHA-256 hex digest of a file on disk by streaming in 64 KB chunks without loading the file into memory.
    public static func sha256Hex(fileAt url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 64 * 1024), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { byte in
            let hex = String(byte, radix: 16)
            return byte < 16 ? "0" + hex : hex
        }.joined()
    }

    /// Compares two regular files for byte equality using size check followed by streaming SHA-256 comparison.
    public static func filesHaveEqualContent(_ lhs: URL, _ rhs: URL) throws -> Bool {
        var leftInfo = stat()
        var rightInfo = stat()
        guard stat(lhs.path, &leftInfo) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENOENT)
        }
        guard stat(rhs.path, &rightInfo) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENOENT)
        }
        guard (leftInfo.st_mode & S_IFMT) == S_IFREG, (rightInfo.st_mode & S_IFMT) == S_IFREG else {
            return false
        }
        guard leftInfo.st_size == rightInfo.st_size else { return false }
        if leftInfo.st_size == 0 { return true }
        return try sha256Hex(fileAt: lhs) == sha256Hex(fileAt: rhs)
    }

    public static func fileName(for data: Data, type: FileType) -> String { sha256Hex(data) + "." + type.fileExtension }

    /// `2026-12-22 02-44-10.png`: what a picture without a name is called where the person sees its file, its date and time in
    /// the current time zone.
    public static func dateFileName(date: Date, pathExtension: String, timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd HH-mm-ss"
        return "\(formatter.string(from: date)).\(pathExtension)"
    }

    /// Detects the type from magic bytes. `preferAudio` picks the audio reading of an ISO media (`ftyp`) file.
    public static func detectType(_ data: Data, preferAudio: Bool = false) -> FileType {
        let bytes = [UInt8](data.prefix(16))
        func starts(_ prefix: [UInt8], at offset: Int = 0) -> Bool {
            bytes.count >= offset + prefix.count && Array(bytes[offset ..< offset + prefix.count]) == prefix
        }
        func ascii(_ text: String, at offset: Int = 0) -> Bool { starts(Array(text.utf8), at: offset) }
        if starts([0xFF, 0xD8, 0xFF]) { return FileType(fileExtension: "jpg", mimeType: "image/jpeg") }
        if starts([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) { return FileType(fileExtension: "png", mimeType: "image/png") }
        if ascii("GIF87a") || ascii("GIF89a") { return FileType(fileExtension: "gif", mimeType: "image/gif") }
        if ascii("RIFF"), ascii("WEBP", at: 8) { return FileType(fileExtension: "webp", mimeType: "image/webp") }
        if ascii("RIFF"), ascii("WAVE", at: 8) { return FileType(fileExtension: "wav", mimeType: "audio/wav") }
        if ascii("BM") { return FileType(fileExtension: "bmp", mimeType: "image/bmp") }
        if starts([0x49, 0x49, 0x2A, 0x00]) || starts([0x4D, 0x4D, 0x00, 0x2A]) { return FileType(fileExtension: "tiff", mimeType: "image/tiff") }
        if ascii("%PDF") { return FileType(fileExtension: "pdf", mimeType: "application/pdf") }
        if ascii("OggS") { return FileType(fileExtension: "ogg", mimeType: "audio/ogg") }
        if ascii("fLaC") { return FileType(fileExtension: "flac", mimeType: "audio/flac") }
        if ascii("#!AMR") { return FileType(fileExtension: "amr", mimeType: "audio/amr") }
        if ascii("ID3") || starts([0xFF, 0xFB]) || starts([0xFF, 0xF3]) || starts([0xFF, 0xF2]) {
            return FileType(fileExtension: "mp3", mimeType: "audio/mpeg")
        }
        if ascii("ftyp", at: 4), bytes.count >= 12 {
            let brand = String(decoding: bytes[8 ..< 12], as: UTF8.self)
            switch brand {
            case "heic", "heix", "hevc", "hevx", "heim", "heis", "mif1", "msf1":
                return FileType(fileExtension: "heic", mimeType: "image/heic")
            case "avif", "avis":
                return FileType(fileExtension: "avif", mimeType: "image/avif")
            case "M4A ", "M4B ", "M4P ":
                return FileType(fileExtension: "m4a", mimeType: "audio/mp4")
            case "qt  ":
                return FileType(fileExtension: "mov", mimeType: "video/quicktime")
            default:
                return preferAudio ? FileType(fileExtension: "m4a", mimeType: "audio/mp4") : FileType(fileExtension: "mp4", mimeType: "video/mp4")
            }
        }
        return unknown
    }
}
