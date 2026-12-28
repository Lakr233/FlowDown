import Combine
@preconcurrency @testable import FlowDown
import Foundation
import Storage
import Testing
import UIKit
import UniformTypeIdentifiers

/// Models as `.fdlm` packages: their names, the rename at launch, export, import, and what 5.x would do to them.
@Suite(.serialized, .globalAppState)
struct LocalModelPackageTests {
    private let fm = FileManager.default
    private let idA = "A1B2C3D4-0000-4000-8000-000000000001"
    private let idB = "B1B2C3D4-0000-4000-8000-000000000002"
    private let idC = "C1B2C3D4-0000-4000-8000-000000000003"

    private func withManager(namesPackages: Bool, _ body: (ModelManager) async throws -> Void) async throws {
        try await ModelTest.withIsolatedManager("LocalModelPackage", bootstrap: false, createDirs: true, gpu: true, namesPackages: namesPackages) { manager, _ in
            try await body(manager)
        }
    }

    /// The app started again on the same folders.
    private func relaunched(_ manager: ModelManager, namesPackages: Bool) -> ModelManager {
        let next = ModelManager(localModelDir: manager.localModelDir, localModelDownloadTempDir: manager.localModelDownloadTempDir, namesPackages: namesPackages)
        next.gpuSupportProvider = { true }
        next.localModels.send(next.scanLocalModels())
        return next
    }

    private func names(in directory: URL) throws -> [String] { try fm.contentsOfDirectory(atPath: directory.path).sorted() }

    /// Relative path -> bytes of every file. The first component, which a rename changes, is left out.
    private func contents(of folder: URL) throws -> [String: Data] {
        var result: [String: Data] = [:]
        for path in try fm.subpathsOfDirectory(atPath: folder.path) {
            var isDirectory: ObjCBool = false
            let url = folder.appendingPathComponent(path)
            _ = fm.fileExists(atPath: url.path, isDirectory: &isDirectory)
            result[path] = isDirectory.boolValue ? Data() : try Data(contentsOf: url)
        }
        return result
    }

    /// A model as a zip of the layout of 5.x and of 6.0 until now: `manifest` and `content` at the top.
    private func oldZip(of model: LocalModel, prefix: String = "", extra: [TestZip.Entry] = [], in directory: URL) throws -> URL {
        let url = directory.appendingPathComponent("\(UUID().uuidString).zip")
        try TestZip.write([
            .init(path: prefix + "manifest/info.plist", data: PropertyListEncoder().encode(model)),
            .init(path: prefix + "content/weights.bin", data: Data(repeating: 7, count: 11)),
        ] + extra, to: url)
        return url
    }

    // MARK: Names

    @Test(arguments: [
        ("mlx-community/Qwen3-4B-4bit", ["Qwen3-4B-4bit.fdlm", "Qwen3-4B-4bit (a1b2c3d4).fdlm"]),
        ("Qwen2.5 7B", ["Qwen2.5 7B.fdlm", "Qwen2.5 7B (a1b2c3d4).fdlm"]),
        ("org/..sub/a:b?.", ["sub_a_b_.fdlm", "sub_a_b_ (a1b2c3d4).fdlm"]),
        ("org/line\nbreak", ["line_break.fdlm", "line_break (a1b2c3d4).fdlm"]),
        ("", []),
        ("org/...", []),
    ] as [(String, [String])])
    func `a package is called after its model`(identifier: String, expected: [String]) {
        #expect(LocalModelFolders.packageNames(for: ModelTest.localModel(idA, identifier)) == expected)
    }

    @Test
    func `a long name stays a valid file name`() throws {
        let names = LocalModelFolders.packageNames(for: ModelTest.localModel(idA, "org/" + String(repeating: "模型👩‍👩‍👧", count: 60)))
        #expect(names.count == 2 && names.allSatisfy { $0.utf8.count <= 255 && LocalModel.isPackageName($0) })
        #expect(try #require(names.first).dropLast(5).last.map { "模型👩‍👩‍👧".contains($0) } == true)
        #expect(LocalModel.isPackageName("X.FDLM") && !LocalModel.isPackageName("fdlm") && !LocalModel.isPackageName(".fdlm") && !LocalModel.isPackageName("X.fdlm.zip"))
    }

    // MARK: The Rename at Launch

    @Test
    func `models still called after their identifier are named at launch and stay what they were`() async throws {
        try await withManager(namesPackages: false) { old in
            let root = old.localModelDir
            let a = try ModelTest.writeLocalModel(ModelTest.localModel(idA, "mlx-community/Qwen3-4B-4bit"), into: root, files: ["weights.bin": Data(repeating: 1, count: 5)])
            let b = try ModelTest.writeLocalModel(ModelTest.localModel(idB, "other/qwen3-4b-4bit"), into: root, files: ["weights.bin": Data(repeating: 2, count: 6)])
            let named = try ModelTest.writeLocalModel(ModelTest.localModel(idC, "mlx-community/Gemma"), into: root, dirName: "My Favourite")
            let hidden = try ModelTest.writeLocalModel(ModelTest.localModel("hidden", "mlx-community/Hidden"), into: root, dirName: ".hidden")
            let noManifest = root.appendingPathComponent("D1B2C3D4-0000-4000-8000-000000000004")
            try fm.createDirectory(at: noManifest.appendingPathComponent("content"), withIntermediateDirectories: true)
            let noContent = try ModelTest.writeLocalModel(ModelTest.localModel("E1", "mlx-community/E"), into: root)
            try fm.removeItem(at: noContent.appendingPathComponent("content"))
            try Data("note".utf8).write(to: root.appendingPathComponent("note.txt"))
            let untouched = [named, hidden, noManifest, noContent].map(\.lastPathComponent)
            let before = try (contents(of: a), contents(of: b), untouched.map { try contents(of: root.appendingPathComponent($0)) })

            let manager = relaunched(old, namesPackages: true)
            // The second model has the same name but for its capitals, which some disks do not tell apart.
            let expected = ["Qwen3-4B-4bit.fdlm", "qwen3-4b-4bit (b1b2c3d4).fdlm", "note.txt"] + untouched
            #expect(try Set(names(in: root)) == Set(expected))
            #expect(manager.localModels.value.map(\.id) == [idA, idB, idC])
            #expect(manager.dirForLocalModel(identifier: idA)?.lastPathComponent == expected[0] && manager.dirForLocalModel(identifier: idB)?.lastPathComponent == expected[1])
            #expect(try contents(of: root.appendingPathComponent(expected[0])) == before.0)
            #expect(try contents(of: root.appendingPathComponent(expected[1])) == before.1)
            #expect(try untouched.map { try contents(of: root.appendingPathComponent($0)) } == before.2)

            // Edited, sized and started again under the new name; nothing moves a second time.
            #expect(manager.calibrateLocalModelSize(identifier: idA) == 5)
            manager.editLocalModel(identifier: idA) { $0.context = .medium_64k }
            let again = relaunched(manager, namesPackages: true)
            #expect(try Set(names(in: root)) == Set(expected))
            #expect(again.localModel(identifier: idA)?.context == .medium_64k && again.localModel(identifier: idA)?.size == 5)
            again.removeLocalModel(identifier: idA)
            #expect(try Set(names(in: root)) == Set(expected.dropFirst()))
        }
    }

