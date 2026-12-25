import Foundation
import os
import Storage

extension ModelManager {
    /// A downloader for `repository` on `source`, staged under `Models.Local.Temp` and
    /// installed into `Models.Local` exactly like models downloaded by earlier versions.
    func makeHubDownloader(source: ModelHubSource, repository: String, transport: HubTransport = URLSessionHubTransport.shared) -> HubModelDownloader {
        HubModelDownloader(
            hub: source.hub,
            repository: repository,
            transport: transport,
            stagingDir: tempDirForDownloadLocalModel(model_identifier: repository),
            modelsDir: localModelDir,
            folderName: { [localModelFolders] in try localModelFolders.folderName(for: $0) },
        )
    }

    /// Bytes an interrupted download left behind for this repository, if any.
    func stagedHubDownloadBytes(source: ModelHubSource, repository: String) -> Int64? {
        HubModelDownloader.stagedBytes(stagingDir: tempDirForDownloadLocalModel(model_identifier: repository), source: source, repository: repository)
    }

    /// Runs `downloader` and publishes the installed model to the model list.
    @discardableResult
    func downloadHubModel(with downloader: HubModelDownloader) async throws -> LocalModel {
        Logger.model.infoFile("downloading \(downloader.repository) from \(downloader.hub.source.rawValue)")
        let model = try await downloader.run()
        Logger.model.infoFile("installed \(downloader.repository) as \(model.id)")
        localModels.send(scanLocalModels())
        signalSharedFilesForLocalModelChange()
        return model
    }
}
