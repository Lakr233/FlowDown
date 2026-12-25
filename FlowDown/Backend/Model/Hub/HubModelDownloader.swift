import CryptoKit
import Foundation
import Storage

enum HubDownloadError: LocalizedError, Equatable {
    case network(String)
    case insufficientSpace(required: Int64, available: Int64)
    case diskFull
    case fileNotFound(String)
    case integrityMismatch(String)
    case server(Int)
    case emptyRepository
    case cancelled

    var errorDescription: String? {
        switch self {
        case let .network(detail):
            String(localized: "The download stopped because the network connection failed. Downloaded data is kept, so you can try again to continue where it stopped.") + (detail.isEmpty ? "" : "\n\n" + detail)
        case let .insufficientSpace(required, available):
            String(localized: "Not enough storage space. This download needs \(Self.bytes(required)), but only \(Self.bytes(available)) is available.")
        case .diskFull:
            String(localized: "Not enough storage space to finish the download. Free up some space and try again.")
        case let .fileNotFound(path):
            String(localized: "The file \(path) was not found on the server.")
        case let .integrityMismatch(path):
            String(localized: "The file \(path) did not match the size or checksum published by the server.")
        case let .server(status):
            String(localized: "The server returned an unexpected response (\(status)).")
        case .emptyRepository:
            String(localized: "This model has no files to download.")
        case .cancelled:
            String(localized: "Operation Cancelled")
        }
    }

    static func bytes(_ count: Int64) -> String { ByteCountFormatter.string(fromByteCount: max(0, count), countStyle: .file) }
}

struct HubDownloadSnapshot: Equatable {
    enum Phase: Equatable {
        case preparing
        case downloading
        case verifying
        case installing
        case completed
        case failed
        case cancelled
    }

    var phase: Phase = .preparing
    var totalBytes: Int64 = 0
    var completedBytes: Int64 = 0
    var bytesPerSecond: Int64 = 0
    var currentFile = ""
    var fileCount = 0
    var finishedFiles = 0
    var error: HubDownloadError?

    var fractionCompleted: Double {
        guard totalBytes > 0 else { return phase == .completed ? 1 : 0 }
        return min(1, max(0, Double(completedBytes) / Double(totalBytes)))
    }
}

/// Downloads one repository from any `ModelHub` into
/// `Models.Local.Temp/<sha1(repository)>/` and installs it into `Models.Local/<folderName>/`
/// with the existing `content/` + `manifest/info.plist` layout.
///
/// Staging layout:
/// - `download.json` the hub, repository and file list the staged bytes belong to
/// - `partial/<path>` bytes received so far (resumed with `Range`)
/// - `content/<path>` files that passed size and checksum verification
///
/// Interrupted runs keep everything; cancelling removes the staging directory.
final class HubModelDownloader {
    struct Configuration {
        /// Consecutive failed attempts (without new bytes) before giving up on a file.
        var maxAttempts = 5
        var retryDelay: (Int) -> TimeInterval = { attempt in min(pow(2, Double(attempt - 1)), 16) }
        var availableCapacity: (URL) -> Int64? = HubModelDownloader.systemAvailableCapacity
        /// Space kept free on top of the remaining download.
        var reservedBytes: Int64 = 64 * 1024 * 1024
        var now: () -> Date = Date.init
        var progressInterval: TimeInterval = 0.2
    }

    struct StagingState: Codable, Equatable {
        var source: ModelHubSource
        var repository: String
        var files: [HubRepositoryFile]
    }

    let hub: any ModelHub
    let repository: String
    let transport: HubTransport
    let stagingDir: URL
    let modelsDir: URL
    let configuration: Configuration
    /// What the folder of the installed model is called.
    let folderName: (LocalModel) throws -> String

    /// Called on an arbitrary thread whenever the snapshot changes (throttled while downloading).
    var onUpdate: ((HubDownloadSnapshot) -> Void)?

