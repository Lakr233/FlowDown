import Foundation
@preconcurrency @testable import FlowDown
@testable import Storage
import Testing

/// The empty Exports and Generated Images folders that go at launch (`LeftoverFolders`), and what must never go with them.
struct LeftoverFoldersTests {
    private static let fm = FileManager.default

    /// Runs `body` with a `Documents` folder of its own, beside a data area.
    private static func withDocuments(_ body: (URL) throws -> Void) throws {
        let container = fm.temporaryDirectory.appendingPathComponent("LeftoverFoldersTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: container) }
        let documents = LeftoverFolders.documentsURL(in: container)
        try fm.createDirectory(at: documents, withIntermediateDirectories: true)
        try fm.createDirectory(at: container.appendingPathComponent("FlowDown"), withIntermediateDirectories: true)
        try body(documents)
        #expect(try fm.contentsOfDirectory(atPath: container.path).sorted() == ["Documents", "FlowDown"])
    }

    private static func makeFolder(_ name: String, in documents: URL) throws -> URL {
        let folder = documents.appendingPathComponent(name, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        return folder
    }

    @Test
    func `an empty folder goes in any language, and Documents stays, empty as it is then`() throws {
        try Self.withDocuments { documents in
            for name in LeftoverFolders.names { _ = try Self.makeFolder(name, in: documents) }
            #expect(LeftoverFolders.names == [
                "Exports", "Generated Images",
                "Exporte", "Generierte Bilder",
                "Exportaciones", "Imágenes generadas",
                "Images générées",
                "エクスポート", "生成された画像",
                "내보내기", "생성된 이미지",
                "导出", "生成的图片",
                "匯出", "生成的圖片",
            ])
            #expect(LeftoverFolders.names.allSatisfy { LeftoverFolders.folder(named: $0, in: documents)?.path == documents.path + "/" + $0 })
            for name in ["", ".", "..", "Documents", "FlowDown", "../FlowDown", "Exports/..", "My Exports"] {
                #expect(!LeftoverFolders.names.contains(name) && LeftoverFolders.folder(named: name, in: documents) == nil)
            }
            #expect(LeftoverFolders.removeEmpty(in: documents) == LeftoverFolders.names)
            #expect(try Self.fm.contentsOfDirectory(atPath: documents.path).isEmpty)
            #expect(LeftoverFolders.removeEmpty(in: documents).isEmpty)
            #expect(Self.fm.fileExists(atPath: documents.path))
        }
    }

    @Test
    func `Documents is not made where there is none`() throws {
        try Self.withDocuments { documents in
            try Self.fm.removeItem(at: documents)
            #expect(LeftoverFolders.removeEmpty(in: documents).isEmpty)
            #expect(!Self.fm.fileExists(atPath: documents.path))
            try Self.fm.createDirectory(at: documents, withIntermediateDirectories: false)
        }
    }

    /// `rmdir` alone would delete the `._` file on a Mac.
    @Test(arguments: ["a.png", ".DS_Store", ".hidden", ".a.png.icloud", "._a.png", "folder"])
    func `a folder with anything in it stays`(content: String) throws {
        try Self.withDocuments { documents in
            let folder = try Self.makeFolder("导出", in: documents)
            let inside = folder.appendingPathComponent(content)
            if content == "folder" { _ = try Self.makeFolder(content, in: folder) } else { try Data("mine".utf8).write(to: inside) }
            #expect(LeftoverFolders.removeEmpty(in: documents).isEmpty)
            #expect(access(inside.path, F_OK) == 0)
        }
    }

    @Test
    func `anything else in Documents stays`() throws {
        try Self.withDocuments { documents in
            let other = try Self.makeFolder("My Exports", in: documents)
            try Data().write(to: documents.appendingPathComponent("Exports"))
            try Self.fm.createSymbolicLink(at: documents.appendingPathComponent("生成的图片"), withDestinationURL: other)
            _ = try Self.makeFolder("Exports", in: other)
            #expect(LeftoverFolders.removeEmpty(in: documents).isEmpty)
            #expect(try Self.fm.contentsOfDirectory(atPath: documents.path).sorted() == ["Exports", "My Exports", "生成的图片"])
            #expect(try Self.fm.contentsOfDirectory(atPath: other.path) == ["Exports"])
            // Nor through a link in the place of Documents.
            let link = documents.appendingPathComponent("link")
            try Self.fm.createSymbolicLink(at: link, withDestinationURL: other)
            #expect(LeftoverFolders.removeEmpty(in: link).isEmpty)
            #expect(try Self.fm.contentsOfDirectory(atPath: other.path) == ["Exports"])
        }
    }

    // MARK: iCloud Drive

