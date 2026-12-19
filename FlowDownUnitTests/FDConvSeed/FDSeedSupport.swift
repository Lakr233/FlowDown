import Foundation
import ImageIO
import PDFKit
import SQLite3
import UIKit
import UniformTypeIdentifiers

/// Switches and paths shared by the fd6-seed suites, which write legacy FlowDown databases for the FlowDown 6 converter.
/// Both suites stay off unless `FLOWDOWN_ENABLE_FDSEED=1` or the marker file is present, and the scripted model server
/// (`Resources/DevKit/scripts/fdconv_seed_server.py`) has written its endpoint file.
enum FDSeedEnvironment {
    static let enableFlag = "FLOWDOWN_ENABLE_FDSEED"
    static let endpointEnvName = "FLOWDOWN_FDSEED_ENDPOINT"
    static let runtimeDirectory = URL(fileURLWithPath: "/tmp/fdseed", isDirectory: true)
    static let outputDirectory = URL(fileURLWithPath: "/tmp/fdseed-out", isDirectory: true)
    static let markerName = "fdseed_enabled"
    static let endpointName = "fdseed.endpoint"

    /// Pure probe for `.enabled(if:)`.
    static var isEnabled: Bool { isEnabled(in: ProcessInfo.processInfo.environment) }

    static func isEnabled(in env: [String: String]) -> Bool {
        let switchedOn: Bool = if let flag = env[enableFlag] {
            flag == "1"
        } else {
            FileManager.default.fileExists(atPath: runtimeDirectory.appendingPathComponent(markerName).path)
        }
        return switchedOn && endpoint(in: env) != nil
    }

    static func endpoint(in env: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        if let value = env[endpointEnvName]?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty { return value }
        guard let text = try? String(contentsOf: runtimeDirectory.appendingPathComponent(endpointName), encoding: .utf8) else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// The checkout this file was compiled from: FlowDownUnitTests/FDConvSeed/<this file>.
    static let repositoryRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    static var fixtureDirectory: URL { repositoryRoot.appendingPathComponent("Resources/DevKit/fixtures/fdconv_seed", isDirectory: true) }
    static var sampleAudioURL: URL { repositoryRoot.appendingPathComponent("FlowDownUnitTests/Fixtures/sample.m4a") }

    static func makeWorkDirectory(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fdseed-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// One reply recorded from DeepSeek by fdconv_seed_record.py: the prompt, what came back, and when.
    struct Recording {
        let prompt: String
        let content: String
        let reasoning: String
        let recordedAt: String
    }

    /// The recorded replies in the fixture folder, keyed by fixture name.
    static func recordings() -> [String: Recording] {
        var result: [String: Recording] = [:]
        let files = (try? FileManager.default.contentsOfDirectory(at: fixtureDirectory, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.pathExtension == "json" {
            guard let data = try? Data(contentsOf: file),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let deltas = object["deltas"] as? [[Any]]
            else { continue }
            var content = ""
            var reasoning = ""
            for delta in deltas {
                guard let kind = delta.first as? String, delta.count > 1, let text = delta[1] as? String else { continue }
                if kind == "c" { content += text } else if kind == "r" { reasoning += text }
            }
            let messages = (object["request"] as? [String: Any])?["messages"] as? [[String: Any]] ?? []
            let prompt = messages.last { $0["role"] as? String == "user" }?["content"] as? String ?? ""
            result[file.deletingPathExtension().lastPathComponent] = Recording(prompt: prompt, content: content, reasoning: reasoning, recordedAt: object["recorded_at"] as? String ?? "")
        }
        return result
    }
}

// MARK: - SQLite

/// A small SQLite handle for reading and trimming exported copies. It never opens the live database, which WCDB owns.
final class FDSQLite {
    enum Value {
        case null
        case int(Int64)
        case real(Double)
        case text(String)
        case blob(Data)

        var string: String {
            switch self {
            case let .text(value): value
            case let .blob(value): String(decoding: value, as: UTF8.self)
            case let .int(value): String(value)
            case let .real(value): String(value)
            case .null: ""
            }
        }

        var data: Data {
            switch self {
            case let .blob(value): value
            case let .text(value): Data(value.utf8)
            default: Data()
            }
        }

        var int: Int {
            switch self {
            case let .int(value): Int(value)
            case let .real(value): Int(value)
            case let .text(value): Int(value) ?? 0
            default: 0
            }
        }

        var double: Double {
            switch self {
            case let .int(value): Double(value)
            case let .real(value): value
            case let .text(value): Double(value) ?? 0
            default: 0
            }
        }

        var isNull: Bool {
            if case .null = self { return true }
            return false
        }
    }

    struct Failure: Error, CustomStringConvertible { let description: String }

    let path: String
    private let handle: OpaquePointer

    init(path: String, readOnly: Bool = false) throws {
        var opened: OpaquePointer?
        guard sqlite3_open_v2(path, &opened, readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let opened else {
            sqlite3_close(opened)
            throw Failure(description: "unable to open \(path)")
        }
        self.path = path
        handle = opened
        sqlite3_busy_timeout(handle, 10000)
    }

    deinit { sqlite3_close(handle) }

    func exec(_ sql: String) throws {
        var error: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(handle, sql, nil, nil, &error) == SQLITE_OK else {
            let message = error.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(handle))
            sqlite3_free(error)
            throw Failure(description: "\(sql): \(message)")
        }
    }

    func query(_ sql: String, _ bindings: [String] = []) throws -> [[Value]] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw Failure(description: "\(sql): \(String(cString: sqlite3_errmsg(handle)))")
        }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, value) in bindings.enumerated() {
            sqlite3_bind_text(statement, Int32(index + 1), value, -1, transient)
        }
        let columns = sqlite3_column_count(statement)
        var rows: [[Value]] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { return rows }
            guard step == SQLITE_ROW else { throw Failure(description: "\(sql): \(String(cString: sqlite3_errmsg(handle)))") }
            rows.append((0 ..< columns).map { Self.value(statement, $0) })
        }
    }

