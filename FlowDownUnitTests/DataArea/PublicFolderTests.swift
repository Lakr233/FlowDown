import Foundation
@preconcurrency @testable import FlowDown
@testable import Storage
import Testing

/// The public iCloud Drive folder (`PublicFolder`): only `<container>/Documents`, holding Exports and Generated Images;
/// the data area (`<container>/FlowDown/`) stays outside it.
struct PublicFolderTests {
    static func temporaryFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("PublicFolderTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func isInside(_ url: URL, _ folder: URL) -> Bool {
        let path = url.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        let base = folder.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        return path.count >= base.count && Array(path.prefix(base.count)) == base
    }

    // MARK: The data area is not public

    @Test(arguments: [false, true])
    func `the iCloud data area is outside the public Documents folder`(isDebug: Bool) throws {
        let container = URL(fileURLWithPath: "/private/var/mobile/Library/Mobile Documents/iCloud~wiki~qaq~flow~sync", isDirectory: true)
        let environment = DataAreaEnvironment(ubiquityContainer: container, ubiquityIdentityToken: Data("token".utf8), syncEnabled: true, isDebug: isDebug)
        let directories = LocalDirectories(applicationSupport: URL(fileURLWithPath: "/tmp/PublicFolderTests/Application Support", isDirectory: true))
        let area = DataAreaChooser.choose(environment, directories: directories)
        let documents = PublicFolder.documentsURL(in: container)

        #expect(area.kind == .iCloud)
        #expect(Self.isInside(area.rootURL, container))
        #expect(!Self.isInside(area.rootURL, documents))
        #expect(!Self.isInside(documents, area.rootURL))
        #expect(documents.lastPathComponent == "Documents")
        #expect(documents.deletingLastPathComponent().standardizedFileURL == container.standardizedFileURL)
    }

    @Test
    func `the local data area is outside the public Documents folder`() throws {
        let container = URL(fileURLWithPath: "/tmp/PublicFolderTests/container", isDirectory: true)
        let environment = DataAreaEnvironment(ubiquityContainer: container, ubiquityIdentityToken: Data("token".utf8), syncEnabled: false, isDebug: false)
        let directories = LocalDirectories(applicationSupport: URL(fileURLWithPath: "/tmp/PublicFolderTests/Application Support", isDirectory: true))
        let area = DataAreaChooser.choose(environment, directories: directories)
        #expect(!Self.isInside(area.rootURL, PublicFolder.documentsURL(in: container)))
    }

    // MARK: Info.plist

    /// Xcode does not expand build settings in dictionary keys, so the container id is written out in the Info plists;
    /// this keeps it the same as the sync container the app uses (`CLOUDKIT_SYNC_CONTAINER_IDENTIFIER`).
    @Test
    func `the Info plist makes the sync container's Documents public`() throws {
        let containers = try #require(Bundle.main.object(forInfoDictionaryKey: "NSUbiquitousContainers") as? [String: Any])
        #expect(Array(containers.keys) == [CloudKitConfig.containerIdentifier])
        let entry = try #require(containers[CloudKitConfig.containerIdentifier] as? [String: Any])
        #expect(entry["NSUbiquitousContainerIsDocumentScopePublic"] as? Bool == true)
        #expect(entry["NSUbiquitousContainerName"] as? String == "FlowDown")
        #expect(entry["NSUbiquitousContainerSupportedFolderLevels"] as? String == "Any")
    }

    // MARK: When

    @Test
    func `nothing goes to the public folder unless iCloud is there and sync is on`() {
        #expect(PublicFolder.isEnabled(iCloudSignedIn: true, syncEnabled: true))
        #expect(!PublicFolder.isEnabled(iCloudSignedIn: true, syncEnabled: false))
        #expect(!PublicFolder.isEnabled(iCloudSignedIn: false, syncEnabled: true))
        #expect(!PublicFolder.isEnabled(iCloudSignedIn: false, syncEnabled: false))
    }

    @Test
    func `exports keep a public copy, shares and local model packages do not`() {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("PublicFolderTests-\(UUID().uuidString).txt")
        let export = DisposableExporter(deletableItem: file)
        #expect(export.savesPublicCopy(mode: .file))
        #expect(!export.savesPublicCopy(mode: .text))
        let several = DisposableExporter(deletableItems: [file])
        #expect(several.savesPublicCopy(mode: .file))
        let localModel = DisposableExporter(deletableItem: file, title: "Export Model", keepsPublicCopy: false)
        #expect(!localModel.savesPublicCopy(mode: .file))
        #expect(!localModel.savesPublicCopy(mode: .text))
    }

    // MARK: Names

    @Test
    func `generated images are named by date and time`() {
        let date = Date(timeIntervalSince1970: 1_797_907_450) // 2026-12-22 02:44:10 UTC
        let name = PublicFolder.imageFileName(date: date, pathExtension: "png", timeZone: TimeZone(identifier: "UTC")!)
        #expect(name == "2026-12-22 02-44-10.png")
        #expect(!name.contains("\u{00B7}"))
    }

