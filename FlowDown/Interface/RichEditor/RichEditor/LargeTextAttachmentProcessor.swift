import Foundation
import Storage
import UniformTypeIdentifiers

/// Dedicated staging area for full original text files of truncated composer attachments.
/// Intentionally lives OUTSIDE `RichEditorView.temporaryStorage` (`RichEditor.TemporaryStorage/<convId>/`)
/// so `RichEditorView.submitValues()` calling `self.storage.removeAll()` before `FDConvSession.writeUserMessage`
/// completes never deletes the full original before it is saved into `<conv>.fdconv/files/`.
enum LargeTextAttachmentStaging {
    nonisolated static let directory: URL = FileManager.default.temporaryDirectory
        .appendingPathComponent("RichEditor.LargeTextStaging", isDirectory: true)

    nonisolated static func fileURL(for fileName: String, in directory: URL = Self.directory) -> URL {
        directory.appendingPathComponent(fileName, isDirectory: false)
    }

    nonisolated static func existingFileURL(for fileName: String?, in directory: URL = Self.directory) -> URL? {
        guard let fileName, !fileName.isEmpty else { return nil }
        let url = fileURL(for: fileName, in: directory)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            return nil
        }
        return url
    }

    nonisolated static func stage(
        data: Data,
        preferredName: String,
        in directory: URL = Self.directory,
    ) throws -> String {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let name = stagedFileName(for: preferredName)
        let target = fileURL(for: name, in: directory)
        try data.write(to: target, options: .atomic)
        return name
    }

    nonisolated static func stageCopy(
        of sourceURL: URL,
        preferredName: String,
        in directory: URL = Self.directory,
    ) throws -> String {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let name = stagedFileName(for: preferredName)
        let target = fileURL(for: name, in: directory)
        try FileManager.default.copyItem(at: sourceURL, to: target)
        return name
    }

    nonisolated static func remove(fileName: String?, in directory: URL = Self.directory) {
        guard let fileName, !fileName.isEmpty else { return }
        try? FileManager.default.removeItem(at: fileURL(for: fileName, in: directory))
    }

    @MainActor
    static func removeIfUnreferenced(
        _ fileName: String?,
        excluding: Set<String> = [],
        in directory: URL = Self.directory,
    ) {
        guard let fileName, !fileName.isEmpty else { return }
        removeIfUnreferenced([fileName], excluding: excluding, in: directory)
    }

    @MainActor
    static func removeIfUnreferenced(
        _ fileNames: some Sequence<String>,
        excluding: Set<String> = [],
        in directory: URL = Self.directory,
    ) {
        let candidates = Set(fileNames.filter { !$0.isEmpty })
        guard !candidates.isEmpty else { return }
        let referenced = ConversationManager.shared.referencedStagedLargeTextFiles.union(excluding)
        for name in candidates where !referenced.contains(name) {
            remove(fileName: name, in: directory)
        }
    }

    nonisolated static func sweepOrphans(
        keeping referenced: Set<String>,
        createdBefore cutoff: Date? = nil,
        in directory: URL = Self.directory,
    ) {
        let manager = FileManager.default
        guard let items = try? manager.contentsOfDirectory(atPath: directory.path) else { return }
        for item in items where !referenced.contains(item) {
            let url = directory.appendingPathComponent(item, isDirectory: false)
            if let cutoff,
               let attrs = try? manager.attributesOfItem(atPath: url.path),
               let date = (attrs[.creationDate] as? Date) ?? (attrs[.modificationDate] as? Date),
               date > cutoff
            {
                continue
            }
            try? manager.removeItem(at: url)
        }
    }

    nonisolated static func removeAll(in directory: URL = Self.directory) {
        try? FileManager.default.removeItem(at: directory)
    }

    private nonisolated static func stagedFileName(for preferredName: String) -> String {
        let sanitized = ConversationPackage.sanitizedConversationFileName(preferredName, fallback: "attachment.txt")
        let ext = (sanitized as NSString).pathExtension
        let safeExt = (!ext.isEmpty && ext.utf8.count <= 20 && ext.lowercased() != "pdf") ? ext : "txt"
        return "\(UUID().uuidString).\(safeExt)"
    }
}

/// Pure, deterministic large text attachment analyzer and head/tail truncator.
enum LargeTextAttachmentProcessor: Sendable {
    enum Error: Swift.Error, Equatable, Sendable {
        case textTooLong
        case unreadable
    }

