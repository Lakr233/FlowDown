import Combine
import Digger
import Foundation
import os
import Storage

private let huggingFaceAPI = HuggingFaceAPI()

struct HuggingFaceRepositoryFile: Decodable {
    let type: String
    let size: UInt64?
    let path: String
    var isFile: Bool { type == "file" }
}

enum HuggingFaceAPIError: LocalizedError {
    case invalidRepositoryIdentifier(String)
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case let .invalidRepositoryIdentifier(identifier): "Invalid Hugging Face repository identifier: \(identifier)"
        case .invalidResponse: "Hugging Face returned an invalid response."
        }
    }
}

struct HuggingFaceAPI {
    func getFiles(from repositoryID: String) async throws -> [HuggingFaceRepositoryFile] {
        guard let identifier = repositoryID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "https://huggingface.co/api/models/\(identifier)/tree/main?recursive=1")
        else { throw HuggingFaceAPIError.invalidRepositoryIdentifier(repositoryID) }
        let (data, response) = try await URLSession.shared.data(from: url)
        guard let http = response as? HTTPURLResponse, (200 ..< 300).contains(http.statusCode) else { throw HuggingFaceAPIError.invalidResponse }
        return try decodeFiles(from: data)
    }

    func decodeFiles(from data: Data) throws -> [HuggingFaceRepositoryFile] {
        try JSONDecoder().decode([HuggingFaceRepositoryFile].self, from: data).filter(\.isFile)
    }

    func totalSize(of files: [HuggingFaceRepositoryFile]) -> UInt64 { files.reduce(0) { $0 + ($1.size ?? 0) } }
}

extension ModelManager {
    class HubDownloadProgress: ObservableObject, Equatable, Hashable {
        @Published var overall: Progress = .init(totalUnitCount: 100)
        @Published var currentFilename: String = .init(localized: "Sending Hello...")
        @Published var error: Error?
        @Published var speed = ""
        @Published var cancellable = false
        var isCancelled = false {
            didSet {
                assert(isCancelled)
                cancellables.forEach { DiggerManager.shared.cancelTask(for: $0) }
            }
        }
        var progressMap: [String: Progress] = [:] { didSet { updateOverallProgress() } }
        var cancellables: [URL] = []

        func catchError(_ error: Error) { Task { @MainActor in self.error = error } }
        func saveCancellableURL(_ url: URL) { cancellables.append(url) }
        func acquiredFileList(_ list: [String]) { progressMap = Dictionary(uniqueKeysWithValues: list.map { ($0, Progress(totalUnitCount: 100)) }) }

        func progressOnFile(_ name: String, progress: Progress) {
            guard progress.totalUnitCount > 0 else { return }
            Task { @MainActor in
                self.currentFilename = name
                self.progressMap[name] = progress
            }
        }

        func speedUpdate(speed: Int64) {
            let text = ByteCountFormatter.string(fromByteCount: speed, countStyle: .file)
            Task { @MainActor in self.speed = "\(text)/s" }
        }

        func completeFile(_ name: String, size: Int64) {
            let progress = progressMap[name, default: .init()]
            progress.totalUnitCount = size
            progress.completedUnitCount = size
            progressMap[name] = progress
        }

        func finalizeDownload() {
            for (name, progress) in progressMap {
                progress.completedUnitCount = progress.totalUnitCount
                progressMap[name] = progress
            }
        }

        func updateOverallProgress() {
            let totalUnit = progressMap.values.reduce(0) { $0 + $1.totalUnitCount }
            guard !progressMap.isEmpty, totalUnit > 0 else { return }
            let newOverall = Progress(totalUnitCount: totalUnit)
            newOverall.completedUnitCount = progressMap.values.reduce(0) { $0 + $1.completedUnitCount }
            Task { @MainActor in self.overall = newOverall }
        }

        func checkContinue() throws {
            if isCancelled { throw NSError.localized(String(localized: "Operation Cancelled"), domain: "Downloader", code: 0) }
        }

        func onInterfaceDisappear() {
            cancellables.forEach { DiggerManager.shared.cancelTask(for: $0) }
            Task { [weak progress = self] in
                try? await Task.sleep(for: .seconds(0.5))
                await MainActor.run { [weak progress] in
                    guard let progress else { return }
                    progress.isCancelled = true
                    progress.cancellables.forEach { DiggerManager.shared.cancelTask(for: $0) }
                }
            }
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(overall)
            hasher.combine(currentFilename)
            hasher.combine(error?.localizedDescription)
            hasher.combine(speed)
            hasher.combine(cancellable)
        }

        static func == (lhs: HubDownloadProgress, rhs: HubDownloadProgress) -> Bool { lhs.hashValue == rhs.hashValue }
    }

