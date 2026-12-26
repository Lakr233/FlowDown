#if !targetEnvironment(macCatalyst)

    import FileProvider
    @preconcurrency @testable import FlowDown
    import Foundation
    @testable import Storage
    import Testing

    /// The Files app shows conversations and models. The accounts of subscriptions are nothing to look at or to edit there.
    @Suite(.serialized)
    struct ManagedModelFilesAppTests {
        @Test
        func `the Files app shows neither the accounts nor their folder`() throws {
            let group = FileManager.default.temporaryDirectory.appendingPathComponent("fdmm-files-app-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: group) }
            let shared = SharedFiles.folderURL(containerURL: group)
            let flowDown = group.appendingPathComponent("FlowDown", isDirectory: true)
            let state = flowDown.appendingPathComponent("FileProviderState", isDirectory: true)
            let area = LocalDataArea(rootURL: flowDown.appendingPathComponent("LocalData", isDirectory: true))
            _ = try SharedFiles.prepareFolder(at: shared)
            for folder in [state] + SmallFileKind.allCases.map({ $0.folderURL(in: area) }) {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            }
            let store = MappedFileProviderStore(config: MappedFileProviderConfig(
                sharedFolderURL: shared, mirrorRootURL: SharedFiles.mirrorURL(folderURL: shared), localDataURL: area.rootURL,
                localModelsURL: flowDown.appendingPathComponent("Models.Local", isDirectory: true), bridgeStateURL: state,
                copyURL: FilesCopy.rootURL(containerURL: group), requests: FilesRequestStore(containerURL: group),
                darwinNotificationName: MappedFileProviderContract.darwinDidChangeNotification, onDarwinNotify: nil,
                now: { Date() }, localizationProvider: { "en" },
            ))
            defer { store.unregisterLocalStateRegistrations() }
            let record = ActiveAreaBridgeRecord(kind: "local", isDebug: false, iCloudFolderName: "FlowDown", updatedAtMs: 1)
            try JSONEncoder().encode(record).write(to: state.appendingPathComponent("active-area.json"))
            store.invalidateAreaCache()

            let account = SubscriptionAccounts.file()
            try account.encode().write(to: SubscriptionAccounts.url(account.objectId, in: area))
            // Also one that is in the wrong folder.
            try account.encode().write(to: area.modelsURL.appendingPathComponent("\(account.objectId).fdmm"))
            let model = CloudModelFile(
                objectId: UUID().uuidString, deviceId: "device", model_identifier: "a/model", model_list_endpoint: "", creation: Date(), modified: Date(),
                endpoint: "https://model.example.invalid/v1/chat/completions", name: "Model",
            )
            try model.encode().write(to: SmallFileKind.model.fileURL(in: area, id: model.objectId))

            let models = try store.children(of: MappedRootKind.cloudModels.itemIdentifier).map(\.identifier)
            #expect(models == ["cmodel:\(model.objectId).fdmodel"], "the folder is read at all")
            let all = try store.children(of: .rootContainer) + store.workingSet().entries
            #expect(store.workingSet().unlisted.isEmpty && all.contains { $0.identifier == models.first })
            #expect(!all.contains { entry in
                [entry.name, entry.identifier].contains { $0.contains("fdmm") || $0.contains("ManagedModels") || $0.contains(account.objectId) }
            })
            #expect(throws: (any Error).self) { try store.children(of: .init("cmodel:\(account.objectId).fdmm")) }
        }
    }

#endif