    struct TruncationResult: Equatable, Sendable {
        let excerpt: String
        let headExcerpt: String
        let tailExcerpt: String
        let totalLines: Int
        let totalCharacters: Int
        let omittedLines: Int
        let omittedCharacters: Int
    }

    struct Prepared: Equatable, Sendable {
        let isTruncated: Bool
        let textRepresentation: String
        let totalLines: Int
        let totalCharacters: Int
        let originalByteCount: Int64
        let stagedFileName: String?
    }

    nonisolated static func countLines(in text: String) -> Int {
        lineRanges(in: text).count
    }

    nonisolated static func shouldTruncate(totalLines: Int, totalCharacters: Int) -> Bool {
        totalLines > RichEditorView.Object.Attachment.maxInlineTextLines
            || totalCharacters > RichEditorView.Object.Attachment.maxInlineTextCharacters
    }

    /// Splits `text` into logical line ranges across `\r\n`, `\n`, and `\r`.
    /// `\r\n` counts as a single newline; a trailing newline at EOF does not create a phantom empty line.
    nonisolated static func lineRanges(in text: String) -> [(content: Range<String.Index>, full: Range<String.Index>)] {
        guard !text.isEmpty else { return [] }
        let utf8 = text.utf8
        var ranges: [(content: Range<String.Index>, full: Range<String.Index>)] = []
        var lineStart = utf8.startIndex
        var index = utf8.startIndex
        let end = utf8.endIndex
        while index < end {
            let byte = utf8[index]
            if byte == 0x0A {
                let next = utf8.index(after: index)
                ranges.append((content: lineStart ..< index, full: lineStart ..< next))
                lineStart = next
                index = next
            } else if byte == 0x0D {
                var next = utf8.index(after: index)
                if next < end, utf8[next] == 0x0A {
                    next = utf8.index(after: next)
                }
                ranges.append((content: lineStart ..< index, full: lineStart ..< next))
                lineStart = next
                index = next
            } else {
                index = utf8.index(after: index)
            }
        }
        if lineStart < end {
            ranges.append((content: lineStart ..< end, full: lineStart ..< end))
        }
        return ranges
    }

    /// Deterministically produces a non-overlapping head/tail excerpt capped at
    /// 100 lines / 30,000 chars on each end.
    nonisolated static func truncate(_ text: String) -> TruncationResult {
        truncate(text, lines: lineRanges(in: text), totalCharacters: text.count)
    }

