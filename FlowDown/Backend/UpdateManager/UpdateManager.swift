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
    struct Asset: Equatable, Decodable {
        let name: String
        let size: Int64
        /// `sha256:` and the checksum.
        let digest: String?
        let downloadURL: URL
        enum CodingKeys: String, CodingKey { case name, size, digest, downloadURL = "browser_download_url" }
    }

    let tagName: String
    let body: String?
    let htmlURL: String
    let draft: Bool
    let prerelease: Bool
    let assets: [Asset]
    enum CodingKeys: String, CodingKey { case tagName = "tag_name", body, htmlURL = "html_url", draft, prerelease, assets }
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
        /// The web page of the release.
        let pageURL: URL
        let asset: GitHubRelease.Asset?
    }

    func getRemoteVersion(releaseFeedClient: ReleaseFeedClient = GitHubReleaseFeedClient()) async throws -> [RemotePackage] {
        guard self == .fromGitHub else { return [] }
        let release = try await releaseFeedClient.latestGitHubRelease()
        guard release.body != nil, !release.draft, !release.prerelease, let url = URL(string: release.htmlURL) else { throw releaseParseError() }
        Logger.app.infoFile("latest release version: \(release.tagName), url: \(release.htmlURL)")
        return [.init(tag: release.tagName, pageURL: url, asset: release.assets.first { $0.name == "FlowDown-\(release.tagName).zip" })]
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
                Logger.app.errorFile("failed to check for updates: \(error.logCode)")
                throw error
            }
            await completionHandler {
                Task { @MainActor in
                    if let package {
                        if let folder = UpdateDownloader().downloadedFolder(for: package.tag) { return self.presentDownloaded(package, in: folder, on: controller) }
                        controller.presentConfirmation(title: "Update Available", message: "A new version \(package.tag) is available. Would you like to download it?", confirmTitle: "Download") {
                            self.download(package, on: controller)
                        }
                    } else {
                        Indicator.present(title: "No Update Available", preset: .done, referencingView: controller.view)
                    }
                }
            }
        }
    }

    @MainActor
    private func download(_ package: DistributionChannel.RemotePackage, on controller: UIViewController) {
        let bar = UIProgressView(progressViewStyle: .default), percent = UILabel()
        bar.widthAnchor.constraint(equalToConstant: 240).isActive = true
        percent.font = .monospacedDigitSystemFont(ofSize: UIFont.preferredFont(forTextStyle: .footnote).pointSize, weight: .regular)
        let indicator = UIStackView(arrangedSubviews: [bar, percent])
        indicator.axis = .vertical
        indicator.alignment = .center
        indicator.spacing = 8
        let show: @MainActor (Double) -> Void = { progress in
            bar.progress = Float(progress)
            percent.text = progress.formatted(.percent.precision(.fractionLength(0)))
        }
        Task { @MainActor in
            show(0)
            let result = await Indicator.cancellable(title: "Downloading FlowDown \(package.tag)", on: controller, indicator: indicator) { _ -> Result<URL, Error> in
                do { return try await .success(UpdateDownloader().download(package) { progress in DispatchQueue.main.async { show(progress) } }) }
                catch { return .failure(error) }
            }
            switch result {
            case let .success(folder): presentDownloaded(package, in: folder, on: controller)
            case .failure(is CancellationError): break
            case let .failure(error): present(error, for: package, on: controller)
            }
        }
    }

    @MainActor
    private func presentDownloaded(_ package: DistributionChannel.RemotePackage, in folder: URL, on controller: UIViewController) {
        (controller.topPresentableController ?? controller).presentConfirmation(
            title: "Update Downloaded",
            message: "To install FlowDown \(package.tag), drag FlowDown onto “Applications” in the folder that opens, and replace the old version. FlowDown quits when the folder opens.",
            cancelTitle: "Not Now", confirmTitle: "Show",
        ) {
            #if targetEnvironment(macCatalyst)
                (UIApplication.shared.delegate as? AppDelegate)?.requestApplicationExit {
                    UIApplication.shared.open(folder) { isOpen in
                        guard isOpen else { return self.present(UpdateDownloadError.notShown, for: package, on: controller) }
                        saveDraftsThenExit { terminateApplication() }
                    }
                }
            #endif
        }
    }

    @MainActor
    private func present(_ error: Error, for package: DistributionChannel.RemotePackage, on controller: UIViewController) {
        (controller.topPresentableController ?? controller).presentConfirmation(
            title: "Unable to Update", message: "\(error.localizedDescription)", cancelTitle: "OK", confirmTitle: "Open Release Page",
        ) { UIApplication.shared.open(package.pageURL) }
    }

    /// For the launch. Not when the app runs from somewhere else than Applications: that can be the downloaded copy itself.
    func removeOutdatedDownloads() {
        guard canCheckForUpdates, Bundle.main.bundlePath.hasPrefix("/Applications/") else { return }
        UpdateDownloader().removeDownloads { version in version.map { Version.compare($0, bundleVersion) <= 0 } ?? true }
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
