import Foundation
import OSLog
import Storage

final class EvaluationSessionManager {
    private enum StorageError: Error { case applicationSupportUnavailable }

    static let shared = EvaluationSessionManager()

    private let logger = Logger(subsystem: "FlowDown", category: "EvaluationSession")
    private let jsonEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()
    private let jsonDecoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
    private let plistDecoder = PropertyListDecoder()

    private let directory: URL?

    /// `directory`: another one than the app's, for tests.
    init(directory: URL? = nil) { self.directory = directory }

    @discardableResult
    func save(_ session: EvaluationSession) throws -> URL {
        let url = try sessionsDirectoryURL().appendingPathComponent("session-\(session.id.uuidString).json")
        try jsonEncoder.encode(session).write(to: url, options: [.atomic])
        logger.info("saved evaluation session \(session.id.uuidString, privacy: .public)")
        return url
    }

    func delete(id: UUID) throws {
        let directory = try sessionsDirectoryURL()
        let jsonURL = directory.appendingPathComponent("session-\(id.uuidString).json")
        let url = FileManager.default.fileExists(atPath: jsonURL.path) ? jsonURL : directory.appendingPathComponent("session-\(id.uuidString).plist")
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try FileManager.default.removeItem(at: url)
        logger.info("deleted evaluation session \(id.uuidString, privacy: .public)")
    }

    /// `notNewerThan`: only those that were there at that time, and were not stored again since.
    func deleteAll(notNewerThan time: Int64? = nil) throws {
        let urls = try sessionFileURLs().filter { url in time.map { !EraseRecord.isNewer(url, than: $0) } ?? true }
        for url in urls { try FileManager.default.removeItem(at: url) }
        logger.info("deleted all evaluation sessions (\(urls.count, privacy: .public))")
    }

    func listSessions() throws -> [EvaluationSession] {
        let urls = try sessionFileURLs(includingPropertiesForKeys: [.creationDateKey, .contentModificationDateKey])
        return urls.compactMap { url -> EvaluationSession? in
            do {
                let data = try Data(contentsOf: url)
                if url.pathExtension == "json" { return try jsonDecoder.decode(EvaluationSession.self, from: data) }
                let session = try plistDecoder.decode(EvaluationSession.self, from: data)
                // Migrate legacy .plist sessions to .json.
                _ = try? save(session)
                return session
            } catch {
                logger.error("failed to decode evaluation session at \(url.lastPathComponent, privacy: .public): \(String(describing: error), privacy: .public)")
                return nil
            }
        }.sorted { $0.createdAt > $1.createdAt }
    }

    private func sessionFileURLs(includingPropertiesForKeys keys: [URLResourceKey]? = nil) throws -> [URL] {
        try FileManager.default
            .contentsOfDirectory(at: sessionsDirectoryURL(), includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])
            .filter { $0.pathExtension == "plist" || $0.pathExtension == "json" }
    }

    private func sessionsDirectoryURL() throws -> URL {
        if let directory { return directory }
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw StorageError.applicationSupportUnavailable
        }
        let dir = base.appendingPathComponent("FlowDown", isDirectory: true).appendingPathComponent("EvaluationSessions", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}
