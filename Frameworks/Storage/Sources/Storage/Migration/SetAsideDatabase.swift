import Foundation

/// A database 5.x put aside in Documents: one it could not open (`+Recovery+`), or the one in use before another was recovered
/// (`+Replaced+`).
public struct SetAsideDatabase: Hashable, Sendable {
    public let directory: URL
    public let date: Date
    public let size: Int64

    /// Newest first.
    public static func all(in documents: URL, baseName: String = Storage.databaseBaseName) -> [SetAsideDatabase] {
        // Up to 5.3.2 Debug builds used the name of the others.
        let prefixes = Set([baseName, "Objects"].flatMap { ["\($0)+Recovery+", "\($0)+Replaced+"] })
        let contents = (try? FileManager.default.contentsOfDirectory(at: documents, includingPropertiesForKeys: nil)) ?? []
        return contents.compactMap { directory in
            let name = directory.lastPathComponent
            guard let prefix = prefixes.first(where: name.hasPrefix), name.hasSuffix(".db"),
                  let timestamp = TimeInterval(name.dropFirst(prefix.count).dropLast(3)), timestamp.isFinite,
                  FileManager.default.fileExists(atPath: directory.appendingPathComponent("database.db").path)
            else { return nil }
            let size = ["database.db", "database.db-wal", "database.db-shm"].reduce(Int64(0)) { total, file in
                let attributes = try? FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent(file).path)
                return total + ((attributes?[.size] as? NSNumber)?.int64Value ?? 0)
            }
            return SetAsideDatabase(directory: directory, date: Date(timeIntervalSince1970: timestamp), size: size)
        }.sorted { $0.date > $1.date }
    }
}