    private nonisolated static func truncate(
        _ text: String,
        lines: [(content: Range<String.Index>, full: Range<String.Index>)],
        totalCharacters: Int,
    ) -> TruncationResult {
        let totalLines = lines.count
        guard !lines.isEmpty else {
            return TruncationResult(
                excerpt: "",
                headExcerpt: "",
                tailExcerpt: "",
                totalLines: 0,
                totalCharacters: 0,
                omittedLines: 0,
                omittedCharacters: 0,
            )
        }

        let edgeLines = RichEditorView.Object.Attachment.truncatedExcerptEdgeLines
        let edgeChars = RichEditorView.Object.Attachment.truncatedExcerptEdgeCharacters

        // Head slice: up to `edgeLines` lines AND `edgeChars` characters.
        let headLineLimitEnd = lines.count > edgeLines ? lines[edgeLines - 1].content.upperBound : text.endIndex
        var headEnd = text.startIndex
        var headCharCount = 0
        while headEnd < headLineLimitEnd, headCharCount < edgeChars {
            headEnd = text.index(after: headEnd)
            headCharCount += 1
        }
        let headStoppedAtLineLimit = lines.count > edgeLines && headEnd == lines[edgeLines - 1].content.upperBound

        let minTailStart: String.Index
        let headLastLineIndex: Int
        if headStoppedAtLineLimit {
            minTailStart = lines[edgeLines - 1].full.upperBound
            headLastLineIndex = edgeLines - 1
        } else {
            // Avoid ending the head slice with a trailing line break right before the omission block.
            if headEnd > text.startIndex {
                let before = text.index(before: headEnd)
                let lastChar = text[before]
                if lastChar == "\n" || lastChar == "\r\n" || lastChar == "\r" {
                    headEnd = before
                }
            }
            if headEnd > text.startIndex {
                let lastIncluded = text.index(before: headEnd)
                headLastLineIndex = lineIndex(containing: lastIncluded, in: lines)
                if headEnd == lines[headLastLineIndex].content.upperBound {
                    minTailStart = lines[headLastLineIndex].full.upperBound
                } else {
                    minTailStart = headEnd
                }
            } else {
                headLastLineIndex = 0
                minTailStart = lines[0].full.upperBound
            }
        }

        // Tail slice: up to `edgeLines` lines AND `edgeChars` characters, strictly >= minTailStart.
        let tailEnd = lines[lines.count - 1].content.upperBound
        let tailLineLimitStart = lines.count > edgeLines ? lines[lines.count - edgeLines].content.lowerBound : text.startIndex
        let earliestTailStart = max(minTailStart, tailLineLimitStart)
        var tailStart = tailEnd
        var tailCharCount = 0
        while tailStart > earliestTailStart, tailCharCount < edgeChars {
            tailStart = text.index(before: tailStart)
            tailCharCount += 1
        }
        let tailStoppedAtLineLimit = lines.count > edgeLines && tailStart == lines[lines.count - edgeLines].content.lowerBound

        let tailFirstLineIndex: Int
        if tailStoppedAtLineLimit {
            tailFirstLineIndex = lines.count - edgeLines
        } else if tailStart < tailEnd {
            let lineIdx = lineIndex(containing: tailStart, in: lines)
            if tailStart >= lines[lineIdx].content.upperBound, lineIdx + 1 < lines.count {
                // Stepped onto the newline separating line `lineIdx` and `lineIdx + 1`; start cleanly at the next line.
                tailStart = lines[lineIdx + 1].content.lowerBound
                tailFirstLineIndex = lineIdx + 1
            } else {
                tailFirstLineIndex = lineIdx
            }
        } else {
            tailFirstLineIndex = lines.count - 1
        }

        let headExcerpt = String(text[text.startIndex ..< headEnd])
        let tailExcerpt = String(text[tailStart ..< tailEnd])
        let omittedLines = max(0, tailFirstLineIndex - (headLastLineIndex + 1))
        let omittedCharacters = max(0, totalCharacters - headExcerpt.count - tailExcerpt.count)

        let marker: String = if omittedLines > 0 {
            "... [omitted \(omittedLines) lines / \(omittedCharacters) characters; total \(totalLines) lines, \(totalCharacters) characters] ..."
        } else {
            "... [omitted \(omittedCharacters) characters; total \(totalLines) lines, \(totalCharacters) characters] ..."
        }
        let excerpt = "\(headExcerpt)\n\n\(marker)\n\n\(tailExcerpt)"

        return TruncationResult(
            excerpt: excerpt,
            headExcerpt: headExcerpt,
            tailExcerpt: tailExcerpt,
            totalLines: totalLines,
            totalCharacters: totalCharacters,
            omittedLines: omittedLines,
            omittedCharacters: omittedCharacters,
        )
    }

    /// Analyzes in-memory text, enforces the 32 MB UTF-8 limit, truncates when exceeding inline bounds,
    /// and optionally stages the full UTF-8 original into `LargeTextAttachmentStaging`.
    nonisolated static func prepare(
        text: String,
        preferredName: String,
        stageOriginal: Bool = true,
        stagingDirectory: URL = LargeTextAttachmentStaging.directory,
    ) throws -> Prepared {
        let byteCount = text.utf8.count
        guard byteCount <= RichEditorView.Object.Attachment.maxTextBytes else {
            throw Error.textTooLong
        }
        let lines = lineRanges(in: text)
        let totalLines = lines.count
        let totalCharacters = text.count
        guard shouldTruncate(totalLines: totalLines, totalCharacters: totalCharacters) else {
            return Prepared(
                isTruncated: false,
                textRepresentation: text,
                totalLines: totalLines,
                totalCharacters: totalCharacters,
                originalByteCount: Int64(byteCount),
                stagedFileName: nil,
            )
        }
        let result = truncate(text, lines: lines, totalCharacters: totalCharacters)
        let stagedName: String? = if stageOriginal {
            try LargeTextAttachmentStaging.stage(data: Data(text.utf8), preferredName: preferredName, in: stagingDirectory)
        } else {
            nil
        }
        return Prepared(
            isTruncated: true,
            textRepresentation: result.excerpt,
            totalLines: result.totalLines,
            totalCharacters: result.totalCharacters,
            originalByteCount: Int64(byteCount),
            stagedFileName: stagedName,
        )
    }

