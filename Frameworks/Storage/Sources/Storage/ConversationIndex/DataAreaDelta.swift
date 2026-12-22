import Foundation

/// What changed in a data area since the scanner last looked: only these packages and markers are looked at again.
public struct DataAreaDelta: Equatable, Sendable {
    /// Packages that appeared or changed, as they are now.
    public var packages: [DataAreaPackageSnapshot]
    /// Packages the listing no longer has. A package that moved is here under its old path and in `packages` under its
    /// new one. The reconciler looks at the disk before a row goes.
    public var removedPaths: Set<String>
    /// Which of `packages` are other files under the same name: read even when their size and date are the same.
    public var replacedPaths: Set<String>
    /// Lowercased conversation ids whose downloaded marker appeared in or left `Deleted/`.
    public var addedDeletedIds: Set<String>
    public var removedDeletedIds: Set<String>
    public var undownloadedDeletedIds: Set<String>
    /// iCloud's listing only; both cover the whole data area, not just what changed. Nil when not looked at.
    public var hasStorageQuotaError: Bool?
    public var downloadFailures: [String: String]?

    public init(
        packages: [DataAreaPackageSnapshot] = [],
        removedPaths: Set<String> = [],
        replacedPaths: Set<String> = [],
        addedDeletedIds: Set<String> = [],
        removedDeletedIds: Set<String> = [],
        undownloadedDeletedIds: Set<String> = [],
        hasStorageQuotaError: Bool? = nil,
        downloadFailures: [String: String]? = nil,
    ) {
        self.packages = packages
        self.removedPaths = removedPaths
        self.replacedPaths = replacedPaths
        self.addedDeletedIds = addedDeletedIds
        self.removedDeletedIds = removedDeletedIds
        self.undownloadedDeletedIds = undownloadedDeletedIds
        self.hasStorageQuotaError = hasStorageQuotaError
        self.downloadFailures = downloadFailures
    }

    /// Whether no package and no marker changed.
    public var isEmpty: Bool {
        packages.isEmpty && removedPaths.isEmpty && addedDeletedIds.isEmpty && removedDeletedIds.isEmpty && undownloadedDeletedIds.isEmpty
    }
}