    func checkModelSizeFromHugginFace(identifier: String) async throws -> UInt64 {
        huggingFaceAPI.totalSize(of: try await huggingFaceAPI.getFiles(from: identifier))
    }

    @discardableResult
    func downloadModelFromHuggingFace(identifier: String, populateProgressTo progress: HubDownloadProgress) async throws -> LocalModel {
        assert(!Thread.isMainThread)
        let fm = FileManager.default
        let modelTempDir = tempDirForDownloadLocalModel(model_identifier: identifier)
        let manifestDir = modelTempDir.appendingPathComponent("manifest")
        let contentDir = modelTempDir.appendingPathComponent("content")
        Logger.model.infoFile("preparing temp directory for \(identifier)...")
        try? fm.createDirectory(at: manifestDir, withIntermediateDirectories: true)
        try? fm.createDirectory(at: contentDir, withIntermediateDirectories: true)

        Logger.model.infoFile("downloading manifest for \(identifier)...")
        let files = try await huggingFaceAPI.getFiles(from: identifier)
        progress.acquiredFileList(files.map(\.path))
        await MainActor.run { progress.cancellable = true }
        for file in files {
            try progress.checkContinue()
            progress.progressOnFile(file.path, progress: .init(totalUnitCount: Int64(file.size ?? 0)))
        }

        for file in files {
            try progress.checkContinue()
            let filename = file.path
            let dest = contentDir.appendingPathComponent(filename)
            defer { progress.completeFile(filename, size: (try? fm.attributesOfItem(atPath: dest.path)[.size] as? Int64) ?? 0) }
            if fm.fileExists(atPath: dest.path) {
                Logger.model.debugFile("skipping \(filename) for \(identifier)")
                continue
            }

            Logger.model.infoFile("downloading \(filename) for \(identifier)")
            let remoteURL = URL(string: "https://huggingface.co")!.appendingPathComponent(identifier).appendingPathComponent("resolve/main").appendingPathComponent(filename)
            var retries = 0
            var capturedError: Error?
            while retries < 5 {
                try progress.checkContinue()
                let attemptState = OSAllocatedUnfairLock(initialState: (didResume: false, madeProgress: false))
                do {
                    let result: URL = try await withUnsafeThrowingContinuation { cont in
                        DiggerManager.shared.download(with: remoteURL)
                            .progress {
                                progress.progressOnFile(filename, progress: $0)
                                attemptState.withLock { $0.madeProgress = true }
                            }
                            .speed { progress.speedUpdate(speed: $0) }
                            .completion { completion in
                                let shouldResume = attemptState.withLock { state -> Bool in
                                    guard !state.didResume else { return false }
                                    state.didResume = true
                                    return true
                                }
                                guard shouldResume else { return }
                                switch completion {
                                case let .failure(error): cont.resume(throwing: error)
                                case let .success(url): cont.resume(returning: url)
                                }
                            }
                        progress.saveCancellableURL(remoteURL)
                    }
                    try progress.checkContinue()
                    try? fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try fm.moveItem(at: result, to: dest)
                    capturedError = nil
                    break
                } catch {
                    capturedError = error
                    if !attemptState.withLock({ $0.madeProgress }) { retries += 1 }
                    sleep(3)
                }
            }
            if let error = capturedError {
                progress.catchError(error)
                throw error
            }
        }

        await MainActor.run { progress.cancellable = false }
        try progress.checkContinue()
        Logger.model.infoFile("download completed for \(identifier), finalizing...")
        progress.finalizeDownload()

        let size: UInt64 = try fm.contentsOfDirectory(atPath: contentDir.path).reduce(0) { total, content in
            total + ((try fm.attributesOfItem(atPath: contentDir.appendingPathComponent(content).path)[.size] as? UInt64) ?? 0)
        }
        Logger.model.infoFile("total size for \(identifier): \(size)")

        let model = LocalModel(model_identifier: identifier, downloaded: .init(), size: size, capabilities: [])
        let manifest = manifestURL(in: modelTempDir)
        try? fm.removeItem(at: manifest)
        try encoder.encode(model).write(to: manifest)

        let modelDir = dirForLocalModel(identifier: model.id)
        Logger.model.infoFile("moving model \(identifier) to final dest \(modelDir)")
        try? fm.removeItem(at: modelDir)
        try? fm.createDirectory(at: modelDir, withIntermediateDirectories: true)
        try fm.moveItem(at: contentDir, to: modelDir.appendingPathComponent("content"))
        try fm.moveItem(at: manifestDir, to: modelDir.appendingPathComponent("manifest"))
        localModels.send(scanLocalModels())
        return model
    }
}
