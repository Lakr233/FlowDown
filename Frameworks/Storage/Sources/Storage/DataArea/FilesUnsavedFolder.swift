import Foundation

/// What was changed in Files and could not be saved, kept aside in `FileProviderState/Unsaved/`.
public enum FilesUnsavedFolder {
    static let keptCount = 20

    /// Keeps a copy of what was written. A model with a key is kept without it, or not at all when it cannot be taken out.
    public static func keep(_ url: URL, as name: String, containsKey: Bool, atMs: Int64, stateFolder: URL) throws {
        let folder = stateFolder.appendingPathComponent(FileProviderBridgeContract.unsavedFolderName, isDirectory: true)
        let manager = FileManager.default
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        let kept = folder.appendingPathComponent("\(atMs)-\(UUID().uuidString.prefix(8))-\(name)")
        if containsKey {
            guard case let .usable(_, data, _) = try FilesModelFile(data: Data(contentsOf: url)),
                  !CloudModelSecretSanitizer.hasPlaintextSecrets(in: data) else { return }
            try data.write(to: kept, options: .atomic)
        } else {
            try manager.copyItem(at: url, to: kept)
        }
        let names = try manager.contentsOfDirectory(atPath: folder.path).sorted()
        for name in names.dropLast(keptCount) { try? manager.removeItem(at: folder.appendingPathComponent(name)) }
    }
}
