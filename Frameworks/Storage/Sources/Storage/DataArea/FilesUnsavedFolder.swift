import Foundation

/// What was changed in Files and could not be saved, kept aside in `FileProviderState/Unsaved/`.
public enum FilesUnsavedFolder {
    static let keptCount = 20

    public enum SecretStrippingMode: Sendable {
        /// Infer from `.fdmodel`/`.fdmm` extension (for model items and legacy callers).
        case automatic
        case model
        case subscriptionModel
        /// Never parse/strip model secrets (for arbitrary user files/folders inside `files/`).
        case none
    }

    /// Keeps a copy of what was written. A model is kept without its key, whatever the caller knows of it, and not at all
    /// when the key cannot be taken out, or when the file cannot be read as a model: a key may be anywhere in it then.
    public static func keep(
        _ url: URL,
        as name: String,
        atMs: Int64,
        stateFolder: URL,
        secretStripping: SecretStrippingMode = .automatic,
    ) throws {
        let folder = stateFolder.appendingPathComponent(FileProviderBridgeContract.unsavedFolderName, isDirectory: true)
        let manager = FileManager.default
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        let kept = folder.appendingPathComponent("\(atMs)-\(UUID().uuidString.prefix(8))-\(name)")
        let mode: SecretStrippingMode = switch secretStripping {
        case .automatic:
            if [url.lastPathComponent, name].contains(where: isModel) {
                .model
            } else if [url.lastPathComponent, name].contains(where: isSubscriptionModel) {
                .subscriptionModel
            } else {
                .none
            }
        case .model, .subscriptionModel, .none:
            secretStripping
        }
        switch mode {
        case .model:
            guard let data = try FilesModelFile.withoutKey(Data(contentsOf: url)) else { return }
            try data.write(to: kept, options: .atomic)
        case .subscriptionModel:
            guard let data = try FilesManagedModelFile.withoutCredentials(Data(contentsOf: url)) else { return }
            try data.write(to: kept, options: .atomic)
        case .none, .automatic:
            try manager.copyItem(at: url, to: kept)
        }
        let names = try manager.contentsOfDirectory(atPath: folder.path).sorted()
        for name in names.dropLast(keptCount) { try? manager.removeItem(at: folder.appendingPathComponent(name)) }
    }

    private static func isModel(_ name: String) -> Bool {
        (name as NSString).pathExtension.lowercased() == SmallFileKind.model.fileExtension
    }

    private static func isSubscriptionModel(_ name: String) -> Bool {
        (name as NSString).pathExtension.lowercased() == SmallFileKind.managedModel.fileExtension
    }
}
