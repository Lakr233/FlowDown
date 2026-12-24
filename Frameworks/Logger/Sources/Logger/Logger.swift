@_exported import Foundation
@_exported import OSLog

public enum LogLevel: String, Sendable {
    case debug = "DEBUG", info = "INFO", error = "ERROR"
    var osLogType: OSLogType { self == .debug ? .debug : self == .info ? .info : .error }
}

public extension Logger {
    private static let loggingSubsystem = Bundle.main.bundleIdentifier.flatMap { $0.isEmpty ? nil : $0 } ?? ProcessInfo.processInfo.processName
    static let database = Logger(subsystem: loggingSubsystem, category: "Database")
    static let syncEngine = Logger(subsystem: loggingSubsystem, category: "SyncEngine")
    static let chatService = Logger(subsystem: loggingSubsystem, category: "ChatService")
    static let app = Logger(subsystem: loggingSubsystem, category: "App")
    static let ui = Logger(subsystem: loggingSubsystem, category: "UI")
    static let network = Logger(subsystem: loggingSubsystem, category: "Network")
    static let model = Logger(subsystem: loggingSubsystem, category: "Model")

    func debugFile(_ message: String, fileID: String = #fileID) { logToFile(.debug, message, fileID: fileID) }
    func infoFile(_ message: String, fileID: String = #fileID) { logToFile(.info, message, fileID: fileID) }
    func errorFile(_ message: String, fileID: String = #fileID) { logToFile(.error, message, fileID: fileID) }

    private func logToFile(_ level: LogLevel, _ message: String, fileID: String) {
        log(level: level.osLogType, "\(message)")
        LogStore.shared.append(level: level, category: Self.resolveCategory(fileID: fileID), message: message)
    }

    internal static func resolveCategory(fileID: String) -> String {
        let lower = fileID.lowercased()
        if lower.contains("model") { return "Model" }
        if lower.contains("network") { return "Network" }
        if lower.contains("ui") || lower.contains("view") || lower.contains("controller") { return "UI" }
        if lower.contains("storage") || lower.contains("database") { return "Database" }
        return "App"
    }
}

public extension Error {
    /// Domain and code, also of the error under it. What an error says of itself may hold a text, a title or an address.
    var logCode: String {
        let error = self as NSError
        let underlying = (error.userInfo[NSUnderlyingErrorKey] as? NSError).map { " (\($0.domain) \($0.code))" } ?? ""
        return "\(error.domain) \(error.code)\(underlying)"
    }
}

public final class LogStore: @unchecked Sendable {
    public static let shared = LogStore()

    private let queue = DispatchQueue(label: "wiki.qaq.flowdown.logstore", qos: .utility)
    private let fileManager = FileManager.default
    private let maxFileSize: Int
    private let maxFiles: Int
    let logDirectory: URL

    private let timestampFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    public init(directory: URL? = nil, maxFileSize: Int = 5 * 1024 * 1024, maxFiles: Int = 5) {
        self.maxFileSize = maxFileSize
        self.maxFiles = maxFiles
        logDirectory = Self.logDirectory(baseDirectory: directory ?? Self.defaultBaseDirectory())
        try? fileManager.createDirectory(at: logDirectory, withIntermediateDirectories: true)
        queue.async { [self] in removeLogsWithContent() }
    }

    var logFileURL: URL { rotatedFileURL(index: 0) }
    func rotatedFileURL(index: Int) -> URL { logDirectory.appendingPathComponent(index == 0 ? "Events.log" : "Events.log.\(index)") }

    /// `FlowDown.log` and what rotated away from it are of versions that logged messages, replies and headers with keys. Looked for at
    /// every start: such a version may have been used once more, and nothing can be removed while the device is locked.
    private func removeLogsWithContent() {
        for name in ["FlowDown.log"] + (1 ... 5).map({ "FlowDown.log.\($0)" }) {
            try? fileManager.removeItem(at: logDirectory.appendingPathComponent(name))
        }
    }

    public func append(level: LogLevel, category: String, message: String) {
        let now = Date()
        queue.async { [weak self] in
            guard let self else { return }
            let text = Self.userFolder.map { message.replacingOccurrences(of: $0, with: "~") } ?? message
            let line = Data("\(timestampFormatter.string(from: now)) [\(level.rawValue)] [\(category)] \(text)\n".utf8)
            do {
                if !fileManager.fileExists(atPath: logFileURL.path) {
                    try fileManager.createDirectory(at: logDirectory, withIntermediateDirectories: true)
                    fileManager.createFile(atPath: logFileURL.path, contents: nil)
                }
                let handle = try FileHandle(forWritingTo: logFileURL)
                try handle.seekToEnd()
                try handle.write(contentsOf: line)
                try handle.close()
                try rotateIfNeeded()
            } catch {}
        }
    }

    public func readTail(maxBytes: Int = 128 * 1024) -> String {
        queue.sync {
            guard let handle = try? FileHandle(forReadingFrom: logFileURL) else { return "" }
            defer { try? handle.close() }
            let fileSize = (try? handle.seekToEnd()) ?? 0
            let startOffset = fileSize > UInt64(maxBytes) ? fileSize - UInt64(maxBytes) : 0
            try? handle.seek(toOffset: startOffset)
            let data = (try? handle.readToEnd()) ?? Data()
            // The byte cut can land inside a multi-byte character; skip its continuation bytes.
            let body = startOffset > 0 ? data.drop(while: { $0 & 0xC0 == 0x80 }) : data
            return String(decoding: body, as: UTF8.self)
        }
    }

    /// The end of the log, at most `maxBytes`, from the start of a line on: what rotated away and what is written now.
    public func readRecent(maxBytes: Int = 5 * 1024 * 1024) -> Data {
        queue.sync {
            var parts: [Data] = []
            var left = maxBytes
            for index in 0 ... maxFiles where left > 0 {
                guard let handle = try? FileHandle(forReadingFrom: rotatedFileURL(index: index)) else { continue }
                defer { try? handle.close() }
                let size = Int((try? handle.seekToEnd()) ?? 0), offset = max(0, size - left)
                // From the byte before, to see whether a line starts at the cut.
                try? handle.seek(toOffset: UInt64(max(0, offset - 1)))
                var part = (try? handle.readToEnd()) ?? Data()
                if offset > 0 { part = part.firstIndex(of: 0x0A).map { part[($0 + 1)...] } ?? Data() }
                parts.append(part)
                left -= size
            }
            return parts.reversed().reduce(into: Data()) { $0.append($1) }
        }
    }

    public func clear() {
        queue.sync {
            removeLogsWithContent()
            for index in 0 ... maxFiles { try? fileManager.removeItem(at: rotatedFileURL(index: index)) }
        }
    }

    public func flush() { queue.sync {} }

    public func clearLegacyCacheDirectory() {
        queue.sync {
            guard let caches = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first else { return }
            let legacy = Self.logDirectory(baseDirectory: caches)
            if legacy.standardizedFileURL != logDirectory.standardizedFileURL { try? fileManager.removeItem(at: legacy) }
        }
    }

    private func rotateIfNeeded() throws {
        let attributes = try fileManager.attributesOfItem(atPath: logFileURL.path)
        guard let size = attributes[.size] as? NSNumber, size.intValue >= maxFileSize else { return }
        for index in stride(from: maxFiles, through: 1, by: -1) {
            let destination = rotatedFileURL(index: index)
            try? fileManager.removeItem(at: destination)
            try? fileManager.moveItem(at: rotatedFileURL(index: index - 1), to: destination)
        }
        fileManager.createFile(atPath: logFileURL.path, contents: nil)
    }

    /// `/Users/<name>` on a Mac: paths in messages would tell who it is.
    static let userFolder: String? = {
        let parts = NSHomeDirectory().split(separator: "/")
        return parts.count >= 2 && parts[0] == "Users" ? "/Users/\(parts[1])" : nil
    }()

    static func defaultBaseDirectory() -> URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first ?? URL(fileURLWithPath: NSTemporaryDirectory())
    }
    static func logDirectory(baseDirectory: URL) -> URL { baseDirectory.appendingPathComponent("Logs", isDirectory: true) }
}
