import Foundation

/// What earlier launches left in the folder for temporary files. It goes in two steps: set aside at once, then deleted in the
/// background, so that the deletion never meets what this launch puts there.
enum DisposableResources {
    static func setAside(_ folder: URL = disposableResourcesDir) {
        guard FileManager.default.fileExists(atPath: folder.path) else { return }
        let aside = folder.deletingLastPathComponent().appendingPathComponent("\(folder.lastPathComponent)-\(UUID().uuidString)")
        do { try FileManager.default.moveItem(at: folder, to: aside) } catch {
            Logger.app.errorFile("old temporary files stay until the next launch: \(error.logCode)")
        }
    }

    static func removeSetAside(_ folder: URL = disposableResourcesDir) {
        let parent = folder.deletingLastPathComponent()
        // The other name was used for exported models, which are large.
        for name in (try? FileManager.default.contentsOfDirectory(atPath: parent.path)) ?? []
            where name.hasPrefix(folder.lastPathComponent + "-") || name == "DisposeableResources"
        {
            try? FileManager.default.removeItem(at: parent.appendingPathComponent(name))
        }
    }
}