    func scalar(_ sql: String, _ bindings: [String] = []) throws -> Value {
        try query(sql, bindings).first?.first ?? .null
    }

    func tables() throws -> [String] {
        try query("SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' ORDER BY name").map { $0[0].string }
    }

    private static func value(_ statement: OpaquePointer, _ column: Int32) -> Value {
        switch sqlite3_column_type(statement, column) {
        case SQLITE_INTEGER: return .int(sqlite3_column_int64(statement, column))
        case SQLITE_FLOAT: return .real(sqlite3_column_double(statement, column))
        case SQLITE_TEXT: return .text(sqlite3_column_text(statement, column).map { String(cString: $0) } ?? "")
        case SQLITE_BLOB:
            let count = Int(sqlite3_column_bytes(statement, column))
            guard count > 0, let bytes = sqlite3_column_blob(statement, column) else { return .blob(Data()) }
            return .blob(Data(bytes: bytes, count: count))
        default: return .null
        }
    }
}

// MARK: - Database files

enum FDSeedDatabaseFiles {
    static let names = ["database.db", "database.db-wal"]

    /// Copies a WCDB database directory (main file and WAL; the shared-memory index is rebuilt on open)
    /// and folds the WAL into a single rollback-journal file.
    static func copySingleFile(from source: URL, to destination: URL) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        for name in names {
            let target = destination.appendingPathComponent(name)
            if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
            let from = source.appendingPathComponent(name)
            if fm.fileExists(atPath: from.path) { try fm.copyItem(at: from, to: target) }
        }
        let file = destination.appendingPathComponent("database.db")
        let db = try FDSQLite(path: file.path)
        _ = try db.query("PRAGMA journal_mode = DELETE")
        return file
    }

    static func integrity(of file: URL) throws -> String {
        try FDSQLite(path: file.path, readOnly: true).scalar("PRAGMA integrity_check").string
    }

    static func userVersion(of file: URL) throws -> Int {
        try FDSQLite(path: file.path, readOnly: true).scalar("PRAGMA user_version").int
    }

    static func size(of file: URL) -> Int {
        ((try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? NSNumber)?.intValue ?? 0
    }

    static func writeJSON(_ object: Any, to url: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try data.write(to: url, options: .atomic)
    }

    static func replaceDirectory(_ url: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) { try fm.removeItem(at: url) }
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
    }
}

// MARK: - Media

