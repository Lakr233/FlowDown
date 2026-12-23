import Combine
import ConfigurableKit
import CryptoKit
@preconcurrency @testable import FlowDown
import Foundation
import Storage
import Testing

// MARK: - Fixtures and fakes

enum HubFixture {
    static func data(_ name: String) throws -> Data {
        try Data(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/ModelHub/\(name)"))
    }

    static func sha256(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    static func gitBlobSHA1(_ data: Data) -> String {
        var hasher = Insecure.SHA1()
        hasher.update(data: Data("blob \(data.count)\0".utf8))
        hasher.update(data: data)
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// A ModelScope `repo/files` response for the given files, in the shape of `modelscope_files.json`.
    static func modelScopeFiles(_ files: [(path: String, data: Data)], sha: (Data) -> String? = { sha256($0) }) -> Data {
        let entries: [[String: Any]] = files.map { file in
            var entry: [String: Any] = ["Name": (file.path as NSString).lastPathComponent, "Path": file.path, "Type": "blob", "Size": file.data.count, "IsLFS": false]
            if let value = sha(file.data) { entry["Sha256"] = value }
            return entry
        } + [["Name": "weights", "Path": "weights", "Type": "tree", "Size": 0]]
        return try! JSONSerialization.data(withJSONObject: ["Code": 200, "Success": true, "Data": ["Files": entries]])
    }
}

/// In-memory hub transport. File bodies are served with HTTP Range semantics; hooks let tests
/// inject failures, pauses and wrong bodies.
final class FakeHubTransport: HubTransport, @unchecked Sendable {
    struct DownloadCall: Equatable {
        let url: URL
        let offset: Int64
        let range: String?
    }

    private let lock = NSLock()
    var metadata: [String: (status: Int, body: Data)] = [:]
    var bodies: [String: Data] = [:]
    /// Per call: return a number of bytes to deliver before throwing `error`, or nil to deliver everything.
    var interruption: ((DownloadCall, Int) -> (bytes: Int, error: Error)?)?
    var status: ((DownloadCall) -> Int)?
    /// Called after the first chunk has been written; awaiting here keeps the transfer "in flight".
    var onFirstChunk: (() async -> Void)?
    private(set) var downloadCalls: [DownloadCall] = []
    private(set) var metadataCalls: [URL] = []

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard let url = request.url else { throw URLError(.badURL) }
        lock.withLock { metadataCalls.append(url) }
        let entry = metadata[url.absoluteString] ?? (404, Data())
        return (entry.body, HTTPURLResponse(url: url, statusCode: entry.status, httpVersion: nil, headerFields: nil)!)
    }

    func download(_ request: URLRequest, to fileURL: URL, resumingFrom offset: Int64, onLength: @escaping (Int64) -> Void) async throws {
        guard let url = request.url else { throw URLError(.badURL) }
        let call = DownloadCall(url: url, offset: offset, range: Self.rangeRequest(request, offset: offset).value(forHTTPHeaderField: "Range"))
        let index = lock.withLock { () -> Int in
            downloadCalls.append(call)
            return downloadCalls.count - 1
        }
        let code = status?(call) ?? (bodies[url.absoluteString] == nil ? 404 : (offset > 0 ? 206 : 200))
        guard code == 200 || code == 206 else { throw HubTransportError.httpStatus(code) }
        let body = bodies[url.absoluteString] ?? Data()
        let start = code == 206 ? Int(offset) : 0
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: fileURL.path) { FileManager.default.createFile(atPath: fileURL.path, contents: nil) }
        let handle = try FileHandle(forWritingTo: fileURL)
        defer { try? handle.close() }
        try handle.truncate(atOffset: UInt64(start))
        try handle.seek(toOffset: UInt64(start))
        var remaining = start < body.count ? body[start...] : Data()[...]
        let cut = interruption?(call, index)
        var delivered = 0
        var length = Int64(start)
        while !remaining.isEmpty {
            let size = min(1024, remaining.count, cut.map { max(0, $0.bytes - delivered) } ?? Int.max)
            if size == 0 { break }
            try handle.write(contentsOf: remaining.prefix(size))
            remaining = remaining.dropFirst(size)
            delivered += size
            length += Int64(size)
            onLength(length)
            if delivered == size, let onFirstChunk {
                self.onFirstChunk = nil
                await onFirstChunk()
            }
            try Task.checkCancellation()
        }
        if let cut { throw cut.error }
    }
}

private struct Harness {
    let root: URL
    let stagingDir: URL
    let modelsDir: URL
    let transport = FakeHubTransport()
    let hub = ModelScopeHub(endpoint: URL(string: "https://hub.example.invalid")!)
    let repository = "mlx-community/Tiny-Model-4bit"

