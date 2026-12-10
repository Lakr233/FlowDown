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
    func manifestURL(in directory: URL) -> URL { directory.appendingPathComponent("manifest").appendingPathComponent("info.plist") }
    func dirForLocalModel(identifier mid: LocalModelIdentifier) -> URL { localModelDir.appendingPathComponent(mid) }
    func localModel(identifier mid: LocalModelIdentifier) -> LocalModel? { localModels.value.first { $0.id.lowercased() == mid.lowercased() } }
    func localModelExists(repoIdentifier: String) -> Bool { localModels.value.contains { $0.repoIdentifier.lowercased() == repoIdentifier.lowercased() } }
    func modelContent(for model: LocalModel) -> URL { dirForLocalModel(identifier: model.id).appendingPathComponent("content") }

    func scanLocalModels() -> [LocalModel] {
        guard gpuSupportProvider() else { return [] }
        let fm = FileManager.default
        var ans = [LocalModel]()
        for content in (try? fm.contentsOfDirectory(at: localModelDir, includingPropertiesForKeys: nil)) ?? [] {
            let url = localModelDir.appendingPathComponent(content.lastPathComponent)
            let manifest = manifestURL(in: url)
            guard fm.fileExists(atPath: manifest.path),
                  let data = try? Data(contentsOf: manifest),
                  var model = try? decoder.decode(LocalModel.self, from: data),
                  fm.fileExists(atPath: modelContent(for: model).path),
                  dirForLocalModel(identifier: model.id) == url
            else {
                Logger.model.errorFile("removing invalid model: \(url)")
                try? fm.removeItem(at: url)
                continue
            }
            if model.id.isEmpty { model.id = UUID().uuidString }
            ans.append(model)
            for item in (try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? [] where item.lastPathComponent != "manifest" && item.lastPathComponent != "content" {
                Logger.model.errorFile("removing unknown item: \(item)")
                try? fm.removeItem(at: item)
            }
        }
        Logger.model.infoFile("scanned \(ans.count) local models")
        return ans.sorted(by: \.id)
    }

    func tempDirForDownloadLocalModel(model_identifier: String) -> URL {
        localModelDownloadTempDir.appendingPathComponent(Insecure.SHA1.hash(data: Data(model_identifier.utf8)).map { String(format: "%02hhx", $0) }.joined())
    }

    func calibrateLocalModelSize(identifier: LocalModelIdentifier) -> Int64 {
        guard let model = localModel(identifier: identifier) else { return 0 }
        let keys: [URLResourceKey] = [.fileSizeKey, .isDirectoryKey]
        var size: Int64 = 0
        for case let fileURL as URL in FileManager.default.enumerator(at: modelContent(for: model), includingPropertiesForKeys: keys) ?? NSEnumerator() {
            do {
                let values = try fileURL.resourceValues(forKeys: Set(keys))
                if values.isDirectory != true { size += Int64(values.fileSize ?? 0) }
            } catch { Logger.model.errorFile("error getting size for \(fileURL): \(error)") }
        }
        editLocalModel(identifier: identifier) { $0.size = .init(size) }
        return size
    }

    func editLocalModel(identifier mid: LocalModelIdentifier, block: @escaping (inout LocalModel) -> Void) {
        guard var model = localModel(identifier: mid) else { return }
        block(&model)
        try? encoder.encode(model).write(to: manifestURL(in: dirForLocalModel(identifier: mid)))
        localModels.send(scanLocalModels())
    }

    func removeLocalModel(identifier mid: LocalModelIdentifier) {
        try? FileManager.default.removeItem(at: dirForLocalModel(identifier: mid))
        localModels.send(scanLocalModels())
    }

    func pack(model: LocalModel, progress: Progress? = nil, completion: @escaping (URL?, _ cleanUpBlock: @escaping () -> Void) -> Void) {
        let url = dirForLocalModel(identifier: model.id)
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
        return Result {
            try fm.copyItem(at: url, to: zipFile)
            try fm.unzipItem(at: zipFile, to: tempDir)
            let manifest = manifestURL(in: tempDir)
            guard fm.fileExists(atPath: manifest.path), let data = try? Data(contentsOf: manifest), let model = try? decoder.decode(LocalModel.self, from: data) else {
                throw NSError.localized(String(localized: "Invalid model file."), domain: "ModelManager", code: 1)
            }
            let target = dirForLocalModel(identifier: model.id)
            guard !model.id.isEmpty, !model.id.contains("/"), model.id != ".", model.id != "..",
                  target.deletingLastPathComponent().standardizedFileURL.path == localModelDir.standardizedFileURL.path
            else { throw NSError.localized(String(localized: "Invalid model identifier.")) }
            try? fm.removeItem(at: target)
            try fm.moveItem(at: tempDir, to: target)
            localModels.send(scanLocalModels())
            return model
        }
    }
}
