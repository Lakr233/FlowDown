#if !targetEnvironment(macCatalyst)

    import FileProvider
    #if FLOWDOWN_UNIT_TESTS
        @preconcurrency @testable import FlowDown
    #endif
    import Foundation
    import UniformTypeIdentifiers

    /// A local file, folder, or virtual root as Files sees it.
    ///
    /// Local items and folders deliberately do NOT implement `isDownloaded`, `isMostRecentVersionDownloaded`,
    /// `isDownloading`, or `isUploaded`. Files treats an item without those optional Objective-C selectors as fully
    /// local; implementing them (even returning `true`) makes Files show a bogus cloud download badge on folders and
    /// local-only items.
    ///
    /// Ubiquitous iCloud file/package items use the `UbiquitousFileProviderItem` subclass below, which DOES implement
    /// those selectors accurately.
    class FileProviderItem: NSObject, NSFileProviderItemProtocol {
        let mappedEntry: MappedFileProviderEntry
        private let rootName: String

        init(mappedEntry: MappedFileProviderEntry, rootName: String) {
            self.mappedEntry = mappedEntry
            self.rootName = rootName
        }

        convenience init(entry: SharedFilesEntry, rootName: String) {
            self.init(mappedEntry: MappedFileProviderEntry(sharedEntry: entry), rootName: rootName)
        }

        /// Returns a `UbiquitousFileProviderItem` when the entry carries an iCloud download state (`isDownloaded != nil`),
        /// or a plain `FileProviderItem` (no cloud selectors) for local items and folders.
        static func make(entry: MappedFileProviderEntry, rootName: String) -> FileProviderItem {
            if let sentence = entry.unsavedReason {
                return UnsavedFileProviderItem(mappedEntry: entry, rootName: rootName, sentence: sentence)
            }
            if let downloaded = entry.isDownloaded {
                return UbiquitousFileProviderItem(
                    mappedEntry: entry,
                    rootName: rootName,
                    downloaded: downloaded,
                    downloading: entry.isDownloading ?? false,
                )
            }
            return FileProviderItem(mappedEntry: entry, rootName: rootName)
        }

        var itemIdentifier: NSFileProviderItemIdentifier { mappedEntry.itemIdentifier }
        var parentItemIdentifier: NSFileProviderItemIdentifier { mappedEntry.parentItemIdentifier }
        var filename: String { mappedEntry.isRoot ? rootName : mappedEntry.name }

        var contentType: UTType {
            if mappedEntry.typeIdentifier == MappedFileProviderContract.conversationUTTypeIdentifier {
                return UTType(MappedFileProviderContract.conversationUTTypeIdentifier) ?? .package
            }
            if mappedEntry.typeIdentifier == MappedFileProviderContract.cloudModelUTTypeIdentifier {
                return UTType(MappedFileProviderContract.cloudModelUTTypeIdentifier) ?? .data
            }
            if mappedEntry.typeIdentifier == MappedFileProviderContract.subscriptionModelUTTypeIdentifier {
                return UTType(MappedFileProviderContract.subscriptionModelUTTypeIdentifier) ?? .data
            }
            if mappedEntry.typeIdentifier == MappedFileProviderContract.localModelUTTypeIdentifier {
                return UTType(MappedFileProviderContract.localModelUTTypeIdentifier) ?? .package
            }
            return UTType(mappedEntry.typeIdentifier) ?? (mappedEntry.isDirectory ? .folder : .data)
        }

        var capabilities: NSFileProviderItemCapabilities { mappedEntry.capabilities }

        var documentSize: NSNumber? { mappedEntry.isDirectory ? nil : NSNumber(value: mappedEntry.size) }
        var childItemCount: NSNumber? { mappedEntry.childCount.map { NSNumber(value: $0) } }
        var creationDate: Date? { mappedEntry.creationDate }
        var contentModificationDate: Date? { mappedEntry.modificationDate }

        var versionIdentifier: Data? { mappedEntry.contentVersion }
        var itemVersion: NSFileProviderItemVersion {
            NSFileProviderItemVersion(contentVersion: mappedEntry.contentVersion, metadataVersion: mappedEntry.metadataVersion)
        }
    }

    /// Subclass used exclusively for iCloud-backed file/package items so Files displays accurate download state without
    /// adding cloud selectors to local folders or `LocalData` items.
    final class UbiquitousFileProviderItem: FileProviderItem {
        private let downloadedValue: Bool
        private let downloadingValue: Bool

        init(mappedEntry: MappedFileProviderEntry, rootName: String, downloaded: Bool, downloading: Bool) {
            downloadedValue = downloaded
            downloadingValue = downloading
            super.init(mappedEntry: mappedEntry, rootName: rootName)
        }

        var isDownloaded: Bool { downloadedValue }
        var isMostRecentVersionDownloaded: Bool { downloadedValue }
        var isDownloading: Bool { downloadingValue }
        /// Without it Files marks every item as still to be uploaded, as it does one that could not be saved.
        var isUploaded: Bool { true }
    }

    /// An item whose last change by another app could not be saved. Files marks it and tells why.
    final class UnsavedFileProviderItem: FileProviderItem {
        private let sentence: String

        init(mappedEntry: MappedFileProviderEntry, rootName: String, sentence: String) {
            self.sentence = sentence
            super.init(mappedEntry: mappedEntry, rootName: rootName)
        }

        var isDownloaded: Bool { mappedEntry.isDownloaded ?? true }
        var isUploaded: Bool { false }
        var uploadingError: (any Error)? { FilesReason.sentenceError(.cannotSynchronize, sentence) }
    }

#endif