    init() {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ModelHubTests").appendingPathComponent(UUID().uuidString)
        modelsDir = root.appendingPathComponent("Models.Local", isDirectory: true)
        stagingDir = root.appendingPathComponent("Models.Local.Temp", isDirectory: true).appendingPathComponent("staging")
    }

    func serve(_ files: [(path: String, data: Data)], sha: @escaping (Data) -> String? = { HubFixture.sha256($0) }) throws {
        let list = try hub.fileListRequest(repository: repository).url!.absoluteString
        transport.metadata[list] = (200, HubFixture.modelScopeFiles(files, sha: sha))
        for file in files {
            let url = try hub.downloadURL(repository: repository, path: file.path)
            transport.bodies[url.absoluteString] = file.data
        }
    }

    func downloader(maxAttempts: Int = 3, capacity: Int64? = nil, hub: (any ModelHub)? = nil) -> HubModelDownloader {
        var configuration = HubModelDownloader.Configuration()
        configuration.maxAttempts = maxAttempts
        configuration.retryDelay = { _ in 0 }
        configuration.availableCapacity = { _ in capacity }
        configuration.reservedBytes = 0
        configuration.progressInterval = 0
        return HubModelDownloader(hub: hub ?? self.hub, repository: repository, transport: transport, stagingDir: stagingDir, modelsDir: modelsDir, configuration: configuration)
    }

    func cleanUp() { try? FileManager.default.removeItem(at: root) }

    func installedModelDirs() -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: modelsDir, includingPropertiesForKeys: nil)) ?? []
    }
}

