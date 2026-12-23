import CryptoKit
import Darwin
import Foundation
import os
import Storage
import ZIPFoundation

/// Watches `Models.Local` with a lightweight `DispatchSourceFileSystemObject` (`O_EVTONLY`) and observes
/// `FileProviderDarwinNotify` so external model additions, renames, edits, or deletions in the Files app refresh
/// `ModelManager.localModels` immediately without leaking file descriptors.
final class LocalModelDirectoryWatcher: @unchecked Sendable {
    private struct State {
        var stopped = false
        var source: (any DispatchSourceFileSystemObject)?
        var pendingDebounce: DispatchWorkItem?
        var darwinObserver: FileProviderDarwinNotify.Observer?
    }

    private static let openDescriptors = OSAllocatedUnfairLock<Int>(initialState: 0)
    /// Total file descriptors currently open across all `LocalModelDirectoryWatcher` instances (tests).
    static var openDescriptorCount: Int { openDescriptors.withLock { $0 } }

    private let directory: URL
    private let debounceInterval: DispatchTimeInterval
    private let darwinNotificationName: String
    private let queue: DispatchQueue
    private let onChange: @Sendable () -> Void
    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    init(
        directory: URL,
        debounceInterval: DispatchTimeInterval = .milliseconds(150),
        darwinNotificationName: String = FileProviderBridgeContract.darwinDidChangeNotificationName,
        onChange: @escaping @Sendable () -> Void,
    ) {
        self.directory = directory
        self.debounceInterval = debounceInterval
        self.darwinNotificationName = darwinNotificationName
        self.queue = DispatchQueue(label: "wiki.qaq.flowdown.models.local-watcher", qos: .utility)
        self.onChange = onChange
    }

    deinit {
        stop()
    }

    func start() {
        let shouldStart = state.withLockUnchecked { s -> Bool in
            guard !s.stopped, s.darwinObserver == nil else { return false }
            s.darwinObserver = FileProviderDarwinNotify.Observer(name: darwinNotificationName) { [weak self] in
                self?.scheduleDebouncedChange()
            }
            return true
        }
        guard shouldStart else { return }
        queue.async { [weak self] in
            self?.armDirectorySourceLockedOnQueue()
        }
    }

    func stop() {
        let (source, pending, observer) = state.withLockUnchecked { s -> ((any DispatchSourceFileSystemObject)?, DispatchWorkItem?, FileProviderDarwinNotify.Observer?) in
            s.stopped = true
            let oldSource = s.source
            s.source = nil
            let oldPending = s.pendingDebounce
            s.pendingDebounce = nil
            let oldObserver = s.darwinObserver
            s.darwinObserver = nil
            return (oldSource, oldPending, oldObserver)
        }
        pending?.cancel()
        observer?.invalidate()
        source?.cancel()
    }

    private func armDirectorySourceLockedOnQueue() {
        guard !state.withLockUnchecked({ $0.stopped }) else { return }
        let descriptor = Darwin.open(directory.path, O_EVTONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return }
        Self.openDescriptors.withLock { $0 += 1 }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor,
            eventMask: [.write, .rename, .delete, .link, .revoke],
            queue: queue,
        )
        source.setEventHandler { [weak self, weak source] in
            guard let self else { return }
            let flags = source?.data ?? []
            if !flags.intersection([.delete, .rename, .revoke]).isEmpty {
                let stale = state.withLockUnchecked { s -> (any DispatchSourceFileSystemObject)? in
                    let current = s.source
                    s.source = nil
                    return current
                }
                stale?.cancel()
                armDirectorySourceLockedOnQueue()
            }
            scheduleDebouncedChange()
        }
        // A change made before the source listens sends no event, so look once when it starts to.
        source.setRegistrationHandler { [weak self] in self?.scheduleDebouncedChange() }
        source.setCancelHandler {
            Darwin.close(descriptor)
            Self.openDescriptors.withLock { $0 -= 1 }
        }
        let installed = state.withLockUnchecked { s -> Bool in
            guard !s.stopped else { return false }
            s.source?.cancel()
            s.source = source
            return true
        }
        // A dispatch source must be resumed before it goes away: releasing a suspended one is a crash, cancelled or not.
        source.resume()
        if !installed { source.cancel() }
    }

    private func scheduleDebouncedChange() {
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let stopped = state.withLockUnchecked { s -> Bool in
                s.pendingDebounce = nil
                return s.stopped
            }
            guard !stopped else { return }
            onChange()
        }
        let previous = state.withLockUnchecked { s -> DispatchWorkItem? in
            guard !s.stopped else { return nil }
            let old = s.pendingDebounce
            s.pendingDebounce = work
            return old
        }
        previous?.cancel()
        guard !state.withLockUnchecked({ $0.stopped }) else { return }
        queue.asyncAfter(deadline: .now() + debounceInterval, execute: work)
    }
}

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

    /// Starts watching `localModelDir` (vnode + Darwin notify) for external changes made in Files.
    func startWatchingLocalModelDirectory(
        debounceInterval: DispatchTimeInterval = .milliseconds(150),
        darwinNotificationName: String = FileProviderBridgeContract.darwinDidChangeNotificationName,
    ) {
        localModelWatcher?.stop()
        let watcher = LocalModelDirectoryWatcher(
            directory: localModelDir,
            debounceInterval: debounceInterval,
            darwinNotificationName: darwinNotificationName,
        ) { [weak self] in
            self?.refreshLocalModelsFromExternalChange()
        }
        localModelWatcher = watcher
        watcher.start()
    }

    func stopWatchingLocalModelDirectory() {
        localModelWatcher?.stop()
        localModelWatcher = nil
    }

    func refreshLocalModelsFromExternalChange() {
        guard gpuSupportProvider() else { return }
        let (snapshot, changed) = localModelFolders.refreshWithDelta()
        guard changed || snapshot.models != localModels.value else { return }
        Logger.model.infoFile("[Models] external delta detected (\(snapshot.models.count) local models)")
        localModels.send(snapshot.models)
    }

    func signalSharedFilesForLocalModelChange() {
        #if !targetEnvironment(macCatalyst)
            SharedFilesDomain.signalLocalModelChanges()
        #endif
    }

    func editLocalModel(identifier mid: LocalModelIdentifier, block: @escaping (inout LocalModel) -> Void) {
        guard var model = localModel(identifier: mid), let folder = dirForLocalModel(identifier: mid) else { return }
        block(&model)
        try? encoder.encode(model).write(to: LocalModelFolders.manifestURL(in: folder), options: .atomic)
        localModels.send(scanLocalModels())
        signalSharedFilesForLocalModelChange()
    }

    func removeLocalModel(identifier mid: LocalModelIdentifier) {
        if let folder = dirForLocalModel(identifier: mid) {
            do { try FileManager.default.removeItem(at: folder) } catch { Logger.model.errorFile("unable to delete local model \(mid): \(error)") }
        }
        localModels.send(scanLocalModels())
        if dirForLocalModel(identifier: mid) == nil { clearDefaultModel(ifDeleted: mid) }
        signalSharedFilesForLocalModelChange()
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
            signalSharedFilesForLocalModelChange()
            return model
        }
    }
}