    /// Checks file size on disk BEFORE reading any bytes into memory (avoiding OOM), enforces the 32 MB limit,
    /// decodes text, truncates when exceeding inline bounds, and optionally stages the full original file.
    nonisolated static func prepare(
        fileURL: URL,
        preferredName: String? = nil,
        stageOriginal: Bool = true,
        stagingDirectory: URL = LargeTextAttachmentStaging.directory,
    ) throws -> Prepared {
        let maxBytes = RichEditorView.Object.Attachment.maxTextBytes
        if let fileSize = regularFileByteSize(at: fileURL) {
            guard fileSize <= Int64(maxBytes) else { throw Error.textTooLong }
        }
        let mappedData: Data
        do {
            mappedData = try Data(contentsOf: fileURL, options: .mappedIfSafe)
        } catch {
            throw Error.unreadable
        }
        guard mappedData.count <= maxBytes else { throw Error.textTooLong }

        let decoded: (text: String, preservesRawBytesForScriptAPI: Bool)
        if let utf8Or16 = decodeUTF8OrUTF16WithBOM(mappedData) {
            decoded = (utf8Or16, true)
        } else if !containsNULByte(mappedData), let fallback = try? String(contentsOf: fileURL) {
            decoded = (fallback, false)
        } else {
            throw Error.unreadable
        }

        let utf8ByteCount = decoded.text.utf8.count
        guard utf8ByteCount <= maxBytes else { throw Error.textTooLong }

        let lines = lineRanges(in: decoded.text)
        let totalLines = lines.count
        let totalCharacters = decoded.text.count
        let resolvedName = preferredName ?? fileURL.lastPathComponent
        let originalByteCount = Int64(decoded.preservesRawBytesForScriptAPI ? mappedData.count : utf8ByteCount)

        guard shouldTruncate(totalLines: totalLines, totalCharacters: totalCharacters) else {
            return Prepared(
                isTruncated: false,
                textRepresentation: decoded.text,
                totalLines: totalLines,
                totalCharacters: totalCharacters,
                originalByteCount: originalByteCount,
                stagedFileName: nil,
            )
        }

        let result = truncate(decoded.text, lines: lines, totalCharacters: totalCharacters)
        let stagedName: String? = if stageOriginal {
            if decoded.preservesRawBytesForScriptAPI {
                try LargeTextAttachmentStaging.stageCopy(of: fileURL, preferredName: resolvedName, in: stagingDirectory)
            } else {
                try LargeTextAttachmentStaging.stage(data: Data(decoded.text.utf8), preferredName: resolvedName, in: stagingDirectory)
            }
        } else {
            nil
        }

        return Prepared(
            isTruncated: true,
            textRepresentation: result.excerpt,
            totalLines: result.totalLines,
            totalCharacters: result.totalCharacters,
            originalByteCount: originalByteCount,
            stagedFileName: stagedName,
        )
    }

    /// Picks the preferred filename when storing a truncated `.text` attachment into `<conv>.fdconv/files/`.
    /// Preserves the user's original filename (sanitized by `ConversationPackage`), converting `.pdf` text
    /// extractions to `.txt` so QuickLook, Files app, and `Chat.readDocument` open the plain text cleanly.
    nonisolated static func preferredConversationFileName(for attachment: RichEditorView.Object.Attachment) -> String {
        let trimmed = attachment.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "attachment.txt" }
        let ns = trimmed as NSString
        if ns.pathExtension.lowercased() == "pdf" {
            let stem = ns.deletingPathExtension.trimmingCharacters(in: .whitespacesAndNewlines)
            return stem.isEmpty ? "attachment.txt" : "\(stem).txt"
        }
        return trimmed
    }

    /// Picks a clean filename for a disposable QuickLook copy of a plain-text file so `QLPreviewController`
    /// shows the right title and recognizes plain text even for extensionless or `.pdf`-named text extractions.
    nonisolated static func previewFileName(for displayName: String, fallback: String = "attachment.txt") -> String {
        let sanitized = ConversationPackage.sanitizedConversationFileName(displayName, fallback: fallback)
        let ns = sanitized as NSString
        let ext = ns.pathExtension.lowercased()
        if ext.isEmpty {
            return "\(sanitized).txt"
        }
        if ext == "pdf" {
            let stem = ns.deletingPathExtension
            return stem.isEmpty ? "attachment.txt" : "\(stem).txt"
        }
        return sanitized
    }

    nonisolated static func regularFileByteSize(at url: URL) -> Int64? {
        if let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
           values.isRegularFile != false,
           let size = values.fileSize
        {
            return Int64(size)
        }
        var info = stat()
        guard stat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        return Int64(info.st_size)
    }

    private nonisolated static func lineIndex(
        containing index: String.Index,
        in lines: [(content: Range<String.Index>, full: Range<String.Index>)],
    ) -> Int {
        var low = 0
        var high = lines.count - 1
        while low <= high {
            let mid = low + (high - low) / 2
            let range = lines[mid].full
            if index < range.lowerBound {
                high = mid - 1
            } else if index >= range.upperBound {
                low = mid + 1
            } else {
                return mid
            }
        }
        return min(max(0, low), lines.count - 1)
    }

    private nonisolated static func decodeUTF8OrUTF16WithBOM(_ data: Data) -> String? {
        if data.starts(with: [0xEF, 0xBB, 0xBF]) {
            return String(data: data.dropFirst(3), encoding: .utf8)
        }
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            return String(data: data, encoding: .utf16)
        }
        guard !containsNULByte(data) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private nonisolated static func containsNULByte(_ data: Data) -> Bool {
        data.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress, buffer.count > 0 else { return false }
            return memchr(base, 0, buffer.count) != nil
        }
    }
}