private let weights = Data((0 ..< 10000).map { UInt8($0 % 251) })
private let config = Data(#"{"model_type":"qwen2"}"#.utf8)

// MARK: - Sources

struct ModelHubSourceTests {
    @Test
    func `hugging face builds search, file list, download and card requests`() throws {
        let hub = HuggingFaceHub()
        let search = try #require(hub.searchRequest(for: HubSearchQuery(keyword: " Qwen ", verifiedAuthorOnly: true, textGenerationOnly: true))?.url)
        let items = try #require(URLComponents(url: search, resolvingAgainstBaseURL: false)?.queryItems)
        #expect(search.host == "huggingface.co" && search.path == "/api/models")
        #expect(items.map(\.name) == ["full", "author", "filter", "sort", "search"])
        #expect(items.first { $0.name == "author" }?.value == "mlx-community" && items.first { $0.name == "filter" }?.value == "text-generation" && items.first { $0.name == "search" }?.value == "Qwen")
        let open = try #require(hub.searchRequest(for: HubSearchQuery(keyword: "", verifiedAuthorOnly: false, textGenerationOnly: false))?.url)
        #expect(URLComponents(url: open, resolvingAgainstBaseURL: false)?.queryItems?.map(\.name) == ["full", "sort"])

        #expect(try hub.fileListRequest(repository: "mlx-community/Qwen2.5-0.5B-Instruct-4bit").url?.absoluteString == "https://huggingface.co/api/models/mlx-community/Qwen2.5-0.5B-Instruct-4bit/tree/main?recursive=1")
        #expect(try hub.downloadURL(repository: "mlx-community/Qwen2.5-0.5B-Instruct-4bit", path: "sub dir/model.safetensors").absoluteString == "https://huggingface.co/mlx-community/Qwen2.5-0.5B-Instruct-4bit/resolve/main/sub%20dir/model.safetensors")
        #expect(try hub.modelCardRequest(repository: "a/b").url?.absoluteString == "https://huggingface.co/a/b/resolve/main/README.md")
        #expect(hub.webPageURL(repository: "a/b")?.absoluteString == "https://huggingface.co/a/b")
        for invalid in ["", "a", "a/b/c", "../b", "a/..", "a b/c", "a/b?x"] {
            #expect(throws: ModelHubError.self) { try hub.fileListRequest(repository: invalid) }
        }
    }

    @Test
    func `hugging face parses real search and tree responses with checksums`() throws {
        let hub = HuggingFaceHub()
        let models = try hub.parseSearchResponse(HubFixture.data("huggingface_search.json"))
        #expect(models.map(\.id) == ["mlx-community/Qwen2.5-Coder-7B-Instruct-4bit", "mlx-community/Qwen3-4B-Instruct-2507-4bit", "mlx-community/Qwen3-8B-4bit"])
        #expect(models.allSatisfy { $0.source == .huggingFace && $0.author == "mlx-community" && $0.task == "text-generation" } && models[0].downloads == 221_397)

        let files = try hub.parseFileList(HubFixture.data("huggingface_tree.json"))
        #expect(files.map(\.path) == ["config.json", "model.safetensors", "tokenizer_config.json"])
        #expect(files.map(\.size) == [783, 278_064_920, 7308] && files.totalSize == 278_073_011)
        #expect(files[0].checksum == .gitBlobSHA1("e3c0e76e4e54c951f36d49e3042347b58382136e"))
        #expect(files[1].checksum == .sha256("ddffab9cbc7bf6dde941c6724841eeca8981fcfa81ca20ff8efff1396326d153"))

        // The real config.json downloaded from both hubs matches the git blob id Hugging Face publishes.
        let real = try HubFixture.data("qwen25_config.json")
        #expect(HubFixture.gitBlobSHA1(real) == "e3c0e76e4e54c951f36d49e3042347b58382136e")
        #expect(HuggingFaceHub.strippingFrontMatter("---\nlicense: mit\n---\n# Title\n") == "# Title\n")
    }

    @Test
    func `modelscope builds openapi search and legacy repo requests`() throws {
        let hub = ModelScopeHub()
        let search = try #require(hub.searchRequest(for: HubSearchQuery(keyword: "Qwen", verifiedAuthorOnly: true, textGenerationOnly: true))?.url)
        #expect(search.absoluteString == "https://modelscope.cn/openapi/v1/models?search=Qwen&owner=mlx-community&filter.task=text-generation&sort=downloads&page_number=1&page_size=50")
        let open = try #require(hub.searchRequest(for: HubSearchQuery(keyword: "  ", verifiedAuthorOnly: false, textGenerationOnly: false))?.url)
        #expect(open.absoluteString == "https://modelscope.cn/openapi/v1/models?sort=downloads&page_number=1&page_size=50")

        let repo = "mlx-community/Qwen2.5-0.5B-Instruct-4bit"
        #expect(try hub.fileListRequest(repository: repo).url?.absoluteString == "https://modelscope.cn/api/v1/models/mlx-community/Qwen2.5-0.5B-Instruct-4bit/repo/files?Recursive=true&Revision=master")
        #expect(try hub.downloadURL(repository: repo, path: "model.safetensors").absoluteString == "https://modelscope.cn/api/v1/models/mlx-community/Qwen2.5-0.5B-Instruct-4bit/repo?Revision=master&FilePath=model.safetensors")
        #expect(try hub.downloadURL(repository: repo, path: "a b/c+d&e.json").absoluteString == "https://modelscope.cn/api/v1/models/mlx-community/Qwen2.5-0.5B-Instruct-4bit/repo?Revision=master&FilePath=a%20b/c%2Bd%26e.json")
        #expect(try hub.modelCardRequest(repository: repo).url?.absoluteString == "https://modelscope.cn/openapi/v1/models/mlx-community/Qwen2.5-0.5B-Instruct-4bit")
        #expect(hub.webPageURL(repository: repo)?.absoluteString == "https://modelscope.cn/models/mlx-community/Qwen2.5-0.5B-Instruct-4bit")
        #expect(throws: ModelHubError.self) { try hub.downloadURL(repository: "../x", path: "a") }
    }

    @Test
    func `modelscope parses real search, file list and model card responses`() throws {
        let hub = ModelScopeHub()
        let models = try hub.parseSearchResponse(HubFixture.data("modelscope_search.json"))
        #expect(models.map(\.id) == ["mlx-community/Qwen3-235B-A22B-Instruct-2507-5bit", "mlx-community/Qwen3-14B-4bit", "mlx-community/Qwen3-4B-Instruct-2507-4bit"])
        #expect(models.allSatisfy { $0.source == .modelScope && $0.author == "mlx-community" && $0.task == "text-generation" } && models[0].downloads == 85616)
        #expect(throws: (any Error).self) { try hub.parseSearchResponse(Data(#"{"success":false,"code":"InputParameterError","message":"invalid page_size"}"#.utf8)) }

        let files = try hub.parseFileList(HubFixture.data("modelscope_files.json"))
        #expect(files.map(\.path) == ["config.json", "model.safetensors", "tokenizer_config.json"])
        #expect(files.map(\.size) == [783, 278_064_920, 7308])
        #expect(files[0].checksum == .sha256("b045e57ea90b8f1b35f89f954b176a5c1faa02bd0af2c89bcec191239d66cef4"))
        #expect(files[1].checksum == .sha256("ddffab9cbc7bf6dde941c6724841eeca8981fcfa81ca20ff8efff1396326d153"))
        #expect(HubFixture.sha256(try HubFixture.data("qwen25_config.json")) == "b045e57ea90b8f1b35f89f954b176a5c1faa02bd0af2c89bcec191239d66cef4")
        #expect(throws: (any Error).self) { try hub.parseFileList(Data(#"{"Code":10010205001,"Message":"record not found","Success":false}"#.utf8)) }

        let card = try #require(hub.parseModelCard(HubFixture.data("modelscope_detail.json")))
        #expect(card.contains("# mlx-community/Qwen2.5-0.5B-Instruct-4bit") && card.contains("mlx-lm"))
    }

    @Test
    func `region picks the default source and the last choice is remembered`() throws {
        #expect(ModelHubSource.regionDefault(locale: Locale(identifier: "zh_CN")) == .modelScope)
        #expect(ModelHubSource.regionDefault(locale: Locale(identifier: "zh-Hans_CN")) == .modelScope)
        #expect(ModelHubSource.regionDefault(locale: Locale(identifier: "en_CN")) == .modelScope)
        #expect(ModelHubSource.regionDefault(locale: Locale(identifier: "zh_TW")) == .huggingFace)
        #expect(ModelHubSource.regionDefault(locale: Locale(identifier: "zh-Hans_SG")) == .huggingFace)
        #expect(ModelHubSource.regionDefault(locale: Locale(identifier: "en_US")) == .huggingFace)
        try ModelTest.withTempDefaults("ModelHubSource") { storage in
            #expect(ModelHubSource.preferred(storage: storage, locale: Locale(identifier: "zh_CN")) == .modelScope)
            ModelHubSource.remember(.huggingFace, storage: storage)
            #expect(ModelHubSource.preferred(storage: storage, locale: Locale(identifier: "zh_CN")) == .huggingFace)
            ModelHubSource.remember(.modelScope, storage: storage)
            #expect(ModelHubSource.preferred(storage: storage, locale: Locale(identifier: "en_US")) == .modelScope)
        }
        #expect(ModelHubSource.huggingFace.displayName == "Hugging Face" && !ModelHubSource.modelScope.displayName.isEmpty)
        #expect(ModelHubSource.modelScope.hub.source == .modelScope && ModelHubSource.huggingFace.hub.source == .huggingFace)
    }
}

// MARK: - Downloader

struct HubModelDownloaderTests {
    @Test
    func `downloads, verifies and atomically installs in the existing local model layout`() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        try h.serve([("config.json", config), ("weights/model.safetensors", weights)])
        let downloader = h.downloader()
        let snapshots = ModelTest.Locked([HubDownloadSnapshot]())
        downloader.onUpdate = { snapshot in snapshots.withLock { $0.append(snapshot) } }

        let model = try await downloader.run()

        #expect(model.model_identifier == h.repository && model.size == UInt64(config.count + weights.count) && model.capabilities.isEmpty)
        let installed = h.modelsDir.appendingPathComponent(model.id)
        #expect(h.installedModelDirs().map(\.lastPathComponent) == [model.id])
        #expect(try Data(contentsOf: installed.appendingPathComponent("content/config.json")) == config)
        #expect(try Data(contentsOf: installed.appendingPathComponent("content/weights/model.safetensors")) == weights)
        let manifest = try PropertyListDecoder().decode(LocalModel.self, from: Data(contentsOf: installed.appendingPathComponent("manifest/info.plist")))
        #expect(manifest == model)
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: installed.path)) == ["content", "manifest"])
        #expect(!FileManager.default.fileExists(atPath: h.stagingDir.path))

        let phases = snapshots.value.map(\.phase)
        #expect(phases.first == .preparing && phases.contains(.downloading) && phases.contains(.verifying) && phases.contains(.installing) && phases.last == .completed)
        let bytes = snapshots.value.filter { $0.phase == .downloading }.map(\.completedBytes)
        #expect(bytes == bytes.sorted())
        let final = try #require(snapshots.value.last)
        #expect(final.totalBytes == Int64(config.count + weights.count) && final.completedBytes == final.totalBytes && final.fractionCompleted == 1)
        #expect(final.fileCount == 2 && final.finishedFiles == 2 && final.error == nil)
        #expect(h.transport.downloadCalls.allSatisfy { $0.offset == 0 && $0.range == nil })
    }

    @Test
    func `network drop mid-file retries and resumes with a range request`() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        try h.serve([("weights.bin", weights)])
        h.transport.interruption = { _, index in index == 0 ? (4096, URLError(.networkConnectionLost)) : nil }

        let model = try await h.downloader().run()

        let calls = h.transport.downloadCalls
        #expect(calls.count == 2 && calls[0].offset == 0 && calls[1].offset == 4096 && calls[1].range == "bytes=4096-")
        #expect(try Data(contentsOf: h.modelsDir.appendingPathComponent(model.id).appendingPathComponent("content/weights.bin")) == weights)
    }

    @Test
    func `an interrupted run keeps staged bytes and a later run resumes where it stopped`() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        try h.serve([("config.json", config), ("weights.bin", weights)])
        // Every attempt dies after 3000 bytes of weights: the first run gives up, like an app that was killed.
        h.transport.interruption = { call, _ in call.url.absoluteString.contains("weights.bin") ? (3000, URLError(.notConnectedToInternet)) : nil }
        await #expect(throws: HubDownloadError.self) { try await h.downloader(maxAttempts: 1).run() }
        #expect(h.installedModelDirs().isEmpty)
        #expect(FileManager.default.fileExists(atPath: h.stagingDir.appendingPathComponent("content/config.json").path))
        #expect(HubModelDownloader.stagedBytes(stagingDir: h.stagingDir, source: .modelScope, repository: h.repository) == Int64(config.count + 3000))
        #expect(HubModelDownloader.stagedBytes(stagingDir: h.stagingDir, source: .huggingFace, repository: h.repository) == nil)

        h.transport.interruption = nil
        let before = h.transport.downloadCalls.count
        let model = try await h.downloader().run()
        let resumed = Array(h.transport.downloadCalls.dropFirst(before))
        // config.json is already verified and is not fetched again; weights continue at byte 3000.
        #expect(resumed.count == 1 && resumed[0].offset == 3000 && resumed[0].url.absoluteString.contains("weights.bin"))
        #expect(try Data(contentsOf: h.modelsDir.appendingPathComponent(model.id).appendingPathComponent("content/weights.bin")) == weights)
    }

    @Test
    func `cancel stops the transfer and removes staged files`() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        try h.serve([("weights.bin", weights)])
        let started = ModelTest.AsyncGate()
        let release = ModelTest.AsyncGate()
        h.transport.onFirstChunk = {
            await started.open()
            await release.wait()
        }
        let downloader = h.downloader()
        let task = Task { try await downloader.run() }
        await started.wait()
        #expect(FileManager.default.fileExists(atPath: h.stagingDir.appendingPathComponent("partial/weights.bin").path))
        task.cancel()
        await release.open()
        let result = await task.result
        #expect(throws: HubDownloadError.cancelled) { try result.get() }
        #expect(!FileManager.default.fileExists(atPath: h.stagingDir.path) && h.installedModelDirs().isEmpty)
        #expect(downloader.snapshot.phase == .cancelled)
    }

    @Test
    func `removing unfinished downloads keeps the one that is running`() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        try h.serve([("weights.bin", weights)])
        let tempDir = h.stagingDir.deletingLastPathComponent()
        let leftover = tempDir.appendingPathComponent("leftover/partial", isDirectory: true)
        try FileManager.default.createDirectory(at: leftover, withIntermediateDirectories: true)
        try Data("half".utf8).write(to: leftover.appendingPathComponent("weights.bin"))
        let started = ModelTest.AsyncGate()
        let release = ModelTest.AsyncGate()
        h.transport.onFirstChunk = {
            await started.open()
            await release.wait()
        }
        let downloader = h.downloader()
        let task = Task { try await downloader.run() }
        await started.wait()
        HubModelDownloader.removeUnfinishedDownloads(in: tempDir)
        #expect(try FileManager.default.contentsOfDirectory(atPath: tempDir.path) == [h.stagingDir.lastPathComponent])
        await release.open()
        _ = try await task.value
        #expect(h.installedModelDirs().count == 1)

        let stopped = h.stagingDir.appendingPathComponent("partial", isDirectory: true)
        try FileManager.default.createDirectory(at: stopped, withIntermediateDirectories: true)
        HubModelDownloader.removeUnfinishedDownloads(in: tempDir)
        #expect(try FileManager.default.contentsOfDirectory(atPath: tempDir.path).isEmpty)
    }

    @Test
    func `unfinished downloads stay out of backups`() async throws {
        try await ModelTest.withIsolatedManager("ModelHubTests", bootstrap: false) { manager, _ in
            let values = try manager.localModelDownloadTempDir.resourceValues(forKeys: [.isExcludedFromBackupKey])
            #expect(values.isExcludedFromBackup == true)
        }
    }

    @Test
    func `checksum or size mismatch fails after retries and installs nothing`() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        try h.serve([("weights.bin", weights)], sha: { _ in String(repeating: "0", count: 64) })
        let downloader = h.downloader(maxAttempts: 2)
        await #expect(throws: HubDownloadError.integrityMismatch("weights.bin")) { try await downloader.run() }
        #expect(h.transport.downloadCalls.count == 2 && h.installedModelDirs().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: h.stagingDir.appendingPathComponent("partial/weights.bin").path))
        #expect(!FileManager.default.fileExists(atPath: h.stagingDir.appendingPathComponent("content/weights.bin").path))
        #expect(downloader.snapshot.phase == .failed && downloader.snapshot.error == .integrityMismatch("weights.bin"))

        // A body longer than the published size also fails verification.
        let h2 = Harness()
        defer { h2.cleanUp() }
        try h2.serve([("weights.bin", weights)])
        let longURL = try h2.hub.downloadURL(repository: h2.repository, path: "weights.bin").absoluteString
        h2.transport.bodies[longURL] = weights + Data([1])
        await #expect(throws: HubDownloadError.integrityMismatch("weights.bin")) { try await h2.downloader(maxAttempts: 1).run() }
    }

    @Test
    func `missing file and missing repository report not found without retrying`() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        try h.serve([("config.json", config), ("gone.bin", weights)])
        let goneURL = try h.hub.downloadURL(repository: h.repository, path: "gone.bin").absoluteString
        h.transport.bodies.removeValue(forKey: goneURL)
        await #expect(throws: HubDownloadError.fileNotFound("gone.bin")) { try await h.downloader(maxAttempts: 5).run() }
        #expect(h.transport.downloadCalls.filter { $0.url.absoluteString.contains("gone.bin") }.count == 1 && h.installedModelDirs().isEmpty)
        #expect(HubDownloadError.fileNotFound("gone.bin").localizedDescription.contains("gone.bin"))

        let h2 = Harness()
        defer { h2.cleanUp() }
        await #expect(throws: HubDownloadError.fileNotFound(h2.repository)) { try await h2.downloader(maxAttempts: 5).run() }
        #expect(h2.transport.metadataCalls.count == 1)
    }

    @Test
    func `insufficient space is reported before any byte is downloaded`() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        try h.serve([("weights.bin", weights)])
        let downloader = h.downloader(capacity: 100)
        await #expect(throws: HubDownloadError.insufficientSpace(required: Int64(weights.count), available: 100)) { try await downloader.run() }
        #expect(h.transport.downloadCalls.isEmpty && h.installedModelDirs().isEmpty)
        let message = HubDownloadError.insufficientSpace(required: Int64(weights.count), available: 100).localizedDescription
        #expect(!message.isEmpty && !message.contains(" · "))

        // Enough space for the remaining bytes only counts what is still missing.
        try FileManager.default.createDirectory(at: h.stagingDir.appendingPathComponent("partial"), withIntermediateDirectories: true)
        try weights.prefix(9950).write(to: h.stagingDir.appendingPathComponent("partial/weights.bin"))
        _ = try await h.downloader(capacity: 100).run()
        #expect(h.transport.downloadCalls.map(\.offset) == [9950])

        #expect(HubModelDownloader.map(NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC)), cancelled: false) == .diskFull)
        #expect(HubModelDownloader.map(HubTransportError.write(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError), cancelled: false) == .diskFull)
        #expect(HubModelDownloader.map(URLError(.notConnectedToInternet), cancelled: false) != .diskFull)
    }

    @Test
    func `switching source or a changed remote file discards stale staged bytes`() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        try h.serve([("weights.bin", weights)])
        h.transport.interruption = { _, _ in (5000, URLError(.timedOut)) }
        await #expect(throws: HubDownloadError.self) { try await h.downloader(maxAttempts: 1).run() }
        #expect(HubModelDownloader.stagedBytes(stagingDir: h.stagingDir, source: .modelScope, repository: h.repository) == 5000)

        // Same repository from another source starts from zero.
        h.transport.interruption = nil
        let other = HuggingFaceHub(endpoint: URL(string: "https://hf.example.invalid")!)
        let tree = try JSONSerialization.data(withJSONObject: [["type": "file", "path": "weights.bin", "size": weights.count, "oid": HubFixture.gitBlobSHA1(weights)]])
        let otherList = try other.fileListRequest(repository: h.repository).url!.absoluteString
        let otherBody = try other.downloadURL(repository: h.repository, path: "weights.bin").absoluteString
        h.transport.metadata[otherList] = (200, tree)
        h.transport.bodies[otherBody] = weights
        let before = h.transport.downloadCalls.count
        let model = try await h.downloader(hub: other).run()
        #expect(h.transport.downloadCalls.dropFirst(before).map(\.offset) == [0])
        #expect(try Data(contentsOf: h.modelsDir.appendingPathComponent(model.id).appendingPathComponent("content/weights.bin")) == weights)
    }

    @Test
    func `staged files left by the previous downloader are verified and reused`() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        try h.serve([("config.json", config), ("weights.bin", weights)])
        // Old layout: complete files directly under content/, no download.json.
        let legacy = h.stagingDir.appendingPathComponent("content")
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        try config.write(to: legacy.appendingPathComponent("config.json"))
        try Data("corrupt".utf8).write(to: legacy.appendingPathComponent("weights.bin"))
        let model = try await h.downloader().run()
        // config.json passed verification and was reused; only the corrupt weights were fetched again.
        #expect(h.transport.downloadCalls.count == 1 && (h.transport.downloadCalls.first?.url.query ?? "").contains("FilePath=weights.bin"))
        #expect(try Data(contentsOf: h.modelsDir.appendingPathComponent(model.id).appendingPathComponent("content/weights.bin")) == weights)
    }
}

