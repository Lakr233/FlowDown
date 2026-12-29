@testable import FlowDown
import Foundation
import os
import Testing
import ZIPFoundation

@Suite(.serialized)
struct UpdateManagerTests {
    @Test
    func `resolveCurrentChannel and canCheckForUpdates respect receipt presence and platform support`() {
        let receiptURL = URL(fileURLWithPath: "/tmp/flowdown-receipt")
        let bundle = BundleInfoStub(infoDictionary: [:], appStoreReceiptURL: receiptURL)
        #expect(UpdateManager.resolveCurrentChannel(supportsGitHubDistribution: true, bundleInfoProvider: bundle, receiptStateProvider: ReceiptStub([receiptURL.path])) == .fromApple)
        #expect(UpdateManager.resolveCurrentChannel(supportsGitHubDistribution: true, bundleInfoProvider: bundle, receiptStateProvider: ReceiptStub([])) == .fromGitHub)
        #expect(UpdateManager.resolveCurrentChannel(supportsGitHubDistribution: false, bundleInfoProvider: bundle, receiptStateProvider: ReceiptStub([])) == .fromApple)
        #expect(makeManager(channel: .fromGitHub).canCheckForUpdates && !makeManager(channel: .fromApple).canCheckForUpdates)
    }

    @Test
    func `newestPackage and updatePackage compare semantic versions and ignore older or equal releases`() throws {
        let newest = try makeManager(version: "1.0.0", build: "1").newestPackage(from: [package("1.0.0.9", "1"), package("1.10.0.1", "2"), package("1.2.0.5", "3")])
        #expect(newest?.tag == "1.10.0.1")

        let manager = makeManager(version: "1.2.0", build: "3")
        let newer = try package("1.2.0.4", "newer")
        #expect(try manager.updatePackage(from: package("1.2.0.2", "older")) == nil)
        #expect(try manager.updatePackage(from: package("1.2.0.3", "equal")) == nil)
        #expect(manager.updatePackage(from: newer) == newer)
    }

    @Test(arguments: [("6.0.7", "757", "6.0.7", false), ("6.0.7", "757", "6.0.8", true), ("6.0.7", "757", "6.1.0", true), ("6.0.6", "0", "6.0.7", true)])
    func `a tag without a build number is an update only for an earlier version`(version: String, build: String, tag: String, isUpdate: Bool) async throws {
        let manager = makeManager(version: version, build: build, releaseResult: .success(makeRelease(tag)))
        #expect(try await manager.fetchAvailableUpdate()?.tag == (isUpdate ? tag : nil))
    }

