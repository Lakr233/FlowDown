import CryptoKit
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