    @Test
    func `a folder iCloud may still have files for stays`() throws {
        let now = Date()
        let old = now.addingTimeInterval(-LeftoverFolders.CloudState.settlingTime)
        let settled = LeftoverFolders.CloudState(
            isInCloud: true, isDataless: false, downloadingStatus: .current, isDownloading: false, hasConflicts: false, added: old,
        )
        #expect(settled.isSettled(now: now))
        let changes: [(String, (inout LeftoverFolders.CloudState) -> Void)] = [
            ("not in iCloud", { $0.isInCloud = false }),
            ("contents not asked for yet", { $0.isDataless = true }),
            ("not downloaded", { $0.downloadingStatus = .notDownloaded }),
            ("a newer version in iCloud", { $0.downloadingStatus = .downloaded }),
            ("status not known", { $0.downloadingStatus = nil }),
            ("downloading", { $0.isDownloading = true }),
            ("conflicts", { $0.hasConflicts = true }),
            ("on this device since a moment ago", { $0.added = old.addingTimeInterval(1) }),
            ("added in the future", { $0.added = now.addingTimeInterval(60) }),
            ("date not known", { $0.added = nil }),
        ]
        for (name, change) in changes {
            var state = settled
            change(&state)
            #expect(!state.isSettled(now: now), "\(name)")
        }

        try Self.withDocuments { documents in
            let folder = try Self.makeFolder("Exports", in: documents)
            // A folder the system does not report as one of iCloud's says nothing.
            #expect(!LeftoverFolders.CloudState(of: folder).isSettled())
            #expect(LeftoverFolders.removeEmpty(in: documents, mayGo: { _ in false }).isEmpty)
            #expect(Self.fm.fileExists(atPath: folder.path))
        }
    }

    // MARK: The data area is not in Documents

    static func isInside(_ url: URL, _ folder: URL) -> Bool {
        let path = url.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        let base = folder.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        return path.count >= base.count && Array(path.prefix(base.count)) == base
    }

    @Test(arguments: [false, true])
    func `the iCloud data area is outside Documents`(isDebug: Bool) throws {
        let container = URL(fileURLWithPath: "/private/var/mobile/Library/Mobile Documents/iCloud~wiki~qaq~flow~sync", isDirectory: true)
        let environment = DataAreaEnvironment(ubiquityContainer: container, ubiquityIdentityToken: Data("token".utf8), syncEnabled: true, isDebug: isDebug)
        let directories = LocalDirectories(applicationSupport: URL(fileURLWithPath: "/tmp/LeftoverFoldersTests/Application Support", isDirectory: true))
        let area = DataAreaChooser.choose(environment, directories: directories)
        let documents = LeftoverFolders.documentsURL(in: container)

        #expect(area.kind == .iCloud)
        #expect(Self.isInside(area.rootURL, container))
        #expect(!Self.isInside(area.rootURL, documents))
        #expect(!Self.isInside(documents, area.rootURL))
        #expect(documents.lastPathComponent == "Documents")
        #expect(documents.deletingLastPathComponent().standardizedFileURL == container.standardizedFileURL)
    }

    @Test
    func `the local data area is outside Documents`() throws {
        let container = URL(fileURLWithPath: "/tmp/LeftoverFoldersTests/container", isDirectory: true)
        let environment = DataAreaEnvironment(ubiquityContainer: container, ubiquityIdentityToken: Data("token".utf8), syncEnabled: false, isDebug: false)
        let directories = LocalDirectories(applicationSupport: URL(fileURLWithPath: "/tmp/LeftoverFoldersTests/Application Support", isDirectory: true))
        let area = DataAreaChooser.choose(environment, directories: directories)
        #expect(!Self.isInside(area.rootURL, LeftoverFolders.documentsURL(in: container)))
    }

    // MARK: Info.plist

    /// Xcode does not expand build settings in dictionary keys, so the container id is written out in the Info plists;
    /// this keeps it the same as the sync container the app uses (`CLOUDKIT_SYNC_CONTAINER_IDENTIFIER`).
    /// Not public, and written out as `false`: deleting the FlowDown folder that iCloud Drive showed deleted the synced
    /// conversations too.
    @Test
    func `the Info plist hides the sync container's Documents`() throws {
        let containers = try #require(Bundle.main.object(forInfoDictionaryKey: "NSUbiquitousContainers") as? [String: Any])
        #expect(Array(containers.keys) == [CloudKitConfig.containerIdentifier])
        let entry = try #require(containers[CloudKitConfig.containerIdentifier] as? [String: Any])
        #expect(entry["NSUbiquitousContainerIsDocumentScopePublic"] as? Bool == false)
        #expect(entry["NSUbiquitousContainerName"] as? String == "FlowDown")
        #expect(entry["NSUbiquitousContainerSupportedFolderLevels"] as? String == "Any")
    }
}
