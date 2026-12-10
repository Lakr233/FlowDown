import DpkgVersion
import Foundation
import UIKit

protocol URLSessioning { func data(from url: URL) async throws -> (Data, URLResponse) }
extension URLSession: URLSessioning {}

protocol BundleInfoProviding {
    var infoDictionary: [String: Any]? { get }
    var appStoreReceiptURL: URL? { get }
}
extension Bundle: BundleInfoProviding {}

protocol ReceiptStateProviding { func fileExists(atPath path: String) -> Bool }
extension FileManager: ReceiptStateProviding {}

protocol ReleaseFeedClient { func latestGitHubRelease() async throws -> GitHubRelease }

private func releaseParseError() -> NSError {
    .localized(String(localized: "Failed to parse release information."), domain: "UpdateManagerError", code: 1)
}

struct GitHubRelease: Equatable, Decodable {
    let tagName: String
    let body: String?
    let htmlURL: String
    let draft: Bool
    let prerelease: Bool
    enum CodingKeys: String, CodingKey { case tagName = "tag_name", body, htmlURL = "html_url", draft, prerelease }
}

struct GitHubReleaseFeedClient: ReleaseFeedClient {
    let session: URLSessioning
    let latestReleaseURL: URL

    init(session: URLSessioning = URLSession.shared, latestReleaseURL: URL = URL(string: "https://api.github.com/repos/Lakr233/FlowDown/releases/latest")!) {
        self.session = session
        self.latestReleaseURL = latestReleaseURL
    }

    func latestGitHubRelease() async throws -> GitHubRelease {
        let (data, _) = try await session.data(from: latestReleaseURL)
        guard let release = try? JSONDecoder().decode(GitHubRelease.self, from: data) else { throw releaseParseError() }
        return release
    }
}

enum DistributionChannel: String, Equatable, Hashable {
    case fromApple, fromGitHub

    struct RemotePackage: Equatable {
        let tag: String
        let downloadURL: URL
    }

    func getRemoteVersion(releaseFeedClient: ReleaseFeedClient = GitHubReleaseFeedClient()) async throws -> [RemotePackage] {
        guard self == .fromGitHub else { return [] }
        let release = try await releaseFeedClient.latestGitHubRelease()
        guard release.body != nil, !release.draft, !release.prerelease, let url = URL(string: release.htmlURL) else { throw releaseParseError() }
        Logger.app.infoFile("latest release version: \(release.tagName), url: \(release.htmlURL)")
        return [.init(tag: release.tagName, downloadURL: url)]
    }
}

class UpdateManager: NSObject {
    static let shared = UpdateManager()
    let currentChannel: DistributionChannel
    private weak var anchorView: UIView?
    private let bundleInfoProvider: BundleInfoProviding
    private let receiptStateProvider: ReceiptStateProviding
    private let releaseFeedClient: ReleaseFeedClient

    var canCheckForUpdates: Bool { currentChannel == .fromGitHub }
    var bundleVersion: String {
        "\(bundleInfoProvider.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0").\(bundleInfoProvider.infoDictionary?["CFBundleVersion"] as? String ?? "0")"
    }

    override private convenience init() {
        self.init(bundleInfoProvider: Bundle.main, receiptStateProvider: FileManager.default, releaseFeedClient: GitHubReleaseFeedClient())
    }

    init(currentChannel: DistributionChannel? = nil, bundleInfoProvider: BundleInfoProviding, receiptStateProvider: ReceiptStateProviding, releaseFeedClient: ReleaseFeedClient) {
        self.bundleInfoProvider = bundleInfoProvider
        self.receiptStateProvider = receiptStateProvider
        self.releaseFeedClient = releaseFeedClient
        #if targetEnvironment(macCatalyst)
            let supportsGitHub = true
        #else
            let supportsGitHub = false
        #endif
        self.currentChannel = currentChannel ?? Self.resolveCurrentChannel(supportsGitHubDistribution: supportsGitHub, bundleInfoProvider: bundleInfoProvider, receiptStateProvider: receiptStateProvider)
        Logger.app.infoFile("UpdateManager initialized with channel: \(self.currentChannel)")
        super.init()
    }

    static func resolveCurrentChannel(supportsGitHubDistribution: Bool, bundleInfoProvider: BundleInfoProviding, receiptStateProvider: ReceiptStateProviding) -> DistributionChannel {
        guard supportsGitHubDistribution else { return .fromApple }
        if let receiptURL = bundleInfoProvider.appStoreReceiptURL, receiptStateProvider.fileExists(atPath: receiptURL.path) { return .fromApple }
        return .fromGitHub
    }

    func anchor(_ view: UIView) { anchorView = view }

    func performUpdateCheckFromUI() {
        guard let controller = anchorView?.parentViewController else { return Logger.app.errorFile("no anchor view set for UpdateManager.") }
        Logger.app.infoFile("checking for updates from \(bundleVersion)...")
        guard canCheckForUpdates else { return Logger.app.errorFile("Update check is not supported for the current distribution channel.") }
        Indicator.progress(title: "Checking for Updates", controller: controller) { completionHandler in
            let package: DistributionChannel.RemotePackage?
            do { package = try await self.fetchAvailableUpdate() } catch {
                Logger.app.errorFile("failed to check for updates: \(error.localizedDescription)")
                throw error
            }
            await completionHandler {
                Task { @MainActor in
                    if let package {
                        controller.presentConfirmation(title: "Update Available", message: "A new version \(package.tag) is available. Would you like to download it?", confirmTitle: "Download") {
                            UIApplication.shared.open(package.downloadURL, options: [:])
                        }
                    } else {
                        Indicator.present(title: "No Update Available", preset: .done, referencingView: controller.view)
                    }
                }
            }
        }
    }

    func fetchAvailableUpdate() async throws -> DistributionChannel.RemotePackage? {
        let packages = try await currentChannel.getRemoteVersion(releaseFeedClient: releaseFeedClient)
        let package = updatePackage(from: newestPackage(from: packages))
        Logger.app.infoFile("remote packages: \(packages)")
        return package
    }

    func updatePackage(from remotePackage: DistributionChannel.RemotePackage?) -> DistributionChannel.RemotePackage? {
        guard let remotePackage else { return nil }
        let compare = Version.compare(remotePackage.tag, bundleVersion)
        Logger.app.infoFile("comparing \(remotePackage.tag) and \(bundleVersion) result \(compare)")
        return compare > 0 ? remotePackage : nil
    }

    func newestPackage(from list: [DistributionChannel.RemotePackage]) -> DistributionChannel.RemotePackage? {
        list.max { Version.compare($0.tag, $1.tag) < 0 }
    }
}
