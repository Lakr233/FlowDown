import Storage
import UIKit

/// Local models that arrive as a file opened in Files or Finder, or by AirDrop.
extension MainController {
    private static var hasLookedForLeftovers = false

    /// Installs the package while a progress is shown that can be cancelled. Several come one after another.
    func importOpenedPackage(from url: URL) {
        MenuHost.sharedDropImportQueue.enqueue { [self] in
            // A launch opens the file before there is a window to show anything in.
            for _ in 0 ..< 50 where viewIfLoaded?.window == nil { try? await Task.sleep(for: .milliseconds(100)) }
            let result = await Indicator.cancellable(title: "Importing Model", on: self) { ModelManager.shared.importOpenedPackage(at: url, canceller: $0) }
            switch result {
            case let .success(model): queueBootMessage(text: "Successfully imported model \(model.modelDisplayName)")
            case .failure(is CancellationError): break
            case let .failure(error as LocalModelInstalledError): queueBootMessage(text: "\(error.localizedDescription)")
            case let .failure(error): queueBootMessage(text: "Failed to import model: \(error.localizedDescription)")
            }
        }
    }

    /// Once per launch: what an earlier one left in the inbox goes where the person sees it. Looks at once, before anything
    /// else can arrive there.
    func showLeftoverPackages(opening: [URL]) {
        guard !Self.hasLookedForLeftovers else { return }
        Self.hasLookedForLeftovers = true
        let packages = ModelManager.leftoverPackages(opening: opening)
        guard !packages.isEmpty else { return }
        Task {
            let names = await Task.detached(priority: .utility) {
                guard let folder = ModelManager.visibleFolder, (try? DataEraser.eraseIncomingOfClosedErase()) != nil else { return [String]() }
                return packages.filter { FileManager.default.fileExists(atPath: $0.path) }.compactMap { ModelManager.makeVisible($0, in: folder) }
            }.value
            for name in names { queueBootMessage(text: "\(LocalModelKeptError.text(fileName: name))") }
        }
    }
}
