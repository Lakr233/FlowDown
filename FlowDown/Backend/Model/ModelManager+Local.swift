import CryptoKit
import Foundation
import Storage
import ZIPFoundation

extension ModelCapabilities {
    private var descriptor: (icon: String, title: String.LocalizationValue, description: String.LocalizationValue) {
        switch self {
        case .visual: ("eye", "Visual", "Visual models can extract information from images.")
        case .tool: ("hammer", "Tool", "Specially trained models can use tools to read and write accurate information and automatically perform multi-turn processing.")
        case .developerRole: ("person.crop.circle.badge.checkmark", "Role", "Specially trained models can use roles to distinguish the priority and importance of instructions. Some models require this feature.")
        case .auditory: ("waveform", "Audio", "Audio models can listen to sounds in attachments.")
        case .preservedThinking: ("brain", "Contemplation", "Thinking models of this kind require the original reasoning of every turn to be preserved. When enabled, previous thinking is sent back to the model as reasoning content during inference. Some models require this feature.")
        }
    }

    var icon: String { descriptor.icon }
    var title: String.LocalizationValue { descriptor.title }
    var description: String.LocalizationValue { descriptor.description }
}

extension LocalModel {
    var modelDisplayName: String { scopelessModelName }
    var repoIdentifier: String { model_identifier }
}

extension ModelManager {
    /// The folder that holds this model, whatever it is called. `nil` when the model is not installed.
    func dirForLocalModel(identifier mid: LocalModelIdentifier) -> URL? { localModelFolders.folder(for: mid) }
    func localModel(identifier mid: LocalModelIdentifier) -> LocalModel? { localModels.value.first { $0.id.lowercased() == mid.lowercased() } }
    func localModelExists(repoIdentifier: String) -> Bool { localModels.value.contains { $0.repoIdentifier.lowercased() == repoIdentifier.lowercased() } }
    func modelContent(for model: LocalModel) -> URL? { dirForLocalModel(identifier: model.id).map(LocalModelFolders.contentURL) }

    /// Folders of the last scan that are not offered as models: broken ones and duplicates.
    var localModelIssues: [LocalModelIssue] { localModelFolders.issues }

    /// Reads the installed models. Never changes the model directory.
    func scanLocalModels() -> [LocalModel] {
        guard gpuSupportProvider() else { return [] }
        let models = localModelFolders.refresh().models
        Logger.model.infoFile("scanned \(models.count) local models")
        return models
    }

    func tempDirForDownloadLocalModel(model_identifier: String) -> URL {
        localModelDownloadTempDir.appendingPathComponent(Insecure.SHA1.hash(data: Data(model_identifier.utf8)).map { String(format: "%02hhx", $0) }.joined())
    }

    func calibrateLocalModelSize(identifier: LocalModelIdentifier) -> Int64 {
        guard let model = localModel(identifier: identifier) else { return 0 }
        guard let content = modelContent(for: model) else { return Int64(model.size) }
        let keys: [URLResourceKey] = [.fileSizeKey, .isDirectoryKey]
        var size: Int64 = 0
        for case let fileURL as URL in FileManager.default.enumerator(at: content, includingPropertiesForKeys: keys) ?? NSEnumerator() {
            do {
                let values = try fileURL.resourceValues(forKeys: Set(keys))
                if values.isDirectory != true { size += Int64(values.fileSize ?? 0) }
            } catch { Logger.model.errorFile("error getting size for \(fileURL): \(error)") }
        }
        editLocalModel(identifier: identifier) { $0.size = .init(size) }
        return size
    }

    func editLocalModel(identifier mid: LocalModelIdentifier, block: @escaping (inout LocalModel) -> Void) {
        guard var model = localModel(identifier: mid), let folder = dirForLocalModel(identifier: mid) else { return }
        block(&model)
        try? encoder.encode(model).write(to: LocalModelFolders.manifestURL(in: folder), options: .atomic)
        localModels.send(scanLocalModels())
    }

    func removeLocalModel(identifier mid: LocalModelIdentifier) {
        if let folder = dirForLocalModel(identifier: mid) {
            do { try FileManager.default.removeItem(at: folder) } catch { Logger.model.errorFile("unable to delete local model \(mid): \(error)") }
        }
        localModels.send(scanLocalModels())
    }

    func pack(model: LocalModel, progress: Progress? = nil, completion: @escaping (URL?, _ cleanUpBlock: @escaping () -> Void) -> Void) {
        guard let url = dirForLocalModel(identifier: model.id) else { return completion(nil) {} }
        let item = model.model_identifier.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_").replacingOccurrences(of: " ", with: "_").sanitizedFileName
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("DisposeableResources").appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let cleanUpBlock: () -> Void = { try? FileManager.default.removeItem(at: tempDir) }
        let zipFile = tempDir.appendingPathComponent(item).appendingPathExtension("zip")
        Task.detached {
            do {
                try FileManager.default.zipItem(at: url, to: zipFile, shouldKeepParent: false, compressionMethod: .none, progress: progress)
                completion(zipFile, cleanUpBlock)
            } catch { completion(nil, cleanUpBlock) }
        }
    }

    func unpackAndImport(modelAt url: URL) -> Result<LocalModel, Error> {
        assert(!Thread.isMainThread)
        guard gpuSupportProvider() else { return .failure(NSError.localized(String(localized: "Your device does not support MLX."), domain: "MLX", code: 2)) }
        let fm = FileManager.default
        let tempDir = disposableResourcesDir.appendingPathComponent(UUID().uuidString)
        try? fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }
        let zipFile = tempDir.appendingPathComponent(url.lastPathComponent)
        // Kept apart from the zip, which must not end up inside the installed model.
        let package = tempDir.appendingPathComponent("package")
        return Result {
            try fm.copyItem(at: url, to: zipFile)
            try fm.createDirectory(at: package, withIntermediateDirectories: true)
            try fm.unzipItem(at: zipFile, to: package)
            guard let model = LocalModelFolders.readModel(in: package), fm.fileExists(atPath: LocalModelFolders.contentURL(in: package).path) else {
                throw NSError.localized(String(localized: "Invalid model file."), domain: "ModelManager", code: 1)
            }
            let named = localModelDir.appendingPathComponent(model.id)
            guard !model.id.contains("/"), !model.id.hasPrefix("."),
                  named.deletingLastPathComponent().standardizedFileURL.path == localModelDir.standardizedFileURL.path
            else { throw NSError.localized(String(localized: "Invalid model identifier.")) }
            if let installed = localModelFolders.refresh().folders[model.id.lowercased()] {
                _ = try fm.replaceItemAt(installed, withItemAt: package)
            } else {
                // A folder with this name that is not this model belongs to the user: leave it alone.
                let target = fm.fileExists(atPath: named.path) ? localModelDir.appendingPathComponent(UUID().uuidString) : named
                try fm.moveItem(at: package, to: target)
            }
            localModels.send(scanLocalModels())
            return model
        }
    }
}