    @Test
    func `a folder that cannot be renamed still works and gets its name another time`() async throws {
        try await withManager(namesPackages: false) { old in
            let root = old.localModelDir
            let folder = try ModelTest.writeLocalModel(ModelTest.localModel(idA, "mlx-community/Qwen3"), into: root)
            defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path) }
            try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: root.path)
            let logged = ModelTest.Locked([String]())
            let folders = LocalModelFolders(directory: root, namesPackages: true, log: { logged.append("\($0.rawValue) \($1)") })
            #expect(folders.adoptPackageNames() == 0)
            #expect(logged.value.count == 1 && logged.value.first?.hasPrefix("ERROR local model folder \(idA) keeps its name") == true)
            #expect(folders.folder(for: idA)?.path == folder.path && folders.refresh().models.map(\.id) == [idA])

            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)
            #expect(folders.adoptPackageNames() == 1)
            #expect(try names(in: root) == ["Qwen3.fdlm"] && folders.folder(for: idA)?.lastPathComponent == "Qwen3.fdlm")
        }
    }

    @Test
    func `two folders with one model keep their names, and with them which one is used`() async throws {
        try await withManager(namesPackages: false) { old in
            let root = old.localModelDir
            let model = ModelTest.localModel(idA, "mlx-community/Qwen3")
            let used = try ModelTest.writeLocalModel(model, into: root, files: ["weights.bin": Data("used".utf8)])
            _ = try ModelTest.writeLocalModel(model, into: root, dirName: "Qwen3.fdlm", files: ["weights.bin": Data("other".utf8)])
            let manager = relaunched(old, namesPackages: true)
            #expect(try names(in: root) == [idA, "Qwen3.fdlm"])
            #expect(manager.dirForLocalModel(identifier: idA)?.path == used.path)
        }
    }

    @Test(arguments: [("Qwen3.fdlm", "Qwen3 2.fdlm"), ("My Model.fdlm", "My Model 2.fdlm"), ("Qwen3 (a1b2c3d4).fdlm", "Aa.fdlm")])
    func `a copy made in Files does not take the place of the model`(name: String, copy: String) async throws {
        try await withManager(namesPackages: true) { manager in
            let model = ModelTest.localModel(idA, "mlx-community/Qwen3")
            for name in [name, copy] { _ = try ModelTest.writeLocalModel(model, into: manager.localModelDir, dirName: name) }
            manager.localModels.send(manager.scanLocalModels())
            #expect(manager.localModels.value.map(\.id) == [idA] && manager.dirForLocalModel(identifier: idA)?.lastPathComponent == name)
            #expect(manager.localModelIssues == [LocalModelIssue(folderName: copy, reason: .duplicate(identifier: idA, usedFolder: name))])
        }
    }

    // MARK: The Folder 5.x Uses Too

    /// What 5.4.4 does each time it lists the models (`ModelManager+Local.scanLocalModels`): it deletes every folder that is
    /// not called exactly like the identifier in its manifest, and everything in the others but `manifest` and `content`.
    private func scanLike544(_ localModelDir: URL) -> (ids: [String], deleted: [String]) {
        var ids: [String] = []
        var deleted: [String] = []
        for content in (try? fm.contentsOfDirectory(at: localModelDir, includingPropertiesForKeys: nil)) ?? [] {
            let url = localModelDir.appendingPathComponent(content.lastPathComponent)
            let manifest = url.appendingPathComponent("manifest").appendingPathComponent("info.plist")
            guard fm.fileExists(atPath: manifest.path),
                  let data = try? Data(contentsOf: manifest),
                  let model = try? PropertyListDecoder().decode(LocalModel.self, from: data),
                  fm.fileExists(atPath: localModelDir.appendingPathComponent(model.id).appendingPathComponent("content").path),
                  localModelDir.appendingPathComponent(model.id) == url
            else {
                deleted.append(content.lastPathComponent)
                try? fm.removeItem(at: url)
                continue
            }
            ids.append(model.id)
            for item in (try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? [] where item.lastPathComponent != "manifest" && item.lastPathComponent != "content" {
                deleted.append("\(content.lastPathComponent)/\(item.lastPathComponent)")
                try? fm.removeItem(at: item)
            }
        }
        return (ids.sorted(), deleted.sorted())
    }

    /// Everything this version can put into the model folder: a download, every kind of import, an import over a model that is
    /// there, an edit, an export, and a launch.
    private func useEverything(_ manager: ModelManager, namesPackages: Bool) async throws -> [String] {
        let temporary = manager.localModelDownloadTempDir
        let transport = FakeHubTransport()
        let hub = ModelScopeHub()
        let repository = "mlx-community/Fresh-4bit"
        let config = Data(#"{"model_type":"qwen2"}"#.utf8)
        let listURL = try hub.fileListRequest(repository: repository).url!.absoluteString
        let bodyURL = try hub.downloadURL(repository: repository, path: "config.json").absoluteString
        transport.metadata[listURL] = (200, HubFixture.modelScopeFiles([("config.json", config)]))
        transport.bodies[bodyURL] = config
        var ids: [String] = []
        for _ in 0 ..< 2 {
            ids.append(try await manager.downloadHubModel(with: manager.makeHubDownloader(source: .modelScope, repository: repository, transport: transport)).id)
        }

        let first = ModelTest.localModel(idA, "mlx-community/Qwen3-4B-4bit")
        let second = ModelTest.localModel(idB, "mlx-community/Qwen3-4B-4bit")
        let third = ModelTest.localModel(idC, "mlx-community/Gemma")
        let unnamed = ModelTest.localModel("", "mlx-community/No-Identifier")
        for _ in 0 ..< 2 {
            _ = try await ModelTest.unpackAndImport(url: oldZip(of: first, in: temporary), with: manager).get()
            _ = try await ModelTest.unpackAndImport(url: oldZip(of: second, prefix: "Qwen3-4B-4bit.fdlm/", in: temporary), with: manager).get()
        }
        let package = try ModelTest.writeLocalModel(third, into: temporary, dirName: "Gemma.fdlm")
        _ = try await ModelTest.unpackAndImport(url: package, with: manager).get()
        ids += [idA, idB, idC]

        for id in ids {
            _ = manager.calibrateLocalModelSize(identifier: id)
            manager.editLocalModel(identifier: id) { $0.context = .medium_64k }
        }
        try await ModelTest.pack(model: first, with: manager).cleanUp()
        // Not edited: an edit would write the identifier, which the import has to do itself.
        try await ids.append(ModelTest.unpackAndImport(url: oldZip(of: unnamed, in: temporary), with: manager).get().id)
        #expect(relaunched(manager, namesPackages: namesPackages).localModels.value.map(\.id) == ids.sorted())
        return ids.sorted()
    }

    @Test
    func `5_4_4 finds nothing to delete in the folder both versions use`() async throws {
        try await withManager(namesPackages: false) { manager in
            let ids = try await useEverything(manager, namesPackages: false)
            #expect(try names(in: manager.localModelDir) == ids)
            let result = scanLike544(manager.localModelDir)
            #expect(result.deleted.isEmpty && result.ids == ids)
        }
    }

    @Test
    func `control, 5_4_4 would delete every model with a name, so they only get one where it never looks`() async throws {
        try await withManager(namesPackages: true) { manager in
            let ids = try await useEverything(manager, namesPackages: true)
            let all = try names(in: manager.localModelDir)
            #expect(all.count == ids.count && all.allSatisfy(LocalModel.isPackageName))
            #expect(Set(all).isSuperset(of: ["Fresh-4bit.fdlm", "Qwen3-4B-4bit.fdlm", "Qwen3-4B-4bit (b1b2c3d4).fdlm", "Gemma.fdlm", "No-Identifier.fdlm"]))
            #expect(scanLike544(manager.localModelDir).deleted == all)
        }

        let documents = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let legacy = documents.appendingPathComponent("Models.Local", isDirectory: true)
        // Without the App Group the old folder is used, and on a Mac always.
        #expect(!ModelManager.namesPackages(in: ModelManager.resolveDefaultLocalModelDir(legacyDir: legacy, appGroupContainerURL: nil), legacyDir: legacy))
        #expect(!ModelManager.namesPackages(in: documents.appendingPathComponent("Models.Local"), legacyDir: legacy))
        let group = fm.temporaryDirectory.appendingPathComponent("LocalModelPackage-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: group) }
        let resolved = ModelManager.resolveDefaultLocalModelDir(legacyDir: legacy, appGroupContainerURL: group)
        #if targetEnvironment(macCatalyst)
            #expect(!ModelManager.namesPackages(in: resolved, legacyDir: legacy))
        #else
            #expect(ModelManager.namesPackages(in: resolved, legacyDir: legacy))
        #endif
        let shared = ModelManager.shared
        #expect(shared.localModelFolders.namesPackages == (shared.localModelDir.standardizedFileURL.path != legacy.standardizedFileURL.path))
    }

    // MARK: Export and Import

    @Test(arguments: [false, true])
    func `an export unzips to one package with the name of the model`(namesPackages: Bool) async throws {
        try await withManager(namesPackages: namesPackages) { manager in
            let model = ModelTest.localModel(idA, "mlx-community/Qwen2.5-7B")
            let folder = try ModelTest.writeLocalModel(model, into: manager.localModelDir, files: ["weights.bin": Data(repeating: 3, count: 9)])
            let before = try contents(of: folder)
            let archive = try await ModelTest.pack(model: model, with: manager)
            defer { archive.cleanUp() }
            #expect(archive.url.lastPathComponent == "Qwen2.5-7B.zip")
            #expect(try names(in: archive.url.deletingLastPathComponent()) == ["Qwen2.5-7B.zip"])
            let entries = try TestZip.paths(in: Data(contentsOf: archive.url))
            #expect(entries.allSatisfy { $0.hasPrefix("Qwen2.5-7B.fdlm/") })
            #expect(Set(entries).isSuperset(of: ["Qwen2.5-7B.fdlm/manifest/info.plist", "Qwen2.5-7B.fdlm/content/weights.bin"]))
            #expect(try contents(of: folder) == before)

            try await withManager(namesPackages: true) { other in
                let imported = try await ModelTest.unpackAndImport(url: archive.url, with: other).get()
                let after = try contents(of: other.localModelDir.appendingPathComponent("Qwen2.5-7B.fdlm"))
                #expect(imported == LocalModelFolders.readModel(in: folder) && after == before)
            }
        }
    }

    @Test
    func `every kind of file with a model in it can be imported`() async throws {
        try await withManager(namesPackages: true) { manager in
            let temporary = manager.localModelDownloadTempDir
            let model = ModelTest.localModel(idA, "mlx-community/Qwen3")
            let package = try ModelTest.writeLocalModel(model, into: temporary, dirName: "0-Anything.fdlm", files: ["weights.bin": Data(repeating: 7, count: 11)])
            let finder: [TestZip.Entry] = [.init(path: "__MACOSX/Qwen3.fdlm/._manifest", data: Data([0])), .init(path: ".DS_Store", data: Data([0]))]
            let files = try [
                oldZip(of: model, in: temporary),
                oldZip(of: model, prefix: "Qwen3.fdlm/", in: temporary),
                oldZip(of: model, prefix: "Qwen3.fdlm/", extra: finder, in: temporary),
                oldZip(of: model, prefix: "\(idA)/", in: temporary),
                package,
            ]
            for file in files {
                #expect(try await ModelTest.unpackAndImport(url: file, with: manager).get().id == idA)
                #expect(try names(in: manager.localModelDir) == ["Qwen3.fdlm"])
                #expect(try contents(of: manager.localModelDir.appendingPathComponent("Qwen3.fdlm"))["content/weights.bin"] == Data(repeating: 7, count: 11))
                #expect(fm.fileExists(atPath: file.path))
                manager.removeLocalModel(identifier: idA)
                #expect(try names(in: manager.localModelDir).isEmpty)
            }
        }
    }

    @Test
    func `a package with links, without a model or with two is refused and leaves nothing`() async throws {
        try await withManager(namesPackages: true) { manager in
            let temporary = manager.localModelDownloadTempDir
            let model = ModelTest.localModel(idA, "mlx-community/Qwen3")
            let secret = temporary.appendingPathComponent("secret.txt")
            try Data("secret".utf8).write(to: secret)
            let linked = try ModelTest.writeLocalModel(model, into: temporary, dirName: "Linked.fdlm")
            try fm.createSymbolicLink(at: linked.appendingPathComponent("content/notes.txt"), withDestinationURL: secret)
            let real = try ModelTest.writeLocalModel(model, into: temporary, dirName: "Real.fdlm")
            let isLink = temporary.appendingPathComponent("Link.fdlm")
            try fm.createSymbolicLink(at: isLink, withDestinationURL: real)
            let empty = temporary.appendingPathComponent("Empty.fdlm")
            try fm.createDirectory(at: empty, withIntermediateDirectories: true)
            let noContent = try ModelTest.writeLocalModel(model, into: temporary, dirName: "No Content.fdlm")
            try fm.removeItem(at: noContent.appendingPathComponent("content"))
            let files = try [
                linked, isLink, empty, noContent,
                oldZip(of: model, extra: [.init(path: "content/alias.bin", data: Data("weights.bin".utf8), isLink: true)], in: temporary),
                oldZip(of: model, extra: [.init(path: "content/alias.bin", data: Data(secret.path.utf8), isLink: true)], in: temporary),
                oldZip(of: model, prefix: "One.fdlm/", extra: [.init(path: "Two.fdlm/manifest/info.plist", data: PropertyListEncoder().encode(model))], in: temporary),
            ]
            for file in files {
                await #expect(throws: (any Error).self, "\(file.lastPathComponent)") { try await ModelTest.unpackAndImport(url: file, with: manager).get() }
                #expect(try names(in: manager.localModelDir).isEmpty)
            }
            #expect(try Data(contentsOf: secret) == Data("secret".utf8))
        }
    }

    @Test
    func `opening a package installs it once and never changes a model that is here`() async throws {
        try await withManager(namesPackages: true) { manager in
            let inbox = manager.localModelDownloadTempDir.appendingPathComponent("Inbox")
            let elsewhere = manager.localModelDownloadTempDir.appendingPathComponent("Elsewhere")
            let visible = manager.localModelDownloadTempDir.appendingPathComponent("Visible")
            let model = ModelTest.localModel(idA, "mlx-community/Qwen3")
            func open(_ url: URL) async -> Result<LocalModel, Error> {
                await Task.detached { manager.importOpenedPackage(at: url, inbox: inbox, visibleFolder: visible) }.value
            }

            let first = try ModelTest.writeLocalModel(model, into: inbox, dirName: "Qwen3.fdlm", files: ["weights.bin": Data("first".utf8)])
            #expect(try await open(first).get().id == idA && !fm.fileExists(atPath: first.path))
            manager.editLocalModel(identifier: idA) { $0.context = .medium_64k }
            let installed = manager.localModelDir.appendingPathComponent("Qwen3.fdlm")
            let before = try contents(of: installed)
            #expect(before["content/weights.bin"] == Data("first".utf8))

            for (folder, weights, staysThere) in [(inbox, "first", false), (elsewhere, "second", true)] {
                let again = try ModelTest.writeLocalModel(model, into: folder, dirName: "Qwen3.fdlm", files: ["weights.bin": Data(weights.utf8)])
                await #expect(throws: LocalModelInstalledError.self) { try await open(again).get() }
                #expect(fm.fileExists(atPath: again.path) == staysThere)
                #expect(try contents(of: installed) == before && names(in: manager.localModelDir) == ["Qwen3.fdlm"])
            }

            // What cannot be installed is not thrown away: it may be the only copy on the device. From the inbox, which nobody
            // sees, it goes to Files, under a name that is free there. A file opened where it is stays there.
            try fm.createDirectory(at: visible, withIntermediateDirectories: true)
            for (folder, expected) in [(inbox, ["Broken.fdlm"]), (inbox, ["Broken 2.fdlm", "Broken.fdlm"]), (elsewhere, ["Broken 2.fdlm", "Broken.fdlm"])] {
                let broken = folder.appendingPathComponent("Broken.fdlm")
                try fm.createDirectory(at: broken, withIntermediateDirectories: true)
                let error = await failure { try await open(broken).get() }
                #expect(try names(in: visible) == expected && names(in: inbox).isEmpty)
                #expect(fm.fileExists(atPath: broken.path) == (folder == elsewhere))
                #expect((error as? LocalModelKeptError)?.fileName == (folder == inbox ? expected[0] : nil))
                #expect(error?.localizedDescription.contains("Broken") == (folder == inbox))
            }
            // Without that folder it stays where it is.
            let broken = inbox.appendingPathComponent("Broken.fdlm")
            try fm.createDirectory(at: broken, withIntermediateDirectories: true)
            let result = await Task.detached { manager.importOpenedPackage(at: broken, inbox: inbox, visibleFolder: nil) }.value
            #expect(throws: (any Error).self) { try result.get() }
            #expect(fm.fileExists(atPath: broken.path) && manager.localModels.value.map(\.id) == [idA])
        }
    }

    private func failure(_ body: () async throws -> some Any) async -> (any Error)? {
        do { _ = try await body() } catch { return error }
        return nil
    }

    @Test
    func `a package is only thrown away when the same files are installed`() async throws {
        try await withManager(namesPackages: true) { manager in
            let inbox = manager.localModelDownloadTempDir.appendingPathComponent("Inbox")
            let visible = manager.localModelDownloadTempDir.appendingPathComponent("Visible")
            try fm.createDirectory(at: visible, withIntermediateDirectories: true)
            let model = ModelTest.localModel(idA, "mlx-community/Qwen3")
            let weights = ["weights.bin": Data("first".utf8)]
            let installed = try ModelTest.writeLocalModel(model, into: manager.localModelDir, dirName: "Qwen3.fdlm", files: weights)
            manager.localModels.send(manager.scanLocalModels())
            manager.editLocalModel(identifier: idA) { $0.context = .medium_64k }
            let before = try contents(of: installed)
            func open(_ name: String, _ files: [String: Data]) async throws -> (error: (any Error)?, sent: [String: Data]) {
                let package = try ModelTest.writeLocalModel(model, into: inbox, dirName: name, files: files)
                let sent = try contents(of: package)
                let error = await failure { try await Task.detached { manager.importOpenedPackage(at: package, inbox: inbox, visibleFolder: visible) }.value.get() }
                #expect(try names(in: inbox).isEmpty && contents(of: installed) == before)
                return (error, sent)
            }

            // The settings may differ, and hidden files do not count.
            for hidden in [nil, "._weights.bin", ".DS_Store"] {
                let error = try await open("Same.fdlm", hidden.map { weights.merging([$0: Data([0])]) { $1 } } ?? weights).error
                #expect(error is LocalModelInstalledError)
                #expect(try names(in: visible).isEmpty)
            }
            // As long, but not the same; one file more, beside the content.
            for (name, files) in [("Other.fdlm", ["weights.bin": Data("other".utf8)]), ("More.fdlm", weights.merging(["../notes.txt": Data("note".utf8)]) { $1 })] {
                let (error, sent) = try await open(name, files)
                #expect((error as? LocalModelKeptError)?.fileName == name && (error as? LocalModelKeptError)?.reason is LocalModelInstalledError)
                #expect(try contents(of: visible.appendingPathComponent(name)) == sent)
            }
            // What is here lost its weights and was changed: the good copy that came is not deleted.
            try fm.removeItem(at: installed.appendingPathComponent("content/weights.bin"))
            try Data("mine".utf8).write(to: installed.appendingPathComponent("content/notes.txt"))
            let package = try ModelTest.writeLocalModel(model, into: inbox, dirName: "Good.fdlm", files: weights)
            _ = await Task.detached { manager.importOpenedPackage(at: package, inbox: inbox, visibleFolder: visible) }.value
            #expect(try contents(of: visible.appendingPathComponent("Good.fdlm"))["content/weights.bin"] == Data("first".utf8))
        }
    }

    // MARK: Cancel

    @MainActor @Test
    func `Cancel ends the wait for a package, leaves everything as it was, and the next one is imported`() async throws {
        try await withManager(namesPackages: true) { manager in
            let inbox = manager.localModelDownloadTempDir.appendingPathComponent("Inbox")
            let visible = manager.localModelDownloadTempDir.appendingPathComponent("Visible")
            let held = try ModelTest.writeLocalModel(ModelTest.localModel(idA, "mlx-community/Qwen3"), into: inbox, dirName: "Held.fdlm")
            let next = try ModelTest.writeLocalModel(ModelTest.localModel(idB, "mlx-community/Gemma"), into: inbox, dirName: "Next.fdlm")
            let before = try contents(of: held)

            // Somebody else has the package, for longer than this test takes.
            let release = DispatchSemaphore(value: 0)
            let (writing, writes) = AsyncStream<Void>.makeStream()
            DispatchQueue.global().async {
                try? DataAreaFiles.writing(held) { _ in
                    writes.yield()
                    _ = release.wait(timeout: .now() + 60)
                }
            }
            defer { release.signal() }
            for await _ in writing { break }

            try await withAsyncWindow(makeKey: true) { window, controller in
                // In a window that is not drawn, an alert is taken down again as soon as it is presented.
                window.windowScene = try #require(UIApplication.shared.connectedScenes.first { $0 is UIWindowScene } as? UIWindowScene)
                let results = ModelTest.Locked<[String: Result<LocalModel, Error>]>([:])
                let queue = MenuSerialImportQueue()
                for url in [held, next] {
                    queue.enqueue {
                        let result = await Indicator.cancellable(title: "Importing Model", on: controller) {
                            manager.importOpenedPackage(at: url, inbox: inbox, visibleFolder: visible, canceller: $0)
                        }
                        results.withLock { $0[url.lastPathComponent] = result }
                    }
                }
                let isShown = await ModelTest.eventually { await MainActor.run { controller.presentedViewController?.isBeingPresented == false } }
                try #require(isShown)
                let alert = try #require(controller.presentedViewController)
                let button = try #require(Self.descendants(of: alert.view).first { $0.accessibilityLabel == String(localized: "Cancel") && $0.accessibilityTraits.contains(.button) })
                #expect(Self.descendants(of: alert.view).contains { ($0 as? UIActivityIndicatorView)?.isAnimating == true })
                #expect(results.value.isEmpty)
                #expect(button.accessibilityActivate())
                await queue.waitUntilIdle()

                #expect(throws: CancellationError.self) { try results.value["Held.fdlm"]?.get() }
                #expect(try results.value["Next.fdlm"]?.get().id == idB)
                #expect(controller.presentedViewController == nil)
            }
            #expect(try names(in: inbox) == ["Held.fdlm"] && contents(of: held) == before && !fm.fileExists(atPath: visible.path))
            #expect(try names(in: manager.localModelDir) == ["Gemma.fdlm"])
        }
    }

    @MainActor
    private static func descendants(of view: UIView) -> [UIView] { view.subviews.flatMap { [$0] + descendants(of: $0) } }

    @Test
    func `Cancel after the copy was made installs nothing and does not repair either`() async throws {
        try await withManager(namesPackages: true) { manager in
            let inbox = manager.localModelDownloadTempDir.appendingPathComponent("Inbox")
            let visible = manager.localModelDownloadTempDir.appendingPathComponent("Visible")
            let model = ModelTest.localModel(idA, "mlx-community/Qwen3")
            let package = try ModelTest.writeLocalModel(model, into: inbox, dirName: "Qwen3.fdlm")
            let before = try contents(of: package)
            func cancelled() async -> (any Error)? {
                let canceller = CoordinationCanceller()
                manager.unpackedPackageProbe = { _ in canceller.cancel() }
                return await failure { try await Task.detached { manager.importOpenedPackage(at: package, inbox: inbox, visibleFolder: visible, canceller: canceller) }.value.get() }
            }
            let first = await cancelled()
            #expect(first is CancellationError)
            #expect(try names(in: manager.localModelDir).isEmpty)

            let damaged = try ModelTest.writeLocalModel(model, into: manager.localModelDir, dirName: "Qwen3.fdlm", files: [:])
            let lost = try contents(of: damaged)
            let second = await cancelled()
            #expect(second is CancellationError)
            #expect(try contents(of: damaged) == lost && names(in: manager.localModelDir) == ["Qwen3.fdlm"])
            #expect(try contents(of: package) == before && !fm.fileExists(atPath: visible.path))
        }
    }

    // MARK: Repair

    @Test
    func `a model is not repaired when something of the person's would be deleted or nobody knows`() async throws {
        try await withManager(namesPackages: true) { manager in
            let elsewhere = manager.localModelDownloadTempDir.appendingPathComponent("Elsewhere")
            let model = ModelTest.localModel(idA, "mlx-community/Qwen3")
            let package = try ModelTest.writeLocalModel(model, into: elsewhere, dirName: "Qwen3.fdlm")
            let installed = try ModelTest.writeLocalModel(model, into: manager.localModelDir, dirName: "Qwen3.fdlm", files: [:])
            let content = installed.appendingPathComponent("content")
            func open() async -> (any Error)? {
                await failure { try await Task.detached { manager.importOpenedPackage(at: package) }.value.get() }
            }

            for path in ["notes.txt", ".notes", "manifest/notes.txt", "More/notes.txt"] {
                let note = installed.appendingPathComponent(path)
                try fm.createDirectory(at: note.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data("mine".utf8).write(to: note)
                let error = await open()
                #expect(error is LocalModelInstalledError, "\(path)")
                #expect(try Data(contentsOf: note) == Data("mine".utf8) && names(in: content).isEmpty)
                try fm.removeItem(at: path.hasPrefix("More") ? note.deletingLastPathComponent() : note)
            }

            try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: content.path)
            let error = await open()
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: content.path)
            #expect(error is LocalModelInstalledError)
            #expect(try names(in: content).isEmpty)

            // What Finder and disks of other systems add is nobody's.
            for path in [".DS_Store", "._content", "content/._weights.bin"] { try Data([0]).write(to: installed.appendingPathComponent(path)) }
            let repaired = await open()
            #expect(repaired == nil)
            #expect(try contents(of: content) == contents(of: package.appendingPathComponent("content")))
        }
    }

    @Test
    func `a copy that cannot be listed never takes the place of a model`() async throws {
        try await withManager(namesPackages: true) { manager in
            let elsewhere = manager.localModelDownloadTempDir.appendingPathComponent("Elsewhere")
            let model = ModelTest.localModel(idA, "mlx-community/Qwen3")
            let installed = try ModelTest.writeLocalModel(model, into: manager.localModelDir, dirName: "Qwen3.fdlm")
            let before = try contents(of: installed)
            let whole = try ModelTest.writeLocalModel(model, into: elsewhere, dirName: "Whole.fdlm")
            #expect(try !LocalModelFolders.hasLostFiles(installed, besides: whole))

            let awaited = try ModelTest.writeLocalModel(model, into: elsewhere, dirName: "Awaited.fdlm", files: [".weights.bin.icloud": Data([0])])
            let empty = try ModelTest.writeLocalModel(model, into: elsewhere, dirName: "Empty.fdlm")
            try fm.removeItem(at: empty.appendingPathComponent("content"))
            for package in [awaited, empty] {
                #expect(throws: (any Error).self) { try LocalModelFolders.hasLostFiles(installed, besides: package) }
                let error = await failure { try await Task.detached { manager.importOpenedPackage(at: package) }.value.get() }
                #expect(error != nil && !(error is LocalModelInstalledError))
                #expect(try contents(of: installed) == before)
            }

            // Before the copy is made nothing has to be known: this package only comes while it is waited for, and repairs.
            try fm.removeItem(at: installed.appendingPathComponent("content/weights.bin"))
            let late = elsewhere.appendingPathComponent("Late.fdlm")
            let (writing, writes) = AsyncStream<Void>.makeStream()
            let writer = Task.detached {
                try DataAreaFiles.writing(late) { _ in
                    writes.yield()
                    Thread.sleep(forTimeInterval: 0.5)
                    try FileManager.default.moveItem(at: whole, to: late)
                }
            }
            for await _ in writing { break }
            #expect(try await Task.detached { manager.importOpenedPackage(at: late) }.value.get().id == idA)
            try await writer.value
            #expect(try contents(of: installed)["content/weights.bin"] == before["content/weights.bin"])
        }
    }

    @Test
    func `hidden files never count, but those iCloud still has to bring do`() async throws {
        try await withManager(namesPackages: true) { manager in
            let elsewhere = manager.localModelDownloadTempDir.appendingPathComponent("Elsewhere")
            let hidden = ["._weights.bin", ".gitattributes", "..DS_Store.icloud"]
            var files = ["weights.bin": Data(repeating: 7, count: 11)]
            for name in hidden { files[name] = Data([0]) }
            let package = try ModelTest.writeLocalModel(ModelTest.localModel(idA, "mlx-community/Qwen3"), into: elsewhere, dirName: "Qwen3.fdlm", files: files)
            let cache = package.appendingPathComponent("content/.cache")
            try fm.createDirectory(at: cache, withIntermediateDirectories: true)
            try Data([0]).write(to: cache.appendingPathComponent("index"))
            let content = package.appendingPathComponent("content")
            #expect(try LocalModelFolders.files(in: content) == ["weights.bin": 11])

            // The copy lost them on the way.
            manager.unpackedPackageProbe = { copy in for name in hidden { try? FileManager.default.removeItem(at: copy.appendingPathComponent("content/\(name)")) } }
            #expect(try await Task.detached { manager.importOpenedPackage(at: package) }.value.get().id == idA)
            let again = await failure { try await Task.detached { manager.importOpenedPackage(at: package) }.value.get() }
            #expect(again is LocalModelInstalledError)

            try Data([0]).write(to: content.appendingPathComponent(".config.json.icloud"))
            #expect(throws: (any Error).self) { try LocalModelFolders.files(in: content) }
        }
    }

    @Test
    func `packages left in the inbox go to Files, but not the one being opened`() async throws {
        try await withManager(namesPackages: true) { manager in
            let inbox = manager.localModelDownloadTempDir.appendingPathComponent("Inbox")
            let visible = manager.localModelDownloadTempDir.appendingPathComponent("Visible")
            let model = ModelTest.localModel(idA, "mlx-community/Qwen3")
            #expect(ModelManager.leftoverPackages(in: inbox, opening: []).isEmpty)
            for name in ["Old.FDLM", "Opened.fdlm"] { _ = try ModelTest.writeLocalModel(model, into: inbox, dirName: name) }
            try Data("note".utf8).write(to: inbox.appendingPathComponent("note.txt"))
            try fm.createDirectory(at: visible, withIntermediateDirectories: true)

            let left = ModelManager.leftoverPackages(in: inbox, opening: [inbox.appendingPathComponent("Opened.fdlm", isDirectory: true)])
            #expect(left.map(\.lastPathComponent) == ["Old.FDLM"])
            let moved = await Task.detached { left.map { ModelManager.makeVisible($0, in: visible) } }.value
            #expect(moved == ["Old.FDLM"])
            #expect(try names(in: inbox) == ["Opened.fdlm", "note.txt"] && names(in: visible) == ["Old.FDLM"])
        }
    }

    @Test
    func `a name already taken gets a number`() {
        let folder = URL(fileURLWithPath: "/tmp/folder", isDirectory: true)
        func name(_ name: String, taken: Set<String>) -> String {
            ModelManager.uniqueURL(for: name, in: folder) { taken.contains($0.lastPathComponent) }.lastPathComponent
        }
        #expect(name("Model.fdlm", taken: []) == "Model.fdlm")
        #expect(name("Model.fdlm", taken: ["Model.fdlm", "Model 2.fdlm"]) == "Model 3.fdlm")
        #expect(name("Model", taken: ["Model"]) == "Model 2")
    }

    @Test
    func `a package that loses files on the way is not installed, and the opened copy is kept`() async throws {
        try await withManager(namesPackages: true) { manager in
            let model = ModelTest.localModel(idA, "mlx-community/Qwen3")
            let inbox = manager.localModelDownloadTempDir.appendingPathComponent("Inbox")
            let visible = manager.localModelDownloadTempDir.appendingPathComponent("Visible")
            try fm.createDirectory(at: visible, withIntermediateDirectories: true)
            let files = ["weights.bin": Data(repeating: 7, count: 11), "config.json": Data("{}".utf8)]
            let losses: [(String, (URL) throws -> Void)] = [
                ("Missing", { try FileManager.default.removeItem(at: $0) }),
                ("Shorter", { try Data(repeating: 7, count: 10).write(to: $0) }),
            ]
            for (name, lose) in losses {
                let package = try ModelTest.writeLocalModel(model, into: inbox, dirName: "\(name).fdlm", files: files)
                let before = try contents(of: package)
                manager.unpackedPackageProbe = { try? lose($0.appendingPathComponent("content/weights.bin")) }
                let result = await Task.detached { manager.importOpenedPackage(at: package, inbox: inbox, visibleFolder: visible) }.value
                #expect(throws: LocalModelKeptError.self) { try result.get() }
                #expect(try names(in: manager.localModelDir).isEmpty)
                #expect(try contents(of: visible.appendingPathComponent("\(name).fdlm")) == before)
            }
            // The same for a zip.
            let zip = try oldZip(of: model, in: manager.localModelDownloadTempDir)
            await #expect(throws: (any Error).self) { try await ModelTest.unpackAndImport(url: zip, with: manager).get() }
            #expect(try names(in: manager.localModelDir).isEmpty)
        }
    }

    @Test
    func `a package still in iCloud or being written is waited for or refused, never installed in part`() async throws {
        try await withManager(namesPackages: true) { manager in
            let elsewhere = manager.localModelDownloadTempDir.appendingPathComponent("Elsewhere")
            let model = ModelTest.localModel(idA, "mlx-community/Qwen3")
            let package = try ModelTest.writeLocalModel(model, into: elsewhere, dirName: "Qwen3.fdlm", files: ["config.json": Data("{}".utf8), ".weights.bin.icloud": Data("placeholder".utf8)])
            let before = try contents(of: package)
            await #expect(throws: (any Error).self) { try await Task.detached { manager.importOpenedPackage(at: package) }.value.get() }
            #expect(try names(in: manager.localModelDir).isEmpty && contents(of: package) == before)

            // Another process puts the package there meanwhile, and nothing of it is there before.
            try fm.removeItem(at: package)
            let whole = try ModelTest.writeLocalModel(model, into: manager.localModelDownloadTempDir, dirName: "Whole", files: ["weights.bin": Data("weights".utf8)])
            let (writing, writes) = AsyncStream<Void>.makeStream()
            let writer = Task.detached {
                try DataAreaFiles.writing(package) { _ in
                    writes.yield()
                    Thread.sleep(forTimeInterval: 0.5)
                    try FileManager.default.moveItem(at: whole, to: package)
                }
            }
            for await _ in writing { break }
            #expect(try await Task.detached { manager.importOpenedPackage(at: package) }.value.get().id == idA)
            try await writer.value
            let installed = try contents(of: manager.localModelDir.appendingPathComponent("Qwen3.fdlm"))
            #expect(try installed == contents(of: package) && installed["content/weights.bin"] == Data("weights".utf8))
        }
    }

    @Test(arguments: [false, true])
    func `opening the package again brings back the lost files of a model, and nothing else`(namesPackages: Bool) async throws {
        try await withManager(namesPackages: namesPackages) { manager in
            let elsewhere = manager.localModelDownloadTempDir.appendingPathComponent("Elsewhere")
            let files = ["weights.bin": Data(repeating: 7, count: 11), "config.json": Data("{}".utf8)]
            let package = try ModelTest.writeLocalModel(ModelTest.localModel(idA, "mlx-community/Qwen3"), into: elsewhere, dirName: "Qwen3.fdlm", files: files)
            func open() async throws -> LocalModel { try await Task.detached { manager.importOpenedPackage(at: package) }.value.get() }
            #expect(try await open().id == idA)
            manager.editLocalModel(identifier: idA) { $0.context = .medium_64k }
            let folder = try #require(manager.dirForLocalModel(identifier: idA))
            let whole = try contents(of: folder.appendingPathComponent("content"))
            let model = LocalModelFolders.readModel(in: folder)

            let weights = folder.appendingPathComponent("content/weights.bin")
            let losses: [() throws -> Void] = [
                { try FileManager.default.removeItem(at: weights) },
                { try Data().write(to: weights) },
                { try FileManager.default.removeItem(at: folder.appendingPathComponent("content")) },
            ]
            for lose in losses {
                try lose()
                #expect(try await open().context == .medium_64k)
                #expect(try contents(of: folder.appendingPathComponent("content")) == whole && names(in: manager.localModelDir) == [folder.lastPathComponent])
                #expect(LocalModelFolders.readModel(in: folder) == model && manager.localModels.value == [model])
            }

            // A file the person changed is no loss, and what else is in a folder without content is not the model's.
            try Data("{ }".utf8).write(to: folder.appendingPathComponent("content/config.json"))
            try fm.removeItem(at: weights)
            await #expect(throws: LocalModelInstalledError.self) { try await open() }
            #expect(!fm.fileExists(atPath: weights.path))
            try fm.moveItem(at: folder.appendingPathComponent("content"), to: folder.appendingPathComponent("content old"))
            _ = await failure { try await open() }
            #expect(fm.fileExists(atPath: folder.appendingPathComponent("content old/config.json").path))
        }
    }

    @Test
    func `where 5_x looks, nothing is installed under a name it deletes`() async throws {
        try await withManager(namesPackages: false) { manager in
            let root = manager.localModelDir
            let temporary = manager.localModelDownloadTempDir
            // The same model with its identifier in small letters keeps the identifier its folder is called after.
            _ = try await ModelTest.unpackAndImport(url: oldZip(of: ModelTest.localModel(idA, "mlx-community/Qwen3"), in: temporary), with: manager).get()
            let imported = try await ModelTest.unpackAndImport(url: oldZip(of: ModelTest.localModel(idA.lowercased(), "mlx-community/Qwen3"), in: temporary), with: manager).get()
            #expect(try imported.id == idA && names(in: root) == [idA])
            #expect(LocalModelFolders.readModel(in: root.appendingPathComponent(idA))?.id == idA)

            // The only name 5.x leaves alone is taken by something else.
            let foreign = root.appendingPathComponent(idB)
            try fm.createDirectory(at: foreign, withIntermediateDirectories: true)
            try Data("mine".utf8).write(to: foreign.appendingPathComponent("notes.txt"))
            let zip = try oldZip(of: ModelTest.localModel(idB, "mlx-community/Gemma"), in: temporary)
            let error = await failure { try await ModelTest.unpackAndImport(url: zip, with: manager).get() }
            #expect(error?.localizedDescription.contains(idB) == true)
            #expect(try names(in: root) == [idA, idB] && contents(of: foreign) == ["notes.txt": Data("mine".utf8)])
            try fm.removeItem(at: foreign)
            #expect(scanLike544(root).deleted.isEmpty)
        }
        // Where only this version looks, any free name will do.
        try await withManager(namesPackages: true) { manager in
            for name in ["Gemma.fdlm", "Gemma (b1b2c3d4).fdlm", idB] { try fm.createDirectory(at: manager.localModelDir.appendingPathComponent(name), withIntermediateDirectories: true) }
            let zip = try oldZip(of: ModelTest.localModel(idB, "mlx-community/Gemma"), in: manager.localModelDownloadTempDir)
            #expect(try await ModelTest.unpackAndImport(url: zip, with: manager).get().id == idB)
            #expect(try names(in: manager.localModelDir).count == 4)
        }
    }

    // MARK: Temporary Files

    @Test
    func `a launch deletes old temporary files and never those of its own`() throws {
        let root = fm.temporaryDirectory.appendingPathComponent("LocalModelPackage-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        let folder = root.appendingPathComponent("DisposableResources")
        func write(_ name: String, in folder: URL) throws -> URL {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appendingPathComponent(name)
            try Data(name.utf8).write(to: url)
            return url
        }
        DisposableResources.setAside(folder)
        #expect(!fm.fileExists(atPath: root.path))

        let old = try write("old", in: folder)
        _ = try write("older", in: root.appendingPathComponent("DisposableResources-1"))
        _ = try write("model.zip", in: root.appendingPathComponent("DisposeableResources"))
        _ = try write("other", in: root)
        DisposableResources.setAside(folder)
        #expect(!fm.fileExists(atPath: old.path))
        let new = try write("new", in: folder)
        DisposableResources.removeSetAside(folder)
        #expect(try fm.fileExists(atPath: new.path) && names(in: root) == ["DisposableResources", "other"])
    }

    @Test
    func `an export that fails leaves nothing behind`() async throws {
        try await withManager(namesPackages: true) { manager in
            let model = ModelTest.localModel(idA, "mlx-community/Qwen3")
            let folder = try ModelTest.writeLocalModel(model, into: manager.localModelDir)
            let weights = folder.appendingPathComponent("content/weights.bin")
            try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: weights.path)
            defer { try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: weights.path) }
            // Other tests may use the same folder, but none leaves an empty one in it.
            func left() -> Set<String> {
                Set(["DisposableResources", "DisposeableResources"].flatMap { name in
                    let folder = fm.temporaryDirectory.appendingPathComponent(name)
                    return ((try? fm.contentsOfDirectory(atPath: folder.path)) ?? []).filter { (try? fm.contentsOfDirectory(atPath: folder.appendingPathComponent($0).path))?.isEmpty == true }
                })
            }
            let before = left()
            let url: URL? = await withCheckedContinuation { done in manager.pack(model: model) { url, _ in done.resume(returning: url) } }
            #expect(url == nil && left().subtracting(before).isEmpty)
        }
    }

    @MainActor @Test(arguments: [(UTType.zip.identifier, 1), (LocalModel.packageTypeIdentifier, 1), (UTType.propertyList.identifier, 2)])
    func `a dropped model that cannot be copied is not read into memory`(type: String, loads: Int) async {
        let count = ModelTest.Locked(0)
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: type, visibility: .all) { done in
            count.withLock { $0 += 1 }
            done(nil, CocoaError(.fileReadUnknown))
            return nil
        }
        MenuHost.enqueueDroppedFiles(providers: [provider], typeIdentifiers: [type], fallbackExtension: "fdmodel") { _ in Issue.record("nothing was copied") }
        await MenuHost.sharedDropImportQueue.waitUntilIdle()
        // The system asks once to make a file. Only a small file is asked for a second time, as data.
        #expect(count.value == loads)
    }
}