    private let lock = NSLock()
    private var current = HubDownloadSnapshot()
    private let fm = FileManager.default
    private var speedSamples: [(time: Date, bytes: Int64)] = []
    private var lastPublish = Date.distantPast

    var snapshot: HubDownloadSnapshot { lock.withLock { current } }

    init(hub: any ModelHub, repository: String, transport: HubTransport, stagingDir: URL, modelsDir: URL, configuration: Configuration = .init(), folderName: @escaping (LocalModel) throws -> String = { $0.id }) {
        self.hub = hub
        self.repository = repository
        self.transport = transport
        self.stagingDir = stagingDir
        self.modelsDir = modelsDir
        self.configuration = configuration
        self.folderName = folderName
    }

    // MARK: Staging paths

    var stateURL: URL { stagingDir.appendingPathComponent("download.json") }
    var partialDir: URL { stagingDir.appendingPathComponent("partial", isDirectory: true) }
    var contentDir: URL { stagingDir.appendingPathComponent("content", isDirectory: true) }

    private func partialURL(_ file: HubRepositoryFile) -> URL { partialDir.appendingPathComponent(file.path) }
    private func contentURL(_ file: HubRepositoryFile) -> URL { contentDir.appendingPathComponent(file.path) }

    static func systemAvailableCapacity(_ url: URL) -> Int64? {
        var probe = url
        while !FileManager.default.fileExists(atPath: probe.path), probe.pathComponents.count > 1 { probe.deleteLastPathComponent() }
        let values = try? probe.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        if let important = values?.volumeAvailableCapacityForImportantUsage, important > 0 { return important }
        return values?.volumeAvailableCapacity.map(Int64.init)
    }

