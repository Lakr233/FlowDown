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
                logger.errorFile("Cannot make the shared files folder: \(error.logCode)")
                return nil
            }
        }

        private static var appObservers: [NSObjectProtocol] = []

        /// Adds the domain, or updates its display name when it already exists, so it is safe on every launch.
        static func register() {
            guard folderURL != nil else {
                logger.errorFile("Shared files folder is unavailable, Files location not registered")
                return
            }
            NSFileProviderManager.add(domain) { error in
                if let error {
                    logger.errorFile("Failed to register Files location: \(error.logCode)")
                    return
                }
                signalChanges()
            }
            if appObservers.isEmpty {
                appObservers = [
                    NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
                        FilesSignals.shared.didEnterBackground()
                    },
                    NotificationCenter.default.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { _ in
                        FilesSignals.shared.willEnterForeground()
                    },
                ]
            }
        }

        /// The containers signaled when all of the mapped FlowDown data may have changed, so Files refreshes immediately
        /// whether browsing the domain root or inside one of the virtual mapped folders.
        static let mappedContainerIdentifiers: [NSFileProviderItemIdentifier] = [
            .rootContainer,
            .workingSet,
            NSFileProviderItemIdentifier(FileProviderBridgeContract.conversationsContainerIdentifier),
            NSFileProviderItemIdentifier(FileProviderBridgeContract.cloudModelsContainerIdentifier),
            NSFileProviderItemIdentifier(FileProviderBridgeContract.subscriptionModelsContainerIdentifier),
            NSFileProviderItemIdentifier(FileProviderBridgeContract.localModelsContainerIdentifier),
        ]

        /// Asks Files to look at everything again, now: another data area, an erase, or what the person changed in Files.
        static func signalChanges() {
            FilesSignals.shared.sendNow(mappedContainerIdentifiers)
        }

        /// Asks Files to look again soon at the folders these conversations are in, given as paths of their packages, at
        /// the folders around those, and at what is in the conversations.
        static func signalChanges(inConversations paths: some Collection<String>) {
            FilesSignals.shared.changed(conversationContainers(of: paths).union(conversationContents(of: paths)))
        }

        /// The folders that show what is in these conversations. None for many at once, as while the copy is made: Files has at
        /// most a few of them open, and lists one anew when it is opened.
        static func conversationContents(of paths: some Collection<String>) -> Set<NSFileProviderItemIdentifier> {
            guard paths.count <= 50 else { return [] }
            return Set(paths.map { NSFileProviderItemIdentifier(FileProviderBridgeContract.conversationContentsPrefix + $0) })
        }

        static func signalCloudModelChanges() {
            FilesSignals.shared.changed([NSFileProviderItemIdentifier(FileProviderBridgeContract.cloudModelsContainerIdentifier)])
        }

        static func signalSubscriptionModelChanges() {
            FilesSignals.shared.changed([NSFileProviderItemIdentifier(FileProviderBridgeContract.subscriptionModelsContainerIdentifier)])
        }

        static func signalLocalModelChanges() {
            FilesSignals.shared.changed([NSFileProviderItemIdentifier(FileProviderBridgeContract.localModelsContainerIdentifier)])
        }

        static func conversationContainers(of paths: some Sequence<String>) -> Set<NSFileProviderItemIdentifier> {
            var folders: Set<String> = []
            for path in paths {
                var folder = (path as NSString).deletingLastPathComponent
                while !folder.isEmpty, folders.insert(folder).inserted { folder = (folder as NSString).deletingLastPathComponent }
            }
            return Set(folders.map { NSFileProviderItemIdentifier(FileProviderBridgeContract.conversationFolderPrefix + $0) })
                .union([NSFileProviderItemIdentifier(FileProviderBridgeContract.conversationsContainerIdentifier)])
        }

        /// Asks Files to look again at each of `folders`, given as paths inside the shared folder ("" for the folder
        /// itself), once each, and at the working set soon.
        static func signalChanges(inFolders folders: [String]) {
            guard let manager = NSFileProviderManager(for: domain) else { return }
            for identifier in itemIdentifiers(forFolders: folders) {
                manager.signalEnumerator(for: identifier) { _ in }
            }
            FilesSignals.shared.changed([])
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