/// Pictures, a PDF and other files the suites attach. Everything is drawn on the fly so no binary fixture is needed.
enum FDSeedMedia {
    private static func render(width: Int, height: Int, opaque: Bool, seed: Int, label: String, draw: ((CGContext, CGSize) -> Void)? = nil) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = opaque
        let size = CGSize(width: width, height: height)
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            let cg = context.cgContext
            var rng = FDSeedRandom(seed: UInt64(truncatingIfNeeded: seed) &+ 0x5EED)
            if opaque {
                let top = UIColor(hue: rng.unit(), saturation: 0.55, brightness: 0.9, alpha: 1)
                let bottom = UIColor(hue: rng.unit(), saturation: 0.7, brightness: 0.45, alpha: 1)
                let colors = [top.cgColor, bottom.cgColor] as CFArray
                if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1]) {
                    cg.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: size.width, y: size.height), options: [])
                }
            }
            let shapes = 24 + rng.int(in: 0 ... 40)
            for _ in 0 ..< shapes {
                let w = CGFloat(rng.int(in: 8 ... max(9, width / 3)))
                let h = CGFloat(rng.int(in: 8 ... max(9, height / 3)))
                let rect = CGRect(x: CGFloat(rng.int(in: 0 ... width)) - w / 2, y: CGFloat(rng.int(in: 0 ... height)) - h / 2, width: w, height: h)
                UIColor(hue: rng.unit(), saturation: 0.6 + 0.4 * rng.unit(), brightness: 0.5 + 0.5 * rng.unit(), alpha: opaque ? 0.35 + 0.5 * rng.unit() : 0.4 + 0.6 * rng.unit()).setFill()
                if rng.int(in: 0 ... 1) == 0 { cg.fillEllipse(in: rect) } else { cg.fill(rect) }
            }
            draw?(cg, size)
            let font = UIFont.boldSystemFont(ofSize: CGFloat(max(14, min(width, height) / 10)))
            let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: UIColor.white, .strokeColor: UIColor.black, .strokeWidth: -2]
            (label as NSString).draw(at: CGPoint(x: 12, y: 12), withAttributes: attributes)
        }
    }

    static func photoJPEG(seed: Int = 1, width: Int = 1024, height: Int = 768, label: String = "photo.jpg") -> Data {
        render(width: width, height: height, opaque: true, seed: seed, label: label).jpegData(compressionQuality: 0.9) ?? Data()
    }

    /// A PNG whose corners are transparent, so the stored copy has to keep its alpha channel.
    static func alphaPNG(seed: Int = 2, side: Int = 384, label: String = "alpha.png") -> Data {
        render(width: side, height: side, opaque: false, seed: seed, label: label) { cg, size in
            cg.setFillColor(UIColor.systemTeal.withAlphaComponent(0.6).cgColor)
            cg.fillEllipse(in: CGRect(origin: .zero, size: size).insetBy(dx: size.width / 6, dy: size.height / 6))
        }.pngData() ?? Data()
    }

    /// Wider than the 2048 pixels the composer keeps, so the stored copy is scaled down.
    static func largePNG(width: Int = 3000, height: Int = 2000, seed: Int = 3) -> Data {
        render(width: width, height: height, opaque: true, seed: seed, label: "\(width)x\(height)").pngData() ?? Data()
    }

    static func pixelSize(of data: Data) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int
        else { return nil }
        return (width, height)
    }

    static func isJPEG(_ data: Data) -> Bool { data.starts(with: [0xFF, 0xD8, 0xFF]) }
    static func isPNG(_ data: Data) -> Bool { data.starts(with: [0x89, 0x50, 0x4E, 0x47]) }
    /// PNG colour types 4 and 6 carry alpha; the type sits at byte 25, inside IHDR.
    static func isPNGWithAlpha(_ data: Data) -> Bool { isPNG(data) && data.count > 25 && [4, 6].contains(data[data.startIndex + 25]) }

    /// A two-page PDF with real text, as a user would import with Import Text.
    static func reportPDF() -> Data {
        let bounds = CGRect(x: 0, y: 0, width: 612, height: 792)
        let pages = [
            "Quarterly report (seed)\n\nRevenue grew 12% quarter over quarter. Storage costs fell after the WAL tuning.\n\nOpen issues:\n- Sync conflicts on large attachments\n- Migration of legacy web search rows",
            "Appendix\n\n\u{6570}\u{636E}\u{8FC1}\u{79FB}\u{8BA1}\u{5212}: \u{4ECE} FlowDown 5 \u{8FC1}\u{79FB}\u{5230} FlowDown 6.\nNumbers: 3.14159, 2.71828, 1.41421.",
        ]
        return UIGraphicsPDFRenderer(bounds: bounds).pdfData { context in
            for text in pages {
                context.beginPage()
                (text as NSString).draw(in: bounds.insetBy(dx: 48, dy: 48), withAttributes: [.font: UIFont.systemFont(ofSize: 14)])
            }
        }
    }

    static func pdfText(_ data: Data) -> String { PDFDocument(data: data)?.string ?? "" }
}

// MARK: - Random

/// SplitMix64: the same seed gives the same database, apart from row ids.
struct FDSeedRandom {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func unit() -> Double { Double(next() >> 11) / Double(1 << 53) }

    mutating func int(in range: ClosedRange<Int>) -> Int {
        range.lowerBound + Int(next() % UInt64(range.upperBound - range.lowerBound + 1))
    }

    mutating func chance(_ probability: Double) -> Bool { unit() < probability }

    mutating func pick<T>(_ items: [T]) -> T { items[int(in: 0 ... items.count - 1)] }
}

/// The clock of the generators: rows they write themselves are dated from here, not from the day of the run, so two
/// generations date them the same. Rows the app's own pipeline writes keep the app's clock and ids.
enum FDSeedClock {
    /// 2026-12-15T12:00:00Z.
    static let now = Date(timeIntervalSince1970: 1_797_336_000)
}

// MARK: - Output

/// Debug builds of Storage print every SQL statement; the large generator runs with standard output sent to /dev/null.
enum FDSeedStandardOutput {
    static func silenced<T>(_ body: () throws -> T) rethrows -> T {
        let saved = redirect()
        defer { restore(saved) }
        return try body()
    }

    /// The same around async work (the seed pipeline); nothing else should print meanwhile.
    @MainActor
    static func silencedAsync<T>(_ body: () async throws -> T) async rethrows -> T {
        let saved = redirect()
        defer { restore(saved) }
        return try await body()
    }

    private static func redirect() -> Int32 {
        fflush(stdout)
        let saved = dup(STDOUT_FILENO)
        let sink = open("/dev/null", O_WRONLY)
        if sink >= 0 {
            dup2(sink, STDOUT_FILENO)
            close(sink)
        }
        return saved
    }

    private static func restore(_ saved: Int32) {
        fflush(stdout)
        if saved >= 0 {
            dup2(saved, STDOUT_FILENO)
            close(saved)
        }
    }
}