// MARK: - Compatibility

@Suite(.serialized)
struct ModelHubCompatibilityTests {
    @Test
    func `models installed by earlier versions and by the new downloader both load`() async throws {
        try await ModelTest.withIsolatedManager("ModelHubCompat", bootstrap: false, createDirs: true, gpu: true) { manager, _ in
            // An install from the previous Hugging Face downloader: plist manifest with only the original keys.
            let legacyID = "8F1C1D5E-1C4B-4B59-9C1A-6C1E1F3E0A11"
            let legacyDir = manager.localModelDir.appendingPathComponent(legacyID)
            try FileManager.default.createDirectory(at: legacyDir.appendingPathComponent("manifest"), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: legacyDir.appendingPathComponent("content"), withIntermediateDirectories: true)
            let plist: [String: Any] = ["id": legacyID, "model_identifier": "mlx-community/Legacy-4bit", "downloaded": Date(timeIntervalSince1970: 1_700_000_000), "size": 42]
            try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0).write(to: legacyDir.appendingPathComponent("manifest/info.plist"))
            try Data(repeating: 1, count: 42).write(to: legacyDir.appendingPathComponent("content/model.safetensors"))

            // A fresh install through the shared downloader into the same manager.
            let transport = FakeHubTransport()
            let hub = ModelScopeHub()
            let repository = "mlx-community/Fresh-4bit"
            let listURL = try hub.fileListRequest(repository: repository).url!.absoluteString
            let bodyURL = try hub.downloadURL(repository: repository, path: "config.json").absoluteString
            transport.metadata[listURL] = (200, HubFixture.modelScopeFiles([("config.json", config)]))
            transport.bodies[bodyURL] = config
            let downloader = manager.makeHubDownloader(source: .modelScope, repository: repository, transport: transport)
            #expect(downloader.stagingDir == manager.tempDirForDownloadLocalModel(model_identifier: repository) && downloader.modelsDir == manager.localModelDir)
            var configuration = downloader.configuration
            configuration.retryDelay = { _ in 0 }
            let fresh = try await manager.downloadHubModel(with: HubModelDownloader(hub: hub, repository: repository, transport: transport, stagingDir: downloader.stagingDir, modelsDir: manager.localModelDir, configuration: configuration))

            let scanned = manager.scanLocalModels()
            #expect(Set(scanned.map(\.id)) == [legacyID, fresh.id])
            let legacy = try #require(scanned.first { $0.id == legacyID })
            #expect(legacy.model_identifier == "mlx-community/Legacy-4bit" && legacy.size == 42 && legacy.context == .short_8k)
            #expect(FileManager.default.fileExists(atPath: legacyDir.appendingPathComponent("content/model.safetensors").path))
            #expect(manager.localModelExists(repoIdentifier: "mlx-community/legacy-4bit") && manager.localModelExists(repoIdentifier: repository))
            #expect(manager.modelContent(for: fresh) == manager.localModelDir.appendingPathComponent(fresh.id).appendingPathComponent("content"))
        }
    }
}

