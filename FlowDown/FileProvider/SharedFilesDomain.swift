#if !targetEnvironment(macCatalyst)

    import FileProvider
    import Foundation
    import Storage
    import UIKit

    /// Registers the FlowDown location of the Files app and keeps Files up to date with the app's own changes.
    ///
    /// The location is the File Provider domain served by the `FlowDownFileProvider` extension. Its root is the
    /// shared folder from `SharedFiles`, which the app reads and writes directly.
    enum SharedFilesDomain {
        static var domain: NSFileProviderDomain {
            NSFileProviderDomain(
                identifier: NSFileProviderDomainIdentifier(rawValue: SharedFiles.domainIdentifier),
                displayName: SharedFiles.displayName(),
                pathRelativeToDocumentStorage: SharedFiles.domainPath,
            )
        }

        /// The shared folder, created when missing. Nil when the App Group container is unavailable.
        static var folderURL: URL? {
            guard let url = SharedFiles.folderURL() else { return nil }
            do { return try SharedFiles.prepareFolder(at: url) } catch {
                logger.errorFile("Cannot make the shared files folder: \(error)")
                return nil
            }
        }

        private static var backgroundObserver: NSObjectProtocol?

        /// Adds the domain, or updates its display name when it already exists, so it is safe on every launch.
        static func register() {
            guard folderURL != nil else {
                logger.errorFile("Shared files folder is unavailable, Files location not registered")
                return
            }
            NSFileProviderManager.add(domain) { error in
                if let error {
                    logger.errorFile("Failed to register Files location: \(error.localizedDescription)")
                    return
                }
                signalChanges()
            }
            if backgroundObserver == nil {
                backgroundObserver = NotificationCenter.default.addObserver(
                    forName: UIApplication.didEnterBackgroundNotification,
                    object: nil,
                    queue: .main,
                ) { _ in signalChanges() }
            }
        }

        /// The containers signaled whenever mapped FlowDown data changes so Files refreshes immediately
        /// whether browsing the domain root or inside one of the virtual mapped folders.
        static let mappedContainerIdentifiers: [NSFileProviderItemIdentifier] = [
            .rootContainer,
            .workingSet,
            NSFileProviderItemIdentifier(FileProviderBridgeContract.conversationsContainerIdentifier),
            NSFileProviderItemIdentifier(FileProviderBridgeContract.cloudModelsContainerIdentifier),
            NSFileProviderItemIdentifier(FileProviderBridgeContract.localModelsContainerIdentifier),
        ]

        /// Asks Files to look at the folder again, for example after FlowDown wrote files into it.
        static func signalChanges() {
            signalMappedChanges()
        }

        /// Signals `.rootContainer`, `.workingSet`, and the 3 virtual mapped folders (`__fd_conversations__`,
        /// `__fd_cloud_models__`, `__fd_local_models__`) so Files refreshes immediately regardless of which folder is open.
        static func signalMappedChanges() {
            guard let manager = NSFileProviderManager(for: domain) else { return }
            for identifier in mappedContainerIdentifiers {
                manager.signalEnumerator(for: identifier) { _ in }
            }
        }

        /// Asks Files to look again at each of `folders`, given as paths inside the shared folder ("" for the folder
        /// itself), once each, and at the working set, as the extension does after its own changes.
        static func signalChanges(inFolders folders: [String]) {
            guard let manager = NSFileProviderManager(for: domain) else { return }
            for identifier in itemIdentifiers(forFolders: folders) {
                manager.signalEnumerator(for: identifier) { _ in }
            }
            manager.signalEnumerator(for: .workingSet) { _ in }
        }

        /// The item identifiers of folders given as paths inside the shared folder, each once, in the order given.
        static func itemIdentifiers(forFolders folders: [String]) -> [NSFileProviderItemIdentifier] {
            var seen: Set<String> = []
            return folders.filter { seen.insert($0).inserted }.map { folder in
                SharedFilesIdentifiers.itemIdentifier(for: SharedFilesFolder.rootIdentifier + folder)
            }
        }
    }

#endif