    @Test
    func `a name already taken gets a number`() {
        let folder = URL(fileURLWithPath: "/tmp/folder", isDirectory: true)
        var taken: Set<String> = []
        func next(_ name: String) -> String {
            let url = PublicFolder.uniqueURL(for: name, in: folder) { taken.contains($0.lastPathComponent) }
            taken.insert(url.lastPathComponent)
            return url.lastPathComponent
        }
        #expect(next("2026-12-22 02-44-10.png") == "2026-12-22 02-44-10.png")
        #expect(next("2026-12-22 02-44-10.png") == "2026-12-22 02-44-10 2.png")
        #expect(next("2026-12-22 02-44-10.png") == "2026-12-22 02-44-10 3.png")
        #expect(next("Exported") == "Exported")
        #expect(next("Exported") == "Exported 2")
        #expect(next("Model.fdmodel") == "Model.fdmodel")
        #expect(next("Model.fdmodel") == "Model 2.fdmodel")
    }

    @Test
    func `image bytes give their extension`() {
        #expect(PublicFolder.imagePathExtension(of: Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])) == "png")
        #expect(PublicFolder.imagePathExtension(of: Data([0xFF, 0xD8, 0xFF, 0xE0])) == "jpg")
        #expect(PublicFolder.imagePathExtension(of: Data("GIF89a".utf8)) == "gif")
        #expect(PublicFolder.imagePathExtension(of: Data("RIFF\0\0\0\0WEBPVP8 ".utf8)) == "webp")
        #expect(PublicFolder.imagePathExtension(of: Data("\0\0\0\u{18}ftypheic".utf8)) == "heic")
        #expect(PublicFolder.imagePathExtension(of: Data("hello".utf8)) == nil)
    }

    @Test
    func `folder names come from the string catalog in every shipped language`() {
        let exports = PublicFolder.Kind.exports.knownNames()
        let images = PublicFolder.Kind.generatedImages.knownNames()
        #expect(exports.isSuperset(of: ["Exports", "导出", "匯出", "エクスポート", "내보내기", "Exporte", "Exportaciones"]))
        #expect(images.isSuperset(of: ["Generated Images", "生成的图片", "生成的圖片", "生成された画像", "생성된 이미지", "Generierte Bilder", "Imágenes generadas", "Images générées"]))
        #expect(exports.isDisjoint(with: images))
        #expect(PublicFolder.Kind.exports.knownNames().contains(PublicFolder.Kind.exports.localizedName))
        for name in exports.union(images) {
            #expect(!name.contains("\u{00B7}") && !name.isEmpty && !name.contains("/"))
        }
    }

    // MARK: Folders

    @Test
    func `the folders are made once and reused under any language's name`() throws {
        let documents = try Self.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: documents) }

        let exports = try PublicFolder.folder(.exports, in: documents, preferredName: "导出")
        let images = try PublicFolder.folder(.generatedImages, in: documents, preferredName: "生成的图片")
        #expect(exports.lastPathComponent == "导出")
        #expect(images.lastPathComponent == "生成的图片")

        // The language changed: the folders already there are used, none added.
        let exportsAgain = try PublicFolder.folder(.exports, in: documents, preferredName: "Exports")
        let imagesAgain = try PublicFolder.folder(.generatedImages, in: documents, preferredName: "Generierte Bilder")
        #expect(exportsAgain.lastPathComponent == "导出")
        #expect(imagesAgain.lastPathComponent == "生成的图片")
        let names = try FileManager.default.contentsOfDirectory(atPath: documents.path).sorted()
        #expect(names == ["导出", "生成的图片"].sorted())
    }

    @Test
    func `a file under a folder's name is not taken for the folder`() throws {
        let documents = try Self.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: documents) }
        try Data().write(to: documents.appendingPathComponent("Exports"))
        #expect(throws: (any Error).self) { try PublicFolder.folder(.exports, in: documents, preferredName: "Exports") }
        // The other folder is unaffected.
        #expect(try PublicFolder.folder(.generatedImages, in: documents, preferredName: "Generated Images").lastPathComponent == "Generated Images")
    }

    @Test
    func `copies and writes never replace what is there`() throws {
        let documents = try Self.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: documents) }
        let images = try PublicFolder.folder(.generatedImages, in: documents, preferredName: "Generated Images")
        let name = "2026-12-22 02-44-10.png"
        let first = try PublicFolder.write(Data([1]), named: name, into: images)
        let second = try PublicFolder.write(Data([2]), named: name, into: images)
        #expect(first.lastPathComponent == name)
        #expect(second.lastPathComponent == "2026-12-22 02-44-10 2.png")
        #expect(try Data(contentsOf: first) == Data([1]))
        #expect(try Data(contentsOf: second) == Data([2]))

        let source = documents.appendingPathComponent("source.md")
        try Data("hello".utf8).write(to: source)
        let exports = try PublicFolder.folder(.exports, in: documents, preferredName: "Exports")
        let a = try PublicFolder.copy(source, named: "Exported.md", into: exports)
        let b = try PublicFolder.copy(source, named: "Exported.md", into: exports)
        #expect(a.lastPathComponent == "Exported.md")
        #expect(b.lastPathComponent == "Exported 2.md")
        #expect(FileManager.default.fileExists(atPath: source.path))
    }
}
