@testable import FlowDown
import Foundation
import Testing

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

    @Test
    func `github release feed client parses payload and filtering rejects draft prerelease and missing body`() async throws {
        let payload = #"{"tag_name":"2.0.0.1","body":"Release notes","html_url":"https://example.com/download","draft":false,"prerelease":false}"#
        let url = try #require(URL(string: "https://example.com"))
        let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
        let client = try GitHubReleaseFeedClient(
            session: URLSessionStub(result: .success((Data(payload.utf8), response))),
            latestReleaseURL: #require(URL(string: "https://example.com/releases/latest")),
        )
        let latest = try await client.latestGitHubRelease()
        #expect(latest == makeRelease("2.0.0.1", url: "https://example.com/download"))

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
}

private extension UpdateManagerTests {
    func package(_ tag: String, _ path: String) throws -> DistributionChannel.RemotePackage {
        try .init(tag: tag, downloadURL: #require(URL(string: "https://example.com/\(path)")))
    }

    func makeRelease(_ tag: String, body: String? = "Release notes", url: String = "https://example.com/unused", draft: Bool = false, prerelease: Bool = false) -> GitHubRelease {
        GitHubRelease(tagName: tag, body: body, htmlURL: url, draft: draft, prerelease: prerelease)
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