/// 4-case tool-readiness state when attaching or sending a truncated large text file.
enum LargeTextAttachmentToolState: Equatable, Sendable {
    /// Model supports tools, Tools toggle is ON, and Advanced Features is ON.
    case ready
    /// Case A: Model supports tools, Tools OFF & Advanced Features OFF.
    case toolsAndAdvancedFeaturesOff
    /// Case B: Model supports tools, Tools OFF & Advanced Features ON.
    case toolsOff
    /// Case C: Model supports tools, Tools ON & Advanced Features OFF.
    case advancedFeaturesOff
    /// Case D: Model does not support tools or no model is selected.
    case modelUnsupported

    static func evaluate(
        modelSupportsTools: Bool,
        toolsToggleIsOn: Bool,
        advancedFeaturesEnabled: Bool,
    ) -> Self {
        guard modelSupportsTools else { return .modelUnsupported }
        switch (toolsToggleIsOn, advancedFeaturesEnabled) {
        case (true, true): return .ready
        case (false, false): return .toolsAndAdvancedFeaturesOff
        case (false, true): return .toolsOff
        case (true, false): return .advancedFeaturesOff
        }
    }

    var needsAlert: Bool { self != .ready }

    var title: String.LocalizationValue { "Cannot Read Full File" }

    var message: String.LocalizationValue {
        switch self {
        case .ready:
            ""
        case .toolsAndAdvancedFeaturesOff:
            "Tools and Advanced Features are off, so the model cannot read the full file. Inline text attachments are limited to 200 lines or 65,535 characters. Only the beginning and end will be sent, and the full file will be saved in this conversation's folder."
        case .toolsOff:
            "Tools are off, so the model cannot read the full file. Inline text attachments are limited to 200 lines or 65,535 characters. Only the beginning and end will be sent, and the full file will be saved in this conversation's folder."
        case .advancedFeaturesOff:
            "Advanced Features is off, so the model cannot read the full file. Inline text attachments are limited to 200 lines or 65,535 characters. Only the beginning and end will be sent, and the full file will be saved in this conversation's folder."
        case .modelUnsupported:
            "The selected model does not support tools, so it cannot read the full file. Inline text attachments are limited to 200 lines or 65,535 characters. Only the beginning and end will be sent, and the full file will be saved in this conversation's folder."
        }
    }

    var enableButtonTitle: String.LocalizationValue? {
        switch self {
        case .toolsAndAdvancedFeaturesOff: "Turn On and Continue"
        case .toolsOff: "Turn On Tools"
        case .advancedFeaturesOff: "Turn On Advanced Features"
        case .ready, .modelUnsupported: nil
        }
    }

    var secondaryButtonTitle: String.LocalizationValue {
        switch self {
        case .modelUnsupported: "OK"
        case .ready, .toolsAndAdvancedFeaturesOff, .toolsOff, .advancedFeaturesOff: "Send Excerpt Only"
        }
    }

    var enablesToolsToggle: Bool {
        self == .toolsAndAdvancedFeaturesOff || self == .toolsOff
    }

    var enablesAdvancedFeatures: Bool {
        self == .toolsAndAdvancedFeaturesOff || self == .advancedFeaturesOff
    }
}

enum LargeTextToolAlertOutcome: Equatable, Sendable {
    case enabledTools
    case sendExcerptOnly
    case acknowledged
}

/// Deduplicates tool-state alerts across multi-file picker, folder, and drag-and-drop batches.
@MainActor
final class LargeTextImportBatch {
    private(set) var hasTruncatedAttachment = false

    func recordTruncated() {
        hasTruncatedAttachment = true
    }
}