/// A zip written by hand, so that a test decides about every path in it.
enum TestZip {
    struct Entry {
        var path: String
        var data: Data
        var isLink = false
    }

    static func write(_ entries: [Entry], to url: URL) throws {
        var file = Data()
        var directory = Data()
        for entry in entries {
            let offset = UInt32(file.count)
            let name = Data(entry.path.utf8)
            // Flags (names are UTF-8), stored, time and date, checksum, both sizes, lengths of the name and of the extra field.
            var common = Data()
            common.append(le: UInt16(0x0800))
            common.append(le: UInt16(0))
            common.append(le: UInt16(0))
            common.append(le: UInt16(0x21))
            common.append(le: crc32(entry.data))
            common.append(le: UInt32(entry.data.count))
            common.append(le: UInt32(entry.data.count))
            common.append(le: UInt16(name.count))
            common.append(le: UInt16(0))
            file.append(le: UInt32(0x0403_4B50))
            file.append(le: UInt16(20))
            file.append(common + name + entry.data)
            directory.append(le: UInt32(0x0201_4B50))
            directory.append(le: UInt16(0x0314)) // Made on Unix, so the file type below counts.
            directory.append(le: UInt16(20))
            directory.append(common)
            directory.append(le: UInt16(0))
            directory.append(le: UInt16(0))
            directory.append(le: UInt16(0))
            directory.append(le: UInt32(entry.isLink ? 0o120777 : 0o100644) << 16)
            directory.append(le: offset)
            directory.append(name)
        }
        let start = UInt32(file.count)
        file.append(directory)
        file.append(le: UInt32(0x0605_4B50))
        file.append(le: UInt32(0))
        file.append(le: UInt16(entries.count))
        file.append(le: UInt16(entries.count))
        file.append(le: UInt32(directory.count))
        file.append(le: start)
        file.append(le: UInt16(0))
        try file.write(to: url, options: .atomic)
    }

    /// The paths in the directory of a zip without a comment, as `ModelManager.pack` writes it.
    static func paths(in zip: Data) throws -> [String] {
        let bytes = [UInt8](zip)
        func number(_ offset: Int, _ size: Int) -> Int { (0 ..< size).reduce(0) { $0 | Int(bytes[offset + $1]) << (8 * $1) } }
        let end = bytes.count - 22
        try #require(end >= 0 && number(end, 4) == 0x0605_4B50)
        var offset = number(end + 16, 4)
        var result: [String] = []
        for _ in 0 ..< number(end + 10, 2) {
            try #require(number(offset, 4) == 0x0201_4B50)
            let length = number(offset + 28, 2)
            result.append(String(decoding: bytes[(offset + 46) ..< (offset + 46 + length)], as: UTF8.self))
            offset += 46 + length + number(offset + 30, 2) + number(offset + 32, 2)
        }
        return result
    }

    private static func crc32(_ data: Data) -> UInt32 {
        var crc = UInt32.max
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0 ..< 8 { crc = crc & 1 == 1 ? (crc >> 1) ^ 0xEDB8_8320 : crc >> 1 }
        }
        return ~crc
    }
}

private extension Data {
    mutating func append(le value: some FixedWidthInteger) { Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) } }
}
