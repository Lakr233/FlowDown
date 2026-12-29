import Foundation
import ZIPFoundation

enum UpdateDownloadError: LocalizedError, Equatable {
    case noFile, notVerified, blocked, diskFull, failed, notShown

    var errorDescription: String? {
        switch self {
        case .noFile: String(localized: "This release has no download for the Mac.")
        case .notVerified: String(localized: "The download could not be verified, so it was not kept.")
        case .blocked: String(localized: "macOS would not open this download, so it was not kept. Download it from the release page instead.")
        case .diskFull: String(localized: "Not enough storage space to finish the download. Free up some space and try again.")
        case .failed: String(localized: "The new version could not be downloaded. Check your internet connection and try again.")
        case .notShown: String(localized: "The folder with the new version could not be opened in Finder.")
        }
    }
}

/// Downloads a new version from GitHub, checks it, and unpacks it into a folder beside a link to Applications, as in a disk
/// image. What the person sees of it is in `UpdateManager`.
struct UpdateDownloader {
    /// In Caches: all of it can be downloaded again, and it stays out of backups.
    var directory = URL.cachesDirectory.appendingPathComponent("Updates", isDirectory: true)
    var transport: any HubTransport = URLSessionHubTransport.shared
    var bundleIdentifier = Bundle.main.bundleIdentifier
    var runningVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
    var availableCapacity: (URL) -> Int64? = HubModelDownloader.systemAvailableCapacity
    var isBlocked: (URL) -> Bool = Self.isBlockedByMacOS

    /// The folder with this version, when it was downloaded before and is still whole.
    func downloadedFolder(for tag: String) -> URL? {
        let folder = folder(for: tag)
        return version(in: folder) == tag && (try? FileManager.default.destinationOfSymbolicLink(atPath: link(in: folder))) != nil ? folder : nil
    }

    /// Replaces what was downloaded before. The folder gets its name only when everything in it is there and checked, and
    /// nothing stays after an error or `CancellationError`. `onProgress`: from 0 to 1, on any thread.
    func download(_ package: DistributionChannel.RemotePackage, onProgress: @escaping (Double) -> Void) async throws -> URL {
        guard let asset = package.asset else { throw UpdateDownloadError.noFile }
        guard asset.size > 0, let digest = asset.digest, digest.hasPrefix("sha256:") else { throw UpdateDownloadError.notVerified }
        let fm = FileManager.default
        // The running app may have been started from the folder it came in.
        removeDownloads { $0 != runningVersion }
        // A name of its own: a cancelled download may still be unpacking when the next one begins.
        let unfinished = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: unfinished) }
        do {
            // The unpacked app takes about three and a half times as much as the ZIP, which is there at the same time.
            if let available = availableCapacity(directory), available < asset.size * 5 { throw UpdateDownloadError.diskFull }
            let zip = unfinished.appendingPathComponent(asset.name)
            try await transport.download(URLRequest(url: asset.downloadURL), to: zip, resumingFrom: 0) {
                onProgress(min(1, Double($0) / Double(asset.size)))
            }
            guard try fm.attributesOfItem(atPath: zip.path)[.size] as? Int64 == asset.size,
                  try HubModelDownloader.checksumMatches(.sha256(String(digest.dropFirst("sha256:".count))), fileURL: zip, size: asset.size)
            else { throw UpdateDownloadError.notVerified }
            let unpacked = unfinished.appendingPathComponent("Unpacked", isDirectory: true)
            do { try fm.unzipItem(at: zip, to: unpacked) } catch { throw UpdateDownloadError.notVerified }
            guard version(in: unpacked) == package.tag else { throw UpdateDownloadError.notVerified }
            guard !isBlocked(unpacked.appendingPathComponent("FlowDown.app/Contents/MacOS/FlowDown")) else { throw UpdateDownloadError.blocked }
            try fm.createSymbolicLink(atPath: link(in: unpacked), withDestinationPath: "/Applications")
            try Task.checkCancellation()
            let folder = folder(for: package.tag)
            try fm.moveItem(at: unpacked, to: folder)
            return folder
        } catch {
            if Task.isCancelled { throw CancellationError() }
            Logger.app.errorFile("failed to download \(package.tag): \(error.logCode)")
            throw error as? UpdateDownloadError ?? (HubModelDownloader.map(error, cancelled: false) == .diskFull ? .diskFull : .failed)
        }
    }

    /// `isOld` gets the version in a folder, or nil for what an interrupted download left.
    func removeDownloads(where isOld: (String?) -> Bool) {
        for folder in (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [] where isOld(version(in: folder)) {
            try? FileManager.default.removeItem(at: folder)
        }
    }

    /// Finder shows this name as the title of the window.
    private func folder(for tag: String) -> URL { directory.appendingPathComponent(String(localized: "FlowDown \(tag)"), isDirectory: true) }
    private func link(in folder: URL) -> String { folder.appendingPathComponent("Applications").path }

    /// macOS never starts an app with this bit in its quarantine mark, whatever the person answers. Everything a sandboxed app
    /// writes gets it, unless that app has the right to Downloads, which `codesign-linux.py` adds.
    private static func isBlockedByMacOS(_ executable: URL) -> Bool {
        var mark = [UInt8](repeating: 0, count: 255)
        let count = max(0, getxattr(executable.path, "com.apple.quarantine", &mark, mark.count, 0, 0))
        let flags = String(decoding: mark.prefix(count), as: UTF8.self).split(separator: ";").first.flatMap { Int($0, radix: 16) } ?? 0
        return flags & 0x4 != 0
    }

    /// Of the FlowDown in it. Not with `Bundle`, which remembers what it once read at a path.
    private func version(in folder: URL) -> String? {
        guard let info = NSDictionary(contentsOf: folder.appendingPathComponent("FlowDown.app/Contents/Info.plist")),
              info["CFBundleIdentifier"] as? String == bundleIdentifier else { return nil }
        return info["CFBundleShortVersionString"] as? String
    }
}
