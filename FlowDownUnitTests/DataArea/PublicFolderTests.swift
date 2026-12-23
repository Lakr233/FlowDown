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
    func `nothing goes to iCloud Drive unless iCloud is there and sync is on`() {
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

    // MARK: Renaming to the app's language

    @Test(arguments: [("导出", "Exports"), ("Exports", "匯出"), ("エクスポート", "Exporte")])
    func `the local folder is renamed to the app's language with everything in it`(old: String, new: String) throws {
        let local = try Self.seededLocalRoot()
        defer { try? FileManager.default.removeItem(at: local) }
        let sub = local.appendingPathComponent(old, isDirectory: true).appendingPathComponent("Sub", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try Data("a".utf8).write(to: sub.appendingPathComponent("a.md"))
        let before = try Self.listing(local)

        let renamed = try #require(try PublicFolder.renameToAppLanguage(.exports, in: local, preferredName: new))
        #expect(renamed.lastPathComponent == new)
        let expected = Dictionary(uniqueKeysWithValues: before.map { path, data in
            (path.hasPrefix("/\(old)") ? "/\(new)" + path.dropFirst(old.count + 1) : path, data)
        })
        #expect(try Self.listing(local) == expected)
        // Already right: nothing more to do.
        #expect(try PublicFolder.renameToAppLanguage(.exports, in: local, preferredName: new) == nil)
        #expect(try Self.listing(local) == expected)
    }

    @Test(arguments: ["two folders of the kind", "a folder with the new name", "a file with the new name", "the new name in other letters", "only the other kind", "a file with an old name"])
    func `the local folder keeps its name when anything is in the way`(situation: String) throws {
        let local = try Self.seededLocalRoot()
        defer { try? FileManager.default.removeItem(at: local) }
        func makeFolder(_ name: String) throws {
            let folder = local.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(name.utf8).write(to: folder.appendingPathComponent("a.md"))
        }
        switch situation {
        case "two folders of the kind":
            try makeFolder("导出")
            try makeFolder("Exporte")
        case "a folder with the new name":
            try makeFolder("导出")
            try makeFolder("Exports")
        case "a file with the new name":
            try makeFolder("导出")
            try Data("mine".utf8).write(to: local.appendingPathComponent("Exports"))
        case "the new name in other letters":
            try makeFolder("exports")
        case "only the other kind":
            try makeFolder("生成的图片")
        default:
            try Data("mine".utf8).write(to: local.appendingPathComponent("导出"))
        }
        let before = try Self.listing(local)
        #expect(try PublicFolder.renameToAppLanguage(.exports, in: local, preferredName: "Exports") == nil)
        #expect(try Self.listing(local) == before)
    }

    @Test
    func `only the local folders are renamed at launch and those in iCloud Drive keep their names`() throws {
        let local = try Self.temporaryFolder()
        let documents = try Self.temporaryFolder()
        defer { for url in [local, documents] { try? FileManager.default.removeItem(at: url) } }
        for root in [local, documents] {
            for (kind, name) in [(PublicFolder.Kind.exports, "エクスポート"), (.generatedImages, "生成された画像")] {
                let folder = try PublicFolder.folder(kind, in: root, preferredName: name)
                try Data(name.utf8).write(to: folder.appendingPathComponent("a.txt"))
            }
        }
        let iCloudBefore = try Self.listing(documents)

        let folders = PublicFolder.prepareFolders(local: local, in: [local, documents])
        let exports = PublicFolder.Kind.exports.localizedName
        let images = PublicFolder.Kind.generatedImages.localizedName
        #expect(folders.map(\.lastPathComponent) == [exports, "エクスポート", images, "生成された画像"])
        #expect(try Self.listing(local) == [
            "/\(exports)": Data(), "/\(exports)/a.txt": Data("エクスポート".utf8),
            "/\(images)": Data(), "/\(images)/a.txt": Data("生成された画像".utf8),
        ])
        #expect(try Self.listing(documents) == iCloudBefore)
    }

    // MARK: Local folder and iCloud Drive

    /// A local Files folder as a user has it: an old backup folder and a file of their own already there.
    static func seededLocalRoot() throws -> URL {
        let local = try temporaryFolder()
        let backup = local.appendingPathComponent("backup-20261201-1030", isDirectory: true)
        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
        try Data("backup".utf8).write(to: backup.appendingPathComponent("data.json"))
        try Data("mine".utf8).write(to: local.appendingPathComponent("notes.txt"))
        return local
    }

    static func listing(_ folder: URL) throws -> [String: Data] {
        var result: [String: Data] = [:]
        let enumerator = try #require(FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isDirectoryKey]))
        for case let url as URL in enumerator {
            let base = folder.standardizedFileURL.resolvingSymlinksInPath().path
            let relative = String(url.standardizedFileURL.resolvingSymlinksInPath().path.dropFirst(base.count))
            let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            result[relative] = isDirectory ? Data() : try Data(contentsOf: url)
        }
        return result
    }

    @Test
    func `iPhone and iPad have the local Files folder and a Mac does not`() {
        #if targetEnvironment(macCatalyst)
            #expect(!PublicFolder.hasLocalFolder)
            #expect(PublicFolder.localRootURL() == nil)
        #else
            #expect(PublicFolder.hasLocalFolder)
            #expect(PublicFolder.savesAnything)
            // The local folder is the FlowDown location of the Files app (nil only without the App Group container).
            if let expected = SharedFiles.folderURL() {
                #expect(PublicFolder.localRootURL()?.standardizedFileURL == expected.standardizedFileURL)
            }
        #endif
    }

    @Test(arguments: [(true, true), (true, false), (false, true), (false, false)])
    func `the local folder is always a place and iCloud Drive only when on`(signedIn: Bool, sync: Bool) {
        let local = URL(fileURLWithPath: "/tmp/PublicFolderTests/local", isDirectory: true)
        let container = URL(fileURLWithPath: "/tmp/PublicFolderTests/container", isDirectory: true)
        let documents = PublicFolder.documentsURL(in: container)
        let iOS = PublicFolder.roots(local: local, iCloudContainer: container, iCloudSignedIn: signedIn, syncEnabled: sync)
        let mac = PublicFolder.roots(local: nil, iCloudContainer: container, iCloudSignedIn: signedIn, syncEnabled: sync)
        if signedIn, sync {
            #expect(iOS == [local, documents])
            #expect(mac == [documents])
        } else {
            #expect(iOS == [local])
            #expect(mac.isEmpty)
        }
        // No container (iCloud Drive off for the app): the local folder only.
        #expect(PublicFolder.roots(local: local, iCloudContainer: nil, iCloudSignedIn: true, syncEnabled: true) == [local])
    }

    @Test
    func `both folders are made in the local folder and what is there stays untouched`() throws {
        let local = try Self.seededLocalRoot()
        defer { try? FileManager.default.removeItem(at: local) }
        let before = try Self.listing(local)

        let made = PublicFolder.folders(.exports, in: [local]) + PublicFolder.folders(.generatedImages, in: [local])
        #expect(made.map(\.lastPathComponent) == [PublicFolder.Kind.exports.localizedName, PublicFolder.Kind.generatedImages.localizedName])
        for folder in made {
            var isDirectory: ObjCBool = false
            #expect(FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory) && isDirectory.boolValue)
        }
        let after = try Self.listing(local)
        for (path, data) in before {
            #expect(after[path] == data, "\(path) changed")
        }
        #expect(after.count == before.count + 2)
    }

    @Test(arguments: [false, true])
    func `an export goes into the local folder always and into iCloud Drive too when on`(iCloudOn: Bool) throws {
        let local = try Self.seededLocalRoot()
        let container = try Self.temporaryFolder()
        let source = try Self.temporaryFolder()
        defer { for url in [local, container, source] { try? FileManager.default.removeItem(at: url) } }
        let before = try Self.listing(local)
        let item = source.appendingPathComponent("Conversation.md")
        try Data("# Hello".utf8).write(to: item)

        let roots = PublicFolder.roots(local: local, iCloudContainer: container, iCloudSignedIn: iCloudOn, syncEnabled: true)
        let written = PublicFolder.saveExport([item], into: roots)

        let localCopy = local.appendingPathComponent(PublicFolder.Kind.exports.localizedName).appendingPathComponent("Conversation.md")
        let cloudCopy = PublicFolder.documentsURL(in: container)
            .appendingPathComponent(PublicFolder.Kind.exports.localizedName).appendingPathComponent("Conversation.md")
        #expect(try Data(contentsOf: localCopy) == Data("# Hello".utf8))
        #expect(FileManager.default.fileExists(atPath: cloudCopy.path) == iCloudOn)
        if iCloudOn { #expect(try Data(contentsOf: cloudCopy) == Data("# Hello".utf8)) }
        #expect(written.count == (iCloudOn ? 2 : 1))
        #expect(Set(written.map(\.lastPathComponent)) == ["Conversation.md"])
        #expect(FileManager.default.fileExists(atPath: item.path))
        let after = try Self.listing(local)
        for (path, data) in before {
            #expect(after[path] == data, "\(path) changed")
        }
    }

    @Test
    func `a copy gets the same name in both places even when one already has that name`() throws {
        let local = try Self.temporaryFolder()
        let container = try Self.temporaryFolder()
        defer { for url in [local, container] { try? FileManager.default.removeItem(at: url) } }
        let roots = PublicFolder.roots(local: local, iCloudContainer: container, iCloudSignedIn: true, syncEnabled: true)
        // Only the iCloud Drive copy is there (the user deleted the local one, which does not reach iCloud Drive).
        let cloudExports = try PublicFolder.folder(.exports, in: roots[1])
        try Data("old".utf8).write(to: cloudExports.appendingPathComponent("Chat.md"))
        let source = try Self.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: source) }
        let staged = source.appendingPathComponent("Chat.md")
        try Data("new".utf8).write(to: staged)

        let written = PublicFolder.saveExport([staged], into: roots)
        #expect(written.map(\.lastPathComponent) == ["Chat 2.md", "Chat 2.md"])
        #expect(try Data(contentsOf: cloudExports.appendingPathComponent("Chat.md")) == Data("old".utf8))
        #expect(PublicFolder.uniqueName(for: "a.png", in: [local, container]) { _ in false } == "a.png")
    }

    @Test(arguments: [false, true])
    func `a generated image goes into the local folder always and into iCloud Drive too when on`(iCloudOn: Bool) throws {
        let local = try Self.seededLocalRoot()
        let container = try Self.temporaryFolder()
        defer { for url in [local, container] { try? FileManager.default.removeItem(at: url) } }
        let before = try Self.listing(local)
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3])
        let date = Date(timeIntervalSince1970: 1_798_000_000)
        let name = PublicFolder.imageFileName(date: date, pathExtension: "png")

        let roots = PublicFolder.roots(local: local, iCloudContainer: container, iCloudSignedIn: true, syncEnabled: iCloudOn)
        let written = PublicFolder.saveGeneratedImage(png, date: date, into: roots)

        let localCopy = local.appendingPathComponent(PublicFolder.Kind.generatedImages.localizedName).appendingPathComponent(name)
        let cloudCopy = PublicFolder.documentsURL(in: container)
            .appendingPathComponent(PublicFolder.Kind.generatedImages.localizedName).appendingPathComponent(name)
        #expect(try Data(contentsOf: localCopy) == png)
        #expect(FileManager.default.fileExists(atPath: cloudCopy.path) == iCloudOn)
        #expect(written.count == (iCloudOn ? 2 : 1))
        let after = try Self.listing(local)
        for (path, data) in before {
            #expect(after[path] == data, "\(path) changed")
        }
    }

    @Test
    func `a Mac without iCloud saves nothing and with iCloud only into iCloud Drive`() throws {
        let container = try Self.temporaryFolder()
        let source = try Self.temporaryFolder()
        defer { for url in [container, source] { try? FileManager.default.removeItem(at: url) } }
        let item = source.appendingPathComponent("Export.txt")
        try Data("x".utf8).write(to: item)

        let off = PublicFolder.roots(local: nil, iCloudContainer: container, iCloudSignedIn: true, syncEnabled: false)
        #expect(PublicFolder.saveExport([item], into: off).isEmpty)
        #expect(PublicFolder.saveGeneratedImage(Data([0xFF, 0xD8, 0xFF, 0xE0]), date: Date(), into: off).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: container.path).isEmpty)

        let on = PublicFolder.roots(local: nil, iCloudContainer: container, iCloudSignedIn: true, syncEnabled: true)
        let written = PublicFolder.saveExport([item], into: on)
        #expect(written.count == 1)
        #expect(written.allSatisfy { Self.isInside($0, PublicFolder.documentsURL(in: container)) })
    }

    @Test
    func `bytes that are not an image are not saved`() throws {
        let local = try Self.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: local) }
        #expect(PublicFolder.saveGeneratedImage(Data("hello".utf8), date: Date(), into: [local]).isEmpty)
        #expect(PublicFolder.saveGeneratedImage(Data(), date: Date(), into: [local]).isEmpty)
    }
}
