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
            } catch { Logger.model.errorFile("error getting size for a file of \(identifier): \(error.logCode)") }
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
            do { try FileManager.default.removeItem(at: folder) } catch { Logger.model.errorFile("unable to delete local model \(mid): \(error.logCode)") }
        }
        localModels.send(scanLocalModels())
        if dirForLocalModel(identifier: mid) == nil { clearDefaultModel(ifDeleted: mid) }
        signalSharedFilesForLocalModelChange()
    }

    /// Zips the model as `<name>.fdlm`, so that unzipping gives one item to open.
    func pack(model: LocalModel, progress: Progress? = nil, completion: @escaping (URL?, _ cleanUpBlock: @escaping () -> Void) -> Void) {
        guard let url = dirForLocalModel(identifier: model.id) else { return completion(nil) {} }
        let name = LocalModelFolders.packageNames(for: model).first ?? "\(model.id).\(LocalModel.packageExtension)"
        let tempDir = disposableResourcesDir.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let cleanUpBlock: () -> Void = { try? FileManager.default.removeItem(at: tempDir) }
        let package = tempDir.appendingPathComponent(name)
        let zipFile = package.deletingPathExtension().appendingPathExtension("zip")
        Task.detached {
            let zipped = Result {
                // The zip takes over the name of the folder, which may be the identifier. A copy takes no space on APFS.
                try FileManager.default.copyItem(at: url, to: package)
                try FileManager.default.zipItem(at: package, to: zipFile, shouldKeepParent: true, compressionMethod: .none, progress: progress)
            }
            try? FileManager.default.removeItem(at: package)
            switch zipped {
            case .success: completion(zipFile, cleanUpBlock)
            case let .failure(error):
                Logger.model.errorFile("unable to export local model \(model.id): \(error.logCode)")
                cleanUpBlock()
                completion(nil, cleanUpBlock)
            }
        }
    }

    /// Installs the model in a zip or in a `.fdlm` package. It takes the place of the same model, unless `keepsInstalled`:
    /// then that one stays as it is, and the error is `LocalModelInstalledError`. One that has lost files gets them back.
    /// Once cancelled, it changes nothing, and the error is `CancellationError`.
    func unpackAndImport(modelAt url: URL, keepsInstalled: Bool = false, canceller: CoordinationCanceller = CoordinationCanceller()) -> Result<LocalModel, Error> {
        assert(!Thread.isMainThread)
        guard gpuSupportProvider() else { return .failure(NSError.localized(String(localized: "Your device does not support MLX."), domain: "MLX", code: 2)) }
        let fm = FileManager.default
        let tempDir = disposableResourcesDir.appendingPathComponent(UUID().uuidString)
        try? fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }
        let zipFile = tempDir.appendingPathComponent(url.lastPathComponent)
        // Kept apart from the zip, which must not end up inside the installed model.
        let unpacked = tempDir.appendingPathComponent("package")
        func stopIfCancelled() throws { if canceller.isCancelled { throw CancellationError() } }
        let result = Result<LocalModel, Error> {
            // Told before gigabytes are copied for nothing. A package still in iCloud cannot be told yet, and is not waited for
            // here, where nothing could be cancelled.
            if keepsInstalled {
                try DataAreaItems.withoutMaterializing {
                    guard let files = try? LocalModelFolders.files(in: url), files["content"] != nil, let model = LocalModelFolders.readModel(in: url) else { return }
                    _ = try installedFolder(of: model, unlessRepairedBy: url)
                }
            }
            // Coordinated: what is in iCloud Drive is downloaded first, and what is being written is waited for.
            var files: [String: Int64]? = try canceller.run(mayWrite: {}) {
                try DataAreaFiles.reading(url) { source in
                    let isPackage = LocalModelFolders.isDirectory(source)
                    try fm.copyItem(at: source, to: isPackage ? unpacked : zipFile)
                    return isPackage ? try LocalModelFolders.files(in: source) : nil
                }
            }
            try stopIfCancelled()
            if files == nil {
                try fm.createDirectory(at: unpacked, withIntermediateDirectories: true)
                try fm.unzipItem(at: zipFile, to: unpacked)
                files = try LocalModelFolders.files(in: unpacked)
            }
            unpackedPackageProbe?(unpacked)
            // Something else may have deleted temporary files meanwhile.
            guard try LocalModelFolders.files(in: unpacked) == files else { throw LocalModelFolders.incompleteError }
            guard !LocalModel.hasSymbolicLinks(in: unpacked),
                  let package = LocalModelFolders.packageRoot(inArchive: unpacked),
                  var model = LocalModelFolders.readModel(in: package),
                  LocalModelFolders.isDirectory(LocalModelFolders.contentURL(in: package))
            else { throw NSError.localized(String(localized: "Invalid model file."), domain: "ModelManager", code: 1) }
            let named = localModelDir.appendingPathComponent(model.id)
            guard !model.id.contains("/"), !model.id.hasPrefix("."),
                  named.deletingLastPathComponent().standardizedFileURL.path == localModelDir.standardizedFileURL.path
            else { throw NSError.localized(String(localized: "Invalid model identifier.")) }
            let installed = keepsInstalled ? try installedFolder(of: model, unlessRepairedBy: package) : localModelFolders.replaceableFolder(for: model.id)
            let arrived = model
            if let installed, let known = LocalModelFolders.readModel(in: installed) {
                // The folder keeps its name, and 5.x deletes one that is not called exactly like the identifier in it.
                model.id = known.id
                if keepsInstalled { (model.capabilities, model.context, model.temperature_preference) = (known.capabilities, known.context, known.temperature_preference) }
            }
            // Without an identifier 5.x makes up another one every time it looks, and deletes the folder too.
            if model != arrived || !LocalModelFolders.storesIdentifier(in: package) {
                try encoder.encode(model).write(to: LocalModelFolders.manifestURL(in: package), options: .atomic)
            }
            try stopIfCancelled()
            if let installed {
                _ = try fm.replaceItemAt(installed, withItemAt: package)
            } else {
                try fm.moveItem(at: package, to: localModelDir.appendingPathComponent(localModelFolders.folderName(for: model)))
            }
            localModels.send(scanLocalModels())
            signalSharedFilesForLocalModelChange()
            return model
        }
        if canceller.isCancelled, case .failure = result { return .failure(CancellationError()) }
        return result
    }

    /// The folder of the model when `package` gives it back files it has lost, `nil` when it is not installed. Throws when it
    /// is here as it should be, and when `package` cannot be listed.
    private func installedFolder(of model: LocalModel, unlessRepairedBy package: URL) throws -> URL? {
        guard let folder = localModelFolders.replaceableFolder(for: model.id) else { return nil }
        guard try LocalModelFolders.hasLostFiles(folder, besides: package) else { throw LocalModelInstalledError(modelName: model.modelDisplayName, folder: folder) }
        return folder
    }
}
