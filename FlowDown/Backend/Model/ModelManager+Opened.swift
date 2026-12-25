import Foundation
import Storage

/// Packages opened in Files or Finder, or sent by AirDrop.
extension ModelManager {
    /// Where iOS puts a copy of what comes by AirDrop or from another app. Nobody sees this folder.
    static var openedInbox: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Inbox")
    }

    /// Where such a copy goes when it is not installed: the FlowDown location in Files. It can be opened again there, or
    /// deleted. A Mac opens every file where it is.
    static var visibleFolder: URL? {
        #if targetEnvironment(macCatalyst)
            nil
        #else
            SharedFilesDomain.folderURL
        #endif
    }

    /// Once cancelled, the package stays where it is.
    func importOpenedPackage(
        at url: URL, inbox: URL = openedInbox, visibleFolder: URL? = visibleFolder, canceller: CoordinationCanceller = CoordinationCanceller(),
    ) -> Result<LocalModel, Error> {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        let result = unpackAndImport(modelAt: url, keepsInstalled: true, canceller: canceller)
        // A file anywhere else is the person's own, opened where it is.
        guard Self.path(url.deletingLastPathComponent()) == Self.path(inbox) else { return result }
        if case let .failure(error) = result {
            let isHere = (error as? LocalModelInstalledError).map { LocalModelFolders.haveSameFiles(url, $0.folder) } ?? false
            guard !canceller.isCancelled else { return .failure(CancellationError()) }
            if !isHere {
                // It may be the only copy on this device.
                guard let visibleFolder, let name = Self.makeVisible(url, in: visibleFolder) else { return result }
                return .failure(LocalModelKeptError(reason: error, fileName: name))
            }
        }
        try? FileManager.default.removeItem(at: url)
        return result
    }

    /// The packages an earlier launch left in the inbox, because it was closed during the import or could not start.
    /// `opening` are the files this launch was started with.
    static func leftoverPackages(in inbox: URL = openedInbox, opening: [URL]) -> [URL] {
        let opening = Set(opening.map(path))
        return ((try? FileManager.default.contentsOfDirectory(atPath: inbox.path)) ?? []).sorted()
            .filter(LocalModel.isPackageName)
            .map { inbox.appendingPathComponent($0) }
            .filter { !opening.contains(path($0)) }
    }

    /// Moves a package from the inbox into `folder`, and returns its name there. It stays when that is not possible.
    static func makeVisible(_ package: URL, in folder: URL) -> String? {
        let target = PublicFolder.uniqueURL(for: package.lastPathComponent, in: folder) { FileManager.default.fileExists(atPath: $0.path) }
        do { try DataAreaFiles.move(package, to: target) } catch {
            Logger.model.errorFile("an opened package stays in the inbox: \(error.logCode)")
            return nil
        }
        #if !targetEnvironment(macCatalyst)
            SharedFilesDomain.signalChanges(inFolders: [""])
        #endif
        return target.lastPathComponent
    }

    private static func path(_ url: URL) -> String { url.resolvingSymlinksInPath().path }
}

/// An opened package that was not installed and is in Files now.
struct LocalModelKeptError: LocalizedError {
    let reason: Error
    let fileName: String

    static func text(fileName: String) -> String {
        String(localized: "\(fileName) was not installed. It has been moved to FlowDown in the Files app, where you can open it again or delete it.")
    }

    var errorDescription: String? { "\(reason.localizedDescription)\n\(Self.text(fileName: fileName))" }
}

struct LocalModelInstalledError: LocalizedError {
    let modelName: String
    let folder: URL
    var errorDescription: String? { String(localized: "\(modelName) is already installed. The existing model was not changed.") }
}
