import Foundation
import Storage

/// Versions up to 6.0.6 kept a copy of every export and every generated image in two folders, Exports and Generated
/// Images: in the FlowDown location of the Files app on iPhone and iPad, and in `<iCloud container>/Documents` in iCloud
/// Drive on a Mac. Nothing is put there any more. At launch the folders are removed when they are empty; one with
/// anything in it stays as it is.
///
/// This is next to people's data in iCloud, so a folder goes with `rmdir` only, which fails on one that is not empty.
enum LeftoverFolders {
    /// The names the folders got, in every language of the app. Written out: a translation changed later must not
    /// change which folders are looked for.
    static let names = [
        "Exports", "Generated Images", // English
        "Exporte", "Generierte Bilder", // German
        "Exportaciones", "Imágenes generadas", // Spanish
        "Images générées", // French (Exports as in English)
        "\u{30A8}\u{30AF}\u{30B9}\u{30DD}\u{30FC}\u{30C8}", "\u{751F}\u{6210}\u{3055}\u{308C}\u{305F}\u{753B}\u{50CF}", // Japanese
        "\u{B0B4}\u{BCF4}\u{B0B4}\u{AE30}", "\u{C0DD}\u{C131}\u{B41C} \u{C774}\u{BBF8}\u{C9C0}", // Korean
        "\u{5BFC}\u{51FA}", "\u{751F}\u{6210}\u{7684}\u{56FE}\u{7247}", // Simplified Chinese
        "\u{532F}\u{51FA}", "\u{751F}\u{6210}\u{7684}\u{5716}\u{7247}", // Traditional Chinese
    ]

    static func removeAtLaunch() {
        DispatchQueue.global(qos: .utility).async {
            #if targetEnvironment(macCatalyst)
                // The container is asked for only when the app uses it already: asking sets it up.
                guard FileManager.default.ubiquityIdentityToken != nil, SyncSettings.isSyncEnabled,
                      let container = FileManager.default.url(forUbiquityContainerIdentifier: CloudKitConfig.containerIdentifier)
                else { return }
                removeEmpty(in: documentsURL(in: container)) { folder in
                    let state = CloudState(of: folder)
                    let isSettled = state.isSettled()
                    if !isSettled { Logger.app.infoFile("[LeftoverFolders] an empty folder in iCloud Drive stays for now: \(state)") }
                    return isSettled
                }
            #else
                // Not in iCloud Drive: iOS does not say whether a folder there is empty or its files have not arrived yet.
                guard let folder = SharedFiles.folderURL() else { return }
                let removed = removeEmpty(in: folder)
                if !removed.isEmpty { SharedFilesDomain.signalChanges(inFolders: [""] + removed) }
            #endif
        }
    }

    /// Where the folders are in the container. The data area is beside it.
    static func documentsURL(in container: URL) -> URL {
        container.appendingPathComponent("Documents", isDirectory: true)
    }

    /// Removes the empty folders with one of `names` directly in `root`, unless `mayGo` says no, and returns their names.
    /// Never `root` itself, empty or not: when the `Documents` of an iCloud container is deleted, the system deletes the
    /// rest of the container with it, and that is every conversation.
    @discardableResult
    static func removeEmpty(in root: URL, mayGo: (URL) -> Bool = { _ in true }) -> [String] {
        // A folder whose contents would have to be downloaded first cannot be read this way, and stays.
        DataAreaItems.withoutMaterializing {
            guard isFolder(root.path) else { return [] }
            return names.filter { name in
                guard let folder = Self.folder(named: name, in: root), isFolder(folder.path), isEmpty(folder.path), mayGo(folder) else { return false }
                // By its own path, not the one handed in: that follows a folder moved or renamed meanwhile.
                let status: Int32? = try? DataAreaFiles.writing(folder, options: .forDeleting) { _ in isEmpty(folder.path) ? rmdir(folder.path) : -1 }
                guard status == 0 else { return false }
                Logger.app.infoFile("[LeftoverFolders] removed an empty folder")
                return true
            }
        }
    }

    /// The only folders that may go: one of `names`, directly in `root`. Nil for everything else, `root` included.
    static func folder(named name: String, in root: URL) -> URL? {
        let folder = root.appendingPathComponent(name, isDirectory: true)
        guard names.contains(name), folder.lastPathComponent == name, folder.deletingLastPathComponent().path == root.path else { return nil }
        return folder
    }

    /// `lstat`: a symbolic link to a folder is not the folder.
    private static func isFolder(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
    }

    /// Asked besides `rmdir`, which on a Mac deletes `._` files together with the folder. `FileManager` does not list those.
    private static func isEmpty(_ path: String) -> Bool {
        guard let folder = opendir(path) else { return false }
        defer { closedir(folder) }
        while true {
            errno = 0
            guard let entry = readdir(folder) else { return errno == 0 }
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: MemoryLayout.size(ofValue: $0.pointee)) { String(cString: $0) }
            }
            guard name == "." || name == ".." else { return false }
        }
    }

    /// What the system says about a folder in iCloud Drive.
    struct CloudState {
        var isInCloud: Bool
        /// The system has not asked iCloud yet what is in the folder (`SF_DATALESS`).
        var isDataless: Bool
        var downloadingStatus: URLUbiquitousItemDownloadingStatus?
        var isDownloading: Bool
        var hasConflicts: Bool
        /// When the folder came to this device.
        var added: Date?

        /// How long a folder must have been on this device: iCloud lists what is in it bit by bit after a Mac is set up.
        static let settlingTime: TimeInterval = 3 * 24 * 60 * 60

        /// Whether the folder is as empty in iCloud as it is here, as far as the system tells. While its files have not
        /// arrived it looks empty too, and removing it could remove them for every device. What is not known counts as
        /// no, and the next launch asks again.
        func isSettled(now: Date = Date()) -> Bool {
            guard isInCloud, !isDataless, downloadingStatus == .current, !isDownloading, !hasConflicts, let added else { return false }
            return now.timeIntervalSince(added) >= Self.settlingTime
        }
    }
}

extension LeftoverFolders.CloudState {
    /// Reads nothing in the folder and downloads nothing.
    init(of folder: URL) {
        var info = stat()
        let values = try? folder.resourceValues(forKeys: [
            .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey, .ubiquitousItemIsDownloadingKey,
            .ubiquitousItemHasUnresolvedConflictsKey, .addedToDirectoryDateKey,
        ])
        self.init(
            isInCloud: values?.isUbiquitousItem == true,
            isDataless: lstat(folder.path, &info) != 0 || info.st_flags & UInt32(SF_DATALESS) != 0,
            downloadingStatus: values?.ubiquitousItemDownloadingStatus,
            isDownloading: values?.ubiquitousItemIsDownloading == true,
            hasConflicts: values?.ubiquitousItemHasUnresolvedConflicts == true,
            added: values?.addedToDirectoryDate,
        )
    }
}
