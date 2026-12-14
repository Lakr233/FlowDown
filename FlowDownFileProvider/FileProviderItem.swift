import FileProvider
import UniformTypeIdentifiers

/// A file or folder of the shared folder as Files sees it.
///
/// Everything is local, so the item leaves out `isDownloaded`, `isMostRecentVersionDownloaded` and `isUploaded`.
/// Files treats an item without them as fully local. Implementing them, even returning true, makes Files show a
/// download badge on every folder.
final class FileProviderItem: NSObject, NSFileProviderItemProtocol {
    let entry: SharedFilesEntry
    private let rootName: String

    init(entry: SharedFilesEntry, rootName: String) {
        self.entry = entry
        self.rootName = rootName
    }

    var itemIdentifier: NSFileProviderItemIdentifier { SharedFilesIdentifiers.itemIdentifier(for: entry.identifier) }
    var parentItemIdentifier: NSFileProviderItemIdentifier { SharedFilesIdentifiers.itemIdentifier(for: entry.parentIdentifier) }
    var filename: String { entry.isRoot ? rootName : entry.name }
    var contentType: UTType { UTType(entry.typeIdentifier) ?? (entry.isDirectory ? .folder : .data) }

    var capabilities: NSFileProviderItemCapabilities {
        if entry.isRoot { return [.allowsContentEnumerating, .allowsAddingSubItems] }
        if entry.isDirectory { return [.allowsContentEnumerating, .allowsAddingSubItems, .allowsRenaming, .allowsReparenting, .allowsDeleting] }
        return [.allowsReading, .allowsWriting, .allowsRenaming, .allowsReparenting, .allowsDeleting]
    }

    var documentSize: NSNumber? { entry.isDirectory ? nil : NSNumber(value: entry.size) }
    var childItemCount: NSNumber? { entry.childCount.map { NSNumber(value: $0) } }
    var creationDate: Date? { entry.creationDate }
    var contentModificationDate: Date? { entry.modificationDate }

    var versionIdentifier: Data? { entry.contentVersion }
    var itemVersion: NSFileProviderItemVersion {
        NSFileProviderItemVersion(contentVersion: entry.contentVersion, metadataVersion: entry.metadataVersion)
    }
}