    @Test
    func `github release feed client parses payload and filtering rejects draft prerelease and missing body`() async throws {
        let payload = """
        {"tag_name":"2.0.0.1","body":"Release notes","html_url":"https://example.com/download","draft":false,"prerelease":false,"assets":[
        {"name":"Symbols.zip","size":1,"digest":null,"browser_download_url":"https://example.com/symbols"},
        {"name":"FlowDown-2.0.0.1.zip","size":7,"digest":"sha256:ab","browser_download_url":"https://example.com/zip"}]}
        """
        let url = try #require(URL(string: "https://example.com"))
        let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
        let client = try GitHubReleaseFeedClient(
            session: URLSessionStub(result: .success((Data(payload.utf8), response))),
            latestReleaseURL: #require(URL(string: "https://example.com/releases/latest")),
        )
        let packages = try await DistributionChannel.fromGitHub.getRemoteVersion(releaseFeedClient: client)
        let asset = try GitHubRelease.Asset(name: "FlowDown-2.0.0.1.zip", size: 7, digest: "sha256:ab", downloadURL: #require(URL(string: "https://example.com/zip")))
        #expect(try packages == [.init(tag: "2.0.0.1", pageURL: #require(URL(string: "https://example.com/download")), asset: asset)])

        let valid = try await DistributionChannel.fromGitHub.getRemoteVersion(
            releaseFeedClient: ReleaseFeedStub(result: .success(makeRelease("2.0.0.1", url: "https://example.com/download"))),
        )
        #expect(try valid == [package("2.0.0.1", "download")])

        let rejected = [
            makeRelease("2.0.0.2", body: "Draft build", url: "https://example.com/draft", draft: true),
            makeRelease("2.0.0.3", body: "Prerelease build", url: "https://example.com/prerelease", prerelease: true),
            makeRelease("2.0.0.4", body: nil, url: "https://example.com/missing-body"),
        ]
        for release in rejected {
            await expectUpdateManagerError {
                _ = try await DistributionChannel.fromGitHub.getRemoteVersion(releaseFeedClient: ReleaseFeedStub(result: .success(release)))
            }
        }
    }

    @Test
    func `fetchAvailableUpdate propagates failures and returns only newer releases`() async throws {
        do {
            let pkg = try await makeManager(releaseResult: .failure(URLError(.notConnectedToInternet))).fetchAvailableUpdate()
            Issue.record("Expected failure, got \(String(describing: pkg)).")
        } catch {
            #expect((error as? URLError)?.code == .notConnectedToInternet)
        }

        await expectUpdateManagerError {
            _ = try await makeManager(releaseResult: .success(makeRelease("9.0.0.1", body: nil, url: "https://example.com/missing-body"))).fetchAvailableUpdate()
        }
        let newer = try await makeManager(releaseResult: .success(makeRelease("1.2.0.4", url: "https://example.com/newer"))).fetchAvailableUpdate()
        #expect(newer?.tag == "1.2.0.4")
        let current = try await makeManager(releaseResult: .success(makeRelease("1.2.0.3", url: "https://example.com/current"))).fetchAvailableUpdate()
        #expect(current == nil)
    }

    @Test
    func `a download becomes a folder with the whole app and a link to Applications, in place of earlier ones`() async throws {
        let release = try Release()
        defer { release.remove() }
        let fm = FileManager.default, progress = OSAllocatedUnfairLock(initialState: [Double]())
        let earlier = try await release.downloadEarlier("8.0.0")
        #expect(release.downloader.downloadedFolder(for: "9.0.0") == nil && release.downloader.downloadedFolder(for: "8.0.0") == earlier)

        let folder = try await release.downloader.download(release.package()) { value in progress.withLock { $0.append(value) } }
        #expect(release.downloads == [folder.lastPathComponent] && folder.lastPathComponent.contains("9.0.0"))
        #expect(try fm.contentsOfDirectory(atPath: folder.path).sorted() == ["Applications", "FlowDown.app"])
        #expect(try fm.destinationOfSymbolicLink(atPath: folder.appendingPathComponent("Applications").path) == "/Applications")
        let contents = folder.appendingPathComponent("FlowDown.app/Contents")
        #expect(try fm.destinationOfSymbolicLink(atPath: contents.appendingPathComponent("Versions/Current").path) == "A")
        #expect(try fm.attributesOfItem(atPath: contents.appendingPathComponent("FlowDown").path)[.posixPermissions] as? Int == 0o755)
        #expect(progress.withLock { $0 == $0.sorted() && $0.last == 1 })

        // The next check finds it, unless something of it is missing, like after a person moved the app out.
        #expect(release.downloader.downloadedFolder(for: "9.0.0") == folder && release.downloader.downloadedFolder(for: "9.0.1") == nil)
        try fm.removeItem(at: folder.appendingPathComponent("FlowDown.app"))
        #expect(release.downloader.downloadedFolder(for: "9.0.0") == nil)
    }

    enum Problem: CaseIterable {
        case noFile, noDigest, otherDigest, otherSize, notZIP, otherApp, otherVersion, blocked, noSpace, diskFull, offline
    }

    @Test(arguments: Problem.allCases)
    func `nothing stays on disk after a download that failed`(problem: Problem) async throws {
        var release = try Release(identifier: problem == .otherApp ? "test.other" : "test.flowdown", version: problem == .otherVersion ? "9.0.1" : nil)
        defer { release.remove() }
        var package = release.package(), expected = UpdateDownloadError.notVerified
        switch problem {
        case .noFile:
            package = .init(tag: package.tag, pageURL: package.pageURL, asset: nil)
            expected = .noFile
        case .noDigest: package = release.package(digest: .some(nil))
        case .otherDigest: package = release.package(digest: "sha256:" + String(repeating: "0", count: 64))
        case .otherSize: package = release.package(size: release.zip.count + 1)
        case .notZIP: package = release.serve(Data("not a ZIP".utf8))
        case .otherApp, .otherVersion: break
        case .blocked:
            release.downloader.isBlocked = { $0.lastPathComponent == "FlowDown" }
            expected = .blocked
        case .noSpace:
            release.downloader.availableCapacity = { _ in 1 }
            expected = .diskFull
        case .diskFull:
            release.transport.interruption = { _, _ in (bytes: 100, error: HubTransportError.write(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))) }
            expected = .diskFull
        case .offline:
            release.transport.interruption = { _, _ in (bytes: 100, error: URLError(.notConnectedToInternet)) }
            expected = .failed
        }
        let downloader = release.downloader, failing = package
        await #expect(throws: expected) { _ = try await downloader.download(failing) { _ in } }
        #expect(release.downloads.isEmpty)
    }

    @Test
    func `a download never looks finished while it runs, and leaves nothing when it is cancelled`() async throws {
        let release = try Release()
        defer { release.remove() }
        let (started, opener) = AsyncStream.makeStream(of: Void.self)
        release.transport.onFirstChunk = {
            opener.finish()
            while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
        }
        let downloader = release.downloader, package = release.package()
        let task = Task { try await downloader.download(package) { _ in } }
        for await _ in started {}
        #expect(release.downloads.count == 1 && downloader.downloadedFolder(for: "9.0.0") == nil)
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(release.downloads.isEmpty)
    }

    @Test
    func `a download of the running version stays, since the app may run from it`() async throws {
        let release = try Release()
        defer { release.remove() }
        let running = try await release.downloadEarlier("1.2.0")
        try FileManager.default.createDirectory(at: release.downloader.directory.appendingPathComponent("interrupted/Unpacked"), withIntermediateDirectories: true)
        let folder = try await release.downloader.download(release.package()) { _ in }
        #expect(Set(release.downloads) == [running.lastPathComponent, folder.lastPathComponent])
    }
}