@Suite(.serialized, .globalAppState)
struct LegacyLocalServerModelTests {
    @Test
    func `cloud configs created by the removed Ollama and LM Studio entries keep working`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        // The removed menu entries created a blank cloud model the user then pointed at a local server.
        let ollama = CloudModel(deviceId: Storage.deviceId, model_identifier: "llama3.2", endpoint: "http://127.0.0.1:11434/v1/chat/completions")
        let lmStudio = CloudModel(deviceId: Storage.deviceId, model_identifier: "qwen2.5-7b-instruct", endpoint: "http://localhost:1234/v1/chat/completions")
        ModelManager.shared.insertCloudModel(ollama)
        ModelManager.shared.insertCloudModel(lmStudio)
        await ModelManager.shared.waitForPendingCloudModelWrites()
        defer {
            ModelManager.shared.removeCloudModel(identifier: ollama.id)
            ModelManager.shared.removeCloudModel(identifier: lmStudio.id)
        }

        for model in [ollama, lmStudio] {
            let stored = try #require(ModelManager.shared.cloudModel(identifier: model.id))
            #expect(stored.endpoint == model.endpoint && stored.model_identifier == model.model_identifier)
            #expect(!ModelManager.shared.isMissingSecret(forCloudModel: model.id))
            #expect(throws: Never.self) { try ModelManager.shared.ensureCloudModelSecretAvailable(for: model.id) }
            #expect(ModelManager.shared.cloudModels.value.contains { $0.id == model.id })
        }
        await MainActor.run {
            let editor = CloudModelEditorController(identifier: ollama.id)
            editor.loadViewIfNeeded()
            #expect(editor.navigationItem.rightBarButtonItems?.isEmpty == false)
        }
    }
}