    /// Bytes already staged for this repository from the given source, or nil when nothing is staged.
    static func stagedBytes(stagingDir: URL, source: ModelHubSource, repository: String) -> Int64? {
        guard let data = try? Data(contentsOf: stagingDir.appendingPathComponent("download.json")),
              let state = try? JSONDecoder().decode(StagingState.self, from: data),
              state.source == source, state.repository == repository
        else { return nil }
        var total: Int64 = 0
        for file in state.files {
            for dir in ["content", "partial"] {
                let url = stagingDir.appendingPathComponent(dir).appendingPathComponent(file.path)
                total += Int64((try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0)
            }
        }
        return total > 0 ? total : nil
    }

    private static let runningLock = NSLock()
    private nonisolated(unsafe) static var runningStagingPaths: [String] = []

    /// Removes what stopped downloads left in `directory`. A download that is running keeps its files, and none can start
    /// meanwhile. `notNewerThan`: nor does it remove one that went on since.
    static func removeUnfinishedDownloads(in directory: URL, notNewerThan time: Int64? = nil) {
        runningLock.withLock {
            DataMaintenance.removeContents(
                of: directory, keeping: runningStagingPaths.map { URL(fileURLWithPath: $0, isDirectory: true) }, notNewerThan: time,
            )
        }
    }

    // MARK: Run

    @discardableResult
    func run() async throws -> LocalModel {
        let stagingPath = stagingDir.standardizedFileURL.path
        Self.runningLock.withLock { Self.runningStagingPaths.append(stagingPath) }
        defer {
            Self.runningLock.withLock {
                if let index = Self.runningStagingPaths.firstIndex(of: stagingPath) { Self.runningStagingPaths.remove(at: index) }
            }
        }
        do {
            let model = try await perform()
            update(force: true) {
                $0.phase = .completed
                $0.bytesPerSecond = 0
            }
            return model
        } catch {
            let mapped = Self.map(error, cancelled: Task.isCancelled)
            if mapped == .cancelled {
                try? fm.removeItem(at: stagingDir)
                update(force: true) {
                    $0.phase = .cancelled
                    $0.error = .cancelled
                    $0.bytesPerSecond = 0
                }
            } else {
                update(force: true) {
                    $0.phase = .failed
                    $0.error = mapped
                    $0.bytesPerSecond = 0
                }
            }
            throw mapped
        }
    }

    private func perform() async throws -> LocalModel {
        update(force: true) { $0 = HubDownloadSnapshot() }
        let files = try await prepareStaging()
        try Task.checkCancellation()

        let sizes = files.map { $0.size ?? 0 }
        var received = Dictionary(uniqueKeysWithValues: files.map { ($0.path, stagedLength(of: $0)) })
        let remaining = zip(files, sizes).reduce(Int64(0)) { total, pair in total + max(0, pair.1 - (received[pair.0.path] ?? 0)) }
        if let available = configuration.availableCapacity(modelsDir), available < remaining + configuration.reservedBytes {
            throw HubDownloadError.insufficientSpace(required: remaining + configuration.reservedBytes, available: available)
        }
        speedSamples = [(configuration.now(), received.values.reduce(0, +))]
        update(force: true) {
            $0.phase = .downloading
            $0.fileCount = files.count
            $0.totalBytes = sizes.reduce(0, +)
            $0.completedBytes = received.values.reduce(0, +)
        }

        for file in files {
            try Task.checkCancellation()
            update(force: true) { $0.currentFile = file.path }
            try await fetch(file) { length in
                received[file.path] = length
                let total = received.values.reduce(0, +)
                let speed = self.speed(total)
                self.update {
                    $0.completedBytes = total
                    $0.bytesPerSecond = speed
                }
            }
            let finalLength = stagedLength(of: file)
            received[file.path] = finalLength
            let completed = received.values.reduce(0, +)
            update(force: true) {
                $0.finishedFiles += 1
                if file.size == nil { $0.totalBytes += finalLength }
                $0.completedBytes = completed
            }
        }

        try Task.checkCancellation()
        update(force: true) {
            $0.phase = .installing
            $0.currentFile = ""
            $0.bytesPerSecond = 0
        }
        return try install(files: files)
    }

    /// Fetches the file list and reconciles it with whatever an earlier run left behind.
    private func prepareStaging() async throws -> [HubRepositoryFile] {
        var previous: StagingState?
        if let data = try? Data(contentsOf: stateURL) { previous = try? JSONDecoder().decode(StagingState.self, from: data) }
        if let previous, previous.source != hub.source || previous.repository != repository {
            try? fm.removeItem(at: stagingDir)
        }

        let files = try await withRetries { try await self.hub.files(repository: self.repository, transport: self.transport) }
        guard !files.isEmpty else { throw HubDownloadError.emptyRepository }

        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        // A file whose published size or checksum changed since the last run starts over.
        if let previous, previous.source == hub.source, previous.repository == repository {
            let old = Dictionary(previous.files.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
            for file in files where old[file.path] != nil && old[file.path] != file {
                try? fm.removeItem(at: partialURL(file))
                try? fm.removeItem(at: contentURL(file))
            }
        }
        let state = StagingState(source: hub.source, repository: repository, files: files)
        try JSONEncoder().encode(state).write(to: stateURL, options: .atomic)
        return files
    }

    private func stagedLength(of file: HubRepositoryFile) -> Int64 {
        if let length = length(of: contentURL(file)) { return length }
        return length(of: partialURL(file)) ?? 0
    }

    private func length(of url: URL) -> Int64? {
        (try? fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
    }

    private func fetch(_ file: HubRepositoryFile, onLength: @escaping (Int64) -> Void) async throws {
        let finalURL = contentURL(file)
        if fm.fileExists(atPath: finalURL.path) {
            if try verify(file, at: finalURL) { return }
            try? fm.removeItem(at: finalURL)
        }

        let partial = partialURL(file)
        let remote = try hub.downloadURL(repository: repository, path: file.path)
        var failures = 0
        while true {
            try Task.checkCancellation()
            var offset = length(of: partial) ?? 0
            if let expected = file.size, offset > expected {
                try? fm.removeItem(at: partial)
                offset = 0
            }
            onLength(offset)
            if file.size == 0, !fm.fileExists(atPath: partial.path) {
                try fm.createDirectory(at: partial.deletingLastPathComponent(), withIntermediateDirectories: true)
                fm.createFile(atPath: partial.path, contents: Data())
            }

            if file.size.map({ offset < $0 }) ?? true {
                do {
                    try await transport.download(.hubGET(remote, accept: "*/*"), to: partial, resumingFrom: offset, onLength: onLength)
                } catch {
                    var mapped = Self.map(error, cancelled: Task.isCancelled)
                    if case .fileNotFound = mapped { mapped = .fileNotFound(file.path) }
                    switch mapped {
                    case .cancelled, .insufficientSpace, .diskFull, .fileNotFound: throw mapped
                    case .server(416):
                        // Our partial bytes no longer line up with the remote file.
                        try? fm.removeItem(at: partial)
                    default: break
                    }
                    if (length(of: partial) ?? 0) > offset { failures = 0 }
                    failures += 1
                    if failures >= configuration.maxAttempts { throw mapped }
                    Logger.model.errorFile("download of \(file.path) failed (attempt \(failures)): \(error.logCode)")
                    try await sleep(configuration.retryDelay(failures))
                    continue
                }
            }

            update(force: true) { $0.phase = .verifying }
            let valid = try verify(file, at: partial)
            update(force: true) { $0.phase = .downloading }
            if valid {
                try fm.createDirectory(at: finalURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? fm.removeItem(at: finalURL)
                try fm.moveItem(at: partial, to: finalURL)
                return
            }
            try? fm.removeItem(at: partial)
            failures += 1
            if failures >= configuration.maxAttempts { throw HubDownloadError.integrityMismatch(file.path) }
            try await sleep(configuration.retryDelay(failures))
        }
    }

    private func withRetries<T>(_ body: () async throws -> T) async throws -> T {
        var failures = 0
        while true {
            do { return try await body() } catch {
                if let hubError = error as? ModelHubError {
                    switch hubError {
                    case let .repositoryNotFound(id), let .invalidRepositoryIdentifier(id): throw HubDownloadError.fileNotFound(id)
                    case let .invalidResponse(status) where (400 ..< 500).contains(status): throw HubDownloadError.server(status)
                    default: break
                    }
                }
                let mapped = Self.map(error, cancelled: Task.isCancelled)
                if mapped == .cancelled { throw mapped }
                failures += 1
                if failures >= configuration.maxAttempts { throw mapped }
                try await sleep(configuration.retryDelay(failures))
            }
        }
    }

    private func sleep(_ seconds: TimeInterval) async throws {
        guard seconds > 0 else { return try Task.checkCancellation() }
        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    // MARK: Verification

    func verify(_ file: HubRepositoryFile, at url: URL) throws -> Bool {
        guard let actual = length(of: url) else { return false }
        if let expected = file.size, actual != expected { return false }
        guard let checksum = file.checksum else { return true }
        return try Self.checksumMatches(checksum, fileURL: url, size: actual)
    }

    static func checksumMatches(_ checksum: HubFileChecksum, fileURL: URL, size: Int64) throws -> Bool {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        let chunk = 4 * 1024 * 1024
        switch checksum {
        case let .sha256(expected):
            var hasher = SHA256()
            while let data = try handle.read(upToCount: chunk), !data.isEmpty {
                try Task.checkCancellation()
                hasher.update(data: data)
            }
            return hex(hasher.finalize()) == expected.lowercased()
        case let .gitBlobSHA1(expected):
            var hasher = Insecure.SHA1()
            hasher.update(data: Data("blob \(size)\0".utf8))
            while let data = try handle.read(upToCount: chunk), !data.isEmpty {
                try Task.checkCancellation()
                hasher.update(data: data)
            }
            return hex(hasher.finalize()) == expected.lowercased()
        }
    }

    private static func hex(_ digest: some Sequence<UInt8>) -> String { digest.map { String(format: "%02x", $0) }.joined() }

    // MARK: Install

    /// Writes the manifest next to the verified content and renames the whole folder into
    /// `Models.Local` in one step, so the model list never sees a half-installed model.
    private func install(files: [HubRepositoryFile]) throws -> LocalModel {
        let size = files.reduce(UInt64(0)) { $0 + UInt64(max(0, length(of: contentURL($1)) ?? 0)) }
        let model = LocalModel(model_identifier: repository, downloaded: configuration.now(), size: size, capabilities: [])
        let installDir = stagingDir.appendingPathComponent("install", isDirectory: true)
        try? fm.removeItem(at: installDir)
        try fm.createDirectory(at: installDir.appendingPathComponent("manifest", isDirectory: true), withIntermediateDirectories: true)
        try PropertyListEncoder().encode(model).write(to: installDir.appendingPathComponent("manifest/info.plist"), options: .atomic)

        let installedContent = installDir.appendingPathComponent("content", isDirectory: true)
        try fm.moveItem(at: contentDir, to: installedContent)
        do {
            try fm.createDirectory(at: modelsDir, withIntermediateDirectories: true)
            try fm.moveItem(at: installDir, to: modelsDir.appendingPathComponent(folderName(model), isDirectory: true))
        } catch {
            try? fm.moveItem(at: installedContent, to: contentDir)
            try? fm.removeItem(at: installDir)
            throw error
        }
        try? fm.removeItem(at: stagingDir)
        return model
    }

    // MARK: Progress

    private func update(force: Bool = false, _ change: (inout HubDownloadSnapshot) -> Void) {
        let value = lock.withLock { () -> HubDownloadSnapshot in
            change(&current)
            return current
        }
        let now = configuration.now()
        guard force || now.timeIntervalSince(lastPublish) >= configuration.progressInterval else { return }
        lastPublish = now
        onUpdate?(value)
    }

    /// Average throughput over the last few seconds.
    private func speed(_ total: Int64) -> Int64 {
        let now = configuration.now()
        speedSamples.append((now, total))
        speedSamples.removeAll { now.timeIntervalSince($0.time) > 3 }
        guard let first = speedSamples.first, now.timeIntervalSince(first.time) > 0.25 else { return lock.withLock { current.bytesPerSecond } }
        return max(0, Int64(Double(total - first.bytes) / now.timeIntervalSince(first.time)))
    }

    // MARK: Errors

    static func map(_ error: Error, cancelled: Bool) -> HubDownloadError {
        if cancelled || error is CancellationError { return .cancelled }
        if let error = error as? HubDownloadError { return error }
        if let error = error as? HubTransportError {
            switch error {
            case let .httpStatus(status) where status == 404 || status == 410: return .fileNotFound("")
            case let .httpStatus(status): return .server(status)
            case let .write(domain, code):
                if isOutOfSpace(domain: domain, code: code) { return .diskFull }
                return .network(NSError(domain: domain, code: code).localizedDescription)
            }
        }
        if let error = error as? ModelHubError {
            switch error {
            case let .repositoryNotFound(id), let .invalidRepositoryIdentifier(id): return .fileNotFound(id)
            case let .invalidResponse(status): return .server(status)
            }
        }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain, nsError.code == NSURLErrorCancelled { return .cancelled }
        if isOutOfSpace(domain: nsError.domain, code: nsError.code) { return .diskFull }
        return .network(nsError.localizedDescription)
    }

    static func isOutOfSpace(domain: String, code: Int) -> Bool {
        (domain == NSPOSIXErrorDomain && code == Int(ENOSPC)) || (domain == NSCocoaErrorDomain && code == NSFileWriteOutOfSpaceError)
    }
}