/// A release with a small app in its ZIP, and a folder to download it to.
private struct Release {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("update-\(UUID().uuidString)", isDirectory: true)
    let transport = FakeHubTransport()
    let tag: String, zip: Data
    var downloader: UpdateDownloader
    var downloads: [String] { (try? FileManager.default.contentsOfDirectory(atPath: downloader.directory.path)) ?? [] }

    /// `version`: of the app in the ZIP, when it is not the one of the release.
    init(_ tag: String = "9.0.0", identifier: String = "test.flowdown", version: String? = nil) throws {
        self.tag = tag
        let fm = FileManager.default, app = root.appendingPathComponent("FlowDown.app"), zipURL = root.appendingPathComponent("app.zip")
        try fm.createDirectory(at: app.appendingPathComponent("Contents/Versions/A"), withIntermediateDirectories: true)
        try NSDictionary(dictionary: ["CFBundleIdentifier": identifier, "CFBundleShortVersionString": version ?? tag]).write(to: app.appendingPathComponent("Contents/Info.plist"))
        try fm.createSymbolicLink(atPath: app.appendingPathComponent("Contents/Versions/Current").path, withDestinationPath: "A")
        let executable = app.appendingPathComponent("Contents/FlowDown")
        try Data("run".utf8).write(to: executable)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        try fm.zipItem(at: app, to: zipURL, compressionMethod: .deflate)
        zip = try Data(contentsOf: zipURL)
        downloader = UpdateDownloader(
            directory: root.appendingPathComponent("Updates", isDirectory: true), transport: transport,
            bundleIdentifier: "test.flowdown", runningVersion: "1.2.0", availableCapacity: { _ in Int64.max },
        )
        serve(zip)
    }

    @discardableResult
    func serve(_ body: Data) -> DistributionChannel.RemotePackage {
        transport.bodies["https://example.com/zip"] = body
        return package(size: body.count, digest: "sha256:" + HubFixture.sha256(body))
    }

    func package(size: Int? = nil, digest: String?? = nil) -> DistributionChannel.RemotePackage {
        let asset = GitHubRelease.Asset(name: "FlowDown-\(tag).zip", size: Int64(size ?? zip.count), digest: digest ?? "sha256:" + HubFixture.sha256(zip), downloadURL: URL(string: "https://example.com/zip")!)
        return .init(tag: tag, pageURL: URL(string: "https://example.com/page")!, asset: asset)
    }

    /// Another version, to the same place.
    func downloadEarlier(_ tag: String) async throws -> URL {
        var earlier = try Release(tag)
        defer { earlier.remove() }
        earlier.downloader.directory = downloader.directory
        return try await earlier.downloader.download(earlier.package()) { _ in }
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

private extension UpdateManagerTests {
    func package(_ tag: String, _ path: String) throws -> DistributionChannel.RemotePackage {
        try .init(tag: tag, pageURL: #require(URL(string: "https://example.com/\(path)")), asset: nil)
    }

    func makeRelease(_ tag: String, body: String? = "Release notes", url: String = "https://example.com/unused", draft: Bool = false, prerelease: Bool = false) -> GitHubRelease {
        GitHubRelease(tagName: tag, body: body, htmlURL: url, draft: draft, prerelease: prerelease, assets: [])
    }

    func makeManager(channel: DistributionChannel = .fromGitHub, version: String = "1.2.0", build: String = "3", releaseResult: Result<GitHubRelease, Error>? = nil) -> UpdateManager {
        UpdateManager(
            currentChannel: channel,
            bundleInfoProvider: BundleInfoStub(infoDictionary: ["CFBundleShortVersionString": version, "CFBundleVersion": build], appStoreReceiptURL: nil),
            receiptStateProvider: ReceiptStub([]),
            releaseFeedClient: ReleaseFeedStub(result: releaseResult ?? .success(makeRelease("0.0.0.0", body: "Unused"))),
        )
    }

    func expectUpdateManagerError(_ work: () async throws -> Void) async {
        do {
            try await work()
            Issue.record("Expected UpdateManagerError.")
        } catch {
            let nsError = error as NSError
            #expect(nsError.domain == "UpdateManagerError" && nsError.code == 1)
        }
    }

    struct BundleInfoStub: BundleInfoProviding {
        let infoDictionary: [String: Any]?
        let appStoreReceiptURL: URL?
    }

    struct ReceiptStub: ReceiptStateProviding {
        let existingPaths: Set<String>
        init(_ paths: [String]) { existingPaths = Set(paths) }
        func fileExists(atPath path: String) -> Bool { existingPaths.contains(path) }
    }

    struct URLSessionStub: URLSessioning {
        let result: Result<(Data, URLResponse), Error>
        func data(from _: URL) async throws -> (Data, URLResponse) { try result.get() }
    }

    struct ReleaseFeedStub: ReleaseFeedClient {
        let result: Result<GitHubRelease, Error>
        func latestGitHubRelease() async throws -> GitHubRelease { try result.get() }
    }
}
