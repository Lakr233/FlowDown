@testable import ChatClientKit
import Combine
import ConfigurableKit
@preconcurrency @testable import FlowDown
import Foundation
import ServerEvent
import Storage
import Testing

@Suite(.serialized)
struct ModelManagerTests {
    @Test
    func `local model metadata, download temp dir, scan cleanup, size calibration, and manifest edits`() async throws {
        let meta = ModelTest.localModel("local-model", "mlx-community/Qwen2-7B-Instruct", downloaded: Date(timeIntervalSince1970: 1_700_000_000), capabilities: [.visual, .tool], context: .medium_64k)
        #expect(meta.modelDisplayName == "Qwen2-7B-Instruct" && meta.scopeIdentifier == "mlx-community" && meta.auxiliaryIdentifier == "@localhost@mlx-community")
        #expect(meta.tags.contains("@localhost@mlx-community") && meta.capabilities.contains(.visual) && meta.capabilities.contains(.tool))

        try await ModelTest.withIsolatedManager(bootstrap: false, createDirs: true, gpu: true) { manager, _ in
            let valid = ModelTest.localModel("valid-model", "mlx-community/valid", capabilities: [.tool])
            let validDir = try ModelTest.writeLocalModel(valid, into: manager.localModelDir)
            let unknownItem = validDir.appendingPathComponent("unknown.txt")
            try Data("junk".utf8).write(to: unknownItem, options: .atomic)
            let invalidDir = manager.localModelDir.appendingPathComponent("missing-manifest")
            try FileManager.default.createDirectory(at: invalidDir.appendingPathComponent("content"), withIntermediateDirectories: true)
            _ = try ModelTest.writeLocalModel(ModelTest.localModel("manifest-id", "mlx-community/hacked"), into: manager.localModelDir, dirName: "wrong-directory")

            #expect(manager.scanLocalModels().map(\.id) == [valid.id])
            #expect(!FileManager.default.fileExists(atPath: unknownItem.path) && !FileManager.default.fileExists(atPath: invalidDir.path))
            #expect(!FileManager.default.fileExists(atPath: manager.localModelDir.appendingPathComponent("wrong-directory").path))

            let first = manager.tempDirForDownloadLocalModel(model_identifier: "mlx-community/Qwen2-7B")
            #expect(first == manager.tempDirForDownloadLocalModel(model_identifier: "mlx-community/Qwen2-7B") && first != manager.tempDirForDownloadLocalModel(model_identifier: "mlx-community/Other"))

            let sized = ModelTest.localModel("size-model", "mlx-community/sized", capabilities: [.visual])
            let sizedDir = try ModelTest.writeLocalModel(sized, into: manager.localModelDir, files: ["weights.bin": Data(repeating: 0x01, count: 5), "config.json": Data(repeating: 0x02, count: 7)])
            manager.localModels.send(manager.scanLocalModels())
            let bytes = manager.calibrateLocalModelSize(identifier: sized.id)
            manager.editLocalModel(identifier: sized.id) { $0.temperature_preference = .custom }
            let persisted = try PropertyListDecoder().decode(LocalModel.self, from: Data(contentsOf: sizedDir.appendingPathComponent("manifest/info.plist")))
            #expect(bytes == 12 && persisted.size == 12 && persisted.temperature_preference == .custom)
        }
    }

    @Test
    func `pack and unpackAndImport round trip a local model between isolated managers`() async throws {
        try await ModelTest.withIsolatedManager(bootstrap: false, createDirs: true, gpu: true) { sourceManager, _ in
            let source = ModelTest.localModel("roundtrip-model", "mlx-community/roundtrip", capabilities: [.tool, .visual])
            _ = try ModelTest.writeLocalModel(source, into: sourceManager.localModelDir, files: ["weights.bin": Data(repeating: 0x03, count: 9)])
            sourceManager.localModels.send(sourceManager.scanLocalModels())
            let archive = try await ModelTest.pack(model: source, with: sourceManager)
            defer { archive.cleanUp() }

            try await ModelTest.withIsolatedManager(bootstrap: false, createDirs: true, gpu: true) { importManager, _ in
                let imported = try await ModelTest.unpackAndImport(url: archive.url, with: importManager).get()
                let weights = importManager.dirForLocalModel(identifier: imported.id).appendingPathComponent("content/weights.bin")
                #expect(imported.id == source.id && imported.model_identifier == source.model_identifier && FileManager.default.fileExists(atPath: weights.path))
                #expect(importManager.localModel(identifier: imported.id)?.model_identifier == source.model_identifier)
            }
        }
    }

    @Test(arguments: ["../victim", "..", "."])
    func unpackAndImportTraversalIdentifier_rejectsWithoutDeletingOutsideFiles(craftedID: String) async throws {
        try await ModelTest.withIsolatedManager(createDirs: true, gpu: true) { sourceManager, _ in
            try await ModelTest.withIsolatedManager(bootstrap: false, createDirs: true, gpu: true) { importManager, _ in
                let victimDir = importManager.localModelDir.deletingLastPathComponent().appendingPathComponent("victim", isDirectory: true)
                try FileManager.default.createDirectory(at: victimDir, withIntermediateDirectories: true)
                let victimFile = victimDir.appendingPathComponent("keep.txt")
                try Data("keep".utf8).write(to: victimFile, options: .atomic)
                let installedDir = try ModelTest.writeLocalModel(ModelTest.localModel("installed-model", "mlx-community/installed"), into: importManager.localModelDir)
                importManager.localModels.send(importManager.scanLocalModels())

                let crafted = ModelTest.localModel(craftedID, "mlx-community/crafted")
                _ = try ModelTest.writeLocalModel(crafted, into: sourceManager.localModelDir, dirName: "crafted-package")
                let archive = try await ModelTest.pack(model: ModelTest.localModel("crafted-package", crafted.model_identifier), with: sourceManager)
                defer { archive.cleanUp() }
                if case .success = await ModelTest.unpackAndImport(url: archive.url, with: importManager) {
                    Issue.record("Expected a package with id \(craftedID) to be rejected.")
                }
                #expect(FileManager.default.fileExists(atPath: victimFile.path) && FileManager.default.fileExists(atPath: installedDir.appendingPathComponent("content/weights.bin").path))
            }
        }
    }

    @Test
    func `streaming cancellation, empty chunks between reasoning deltas, and timeout configuration`() async throws {
        try await ModelTest.withIsolatedManager { manager, _ in
            let probe = ModelTest.Locked((received: false, cancelled: false))
            manager.chatServiceFactory = { _, _ in
                ModelTest.streamSpy { continuation in
                    continuation.onTermination = { reason in if case .cancelled = reason { probe.withLock { $0.cancelled = true } } }
                    continuation.yield(.text("Hello"))
                }
            }
            let stream = try await manager.streamingInfer(with: "unit-test-model", input: ModelTest.ping)
            let consumer = Task { for try await _ in stream { probe.withLock { $0.received = true } } }
            #expect(await ModelTest.eventually(interval: .milliseconds(50)) { probe.value.received })
            consumer.cancel()
            #expect(await ModelTest.eventually(interval: .milliseconds(50)) { probe.value.cancelled })
        }

        try await ModelTest.withIsolatedManager { manager, _ in
            let chunks = (0 ..< 300).flatMap { _ -> [ChatResponseChunk] in [.reasoning("abcd"), .text("")] } + [.text("done")]
            let service = ChatServiceSpy(streamHandler: { _ in AnyAsyncSequence(makeResponseStream(chunks)) })
            manager.chatServiceFactory = { _, _ in service }
            let start = ContinuousClock.now
            var reasoning = ""
            var text = ""
            for try await chunk in try await manager.streamingInfer(with: "unit-test-model", input: ModelTest.ping) {
                switch chunk {
                case let .reasoning(v): reasoning += v
                case let .text(v): text += v
                default: break
                }
            }
            let elapsed = ContinuousClock.now - start
            #expect(reasoning == String(repeating: "abcd", count: 300) && text == "done")
            #expect(elapsed < .seconds(3), "streaming took \(elapsed)")
        }

        #expect(ModelManager.streamingTimeout == 900)
        let factory = try #require(ModelManager.remoteChatClientDependencies.eventSourceFactory as? StreamingEventSourceFactory)
        #expect(factory.timeoutInterval == 900 && factory.makeEventSource().timeoutInterval == 900)
        var request = URLRequest(url: try #require(URL(string: "https://example.com/v1/chat/completions")))
        request.httpMethod = "POST"
        request.httpBody = Data("{}".utf8)
        let task = StreamingEventSourceFactory(timeoutInterval: ModelManager.streamingTimeout).makeDataTask(for: request)
        let streamingTask = try #require(task as? StreamingEventStreamTask)
        #expect(streamingTask.dataTask.urlRequest == request)
    }

    @Test(arguments: [(true, "The network connection was lost." as String?), (false, nil)])
    func streamingInferDropAfterText_handlesCollectedErrors(failsOnCollectedErrors: Bool, expectedError: String?) async throws {
        try await ModelTest.withIsolatedManager { manager, _ in
            let service = ChatServiceSpy()
            let collector = service.errorCollector
            service.streamHandler = { _ in
                AnyAsyncSequence(AsyncThrowingStream<ChatResponseChunk, Error> { continuation in
                    Task {
                        continuation.yield(.text("Partial rewrite"))
                        await collector.collect("The network connection was lost.")
                        continuation.finish()
                    }
                })
            }
            manager.chatServiceFactory = { _, _ in service }
            let stream = try await manager.streamingInfer(with: "unit-test-model", input: ModelTest.ping, failsOnCollectedErrors: failsOnCollectedErrors)
            var text = ""
            var caught: (any Error)?
            do {
                for try await chunk in stream { if case let .text(value) = chunk { text += value } }
            } catch { caught = error }
            #expect(text == "Partial rewrite" && caught?.localizedDescription == expectedError)
        }
    }

    @Test
    func `infer and testLocalModel use injected chat service factory`() async throws {
        let manager = ModelManager.shared
        let (origFactory, origGPU) = (manager.chatServiceFactory, manager.gpuSupportProvider)
        defer {
            manager.chatServiceFactory = origFactory
            manager.gpuSupportProvider = origGPU
        }

        let chatSpy = ChatServiceSpy(chatHandler: { body in
            #expect(body.messages.count == 1)
            return ChatResponse(reasoning: "", text: "Injected response", images: [], tools: [])
        })
        manager.chatServiceFactory = { _, _ in chatSpy }
        let inferResponse = try await manager.infer(with: "unit-test-model", input: ModelTest.ping)
        #expect(inferResponse.text == "Injected response" && chatSpy.receivedBodies.count == 1)

        let streamSpy = ChatServiceSpy(streamHandler: { _ in AnyAsyncSequence(makeResponseStream([.text("YES")])) })
        manager.chatServiceFactory = { _, _ in streamSpy }
        manager.gpuSupportProvider = { true }
        let localModel = ModelTest.localModel("unit-local-model", "unit/local-model", downloaded: .distantPast, size: 1)
        let result = await withCheckedContinuation { cont in manager.testLocalModel(localModel) { cont.resume(returning: $0) } }
        switch result {
        case .success: #expect(streamSpy.receivedBodies.count == 1)
        case .failure: Issue.record("Expected injected local model test to succeed")
        }
    }

    @Test
    func `request omits temperature unless extra body sets it and ignores retired global keys`() async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        let plain = try await captureRequest(bodyFields: "")
        let plainJSON = try encodedRequestJSON(plain)
        #expect(plain.body.temperature == nil && plain.fields["temperature"] == nil && plainJSON["temperature"] == nil)
        let custom = try await captureRequest(bodyFields: #"{"temperature":0.2}"#)
        let customJSON = try encodedRequestJSON(custom)
        #expect(custom.body.temperature == nil && customJSON["temperature"] as? Double == 0.2)

        let keys = ["Model.Inference.Prompt.Temperature", "CONFKIT.Model.Inference.Temperature"]
        let previous = keys.map { UserDefaults.standard.object(forKey: $0) }
        defer { for (k, v) in zip(keys, previous) { UserDefaults.standard.set(v, forKey: k) } }
        for k in keys { UserDefaults.standard.set(Data("1.5".utf8), forKey: k) }
        let retired = try await captureRequest(bodyFields: "")
        let retiredJSON = try encodedRequestJSON(retired)
        #expect(retired.body.temperature == nil && retiredJSON["temperature"] == nil)
    }

    @Test
    func `app group prompts, shared toggles, TranslationSettings, BalancedEmitter, HuggingFaceAPI, endpoints, and download progress`() async throws {
        try ModelTest.withTempDir("AppGroupPrompt") { root in
            let promptURL = root.appendingPathComponent("a/b/Additional.txt")
            try ModelManager.writeSharedAdditionalPrompt("  Always end with ZZTEST.\n", to: promptURL)
            let promptContents = try String(decoding: Data(contentsOf: promptURL), as: UTF8.self)
            #expect(FileManager.default.fileExists(atPath: promptURL.path) && promptContents == "Always end with ZZTEST.")
            try ModelManager.writeSharedAdditionalPrompt(" \n\t", to: promptURL)
            #expect(!FileManager.default.fileExists(atPath: promptURL.path))
            let missing = root.appendingPathComponent("missing/Additional.txt")
            #expect(throws: Never.self) { try ModelManager.writeSharedAdditionalPrompt("   ", to: missing) }
            #expect(!FileManager.default.fileExists(atPath: missing.path))

            let pccURL = root.appendingPathComponent("Models/PrivateCloudComputeEnabled.txt")
            #expect(readSharedPrivateCloudComputeEnabled(from: pccURL) == true)
            try ModelManager.writeSharedPrivateCloudComputeEnabled(false, to: pccURL)
            #expect(readSharedPrivateCloudComputeEnabled(from: pccURL) == false)
            try ModelManager.writeSharedPrivateCloudComputeEnabled(true, to: pccURL)
            #expect(readSharedPrivateCloudComputeEnabled(from: pccURL) == true)

            let transURL = root.appendingPathComponent("Translation/StructuredTranslationEnabled.txt")
            #expect(readSharedStructuredTranslationEnabled(from: transURL) == false)
            try TranslationSettings.writeSharedStructuredTranslationEnabled(true, to: transURL)
            #expect(readSharedStructuredTranslationEnabled(from: transURL) == true)
            try TranslationSettings.writeSharedStructuredTranslationEnabled(false, to: transURL)
            #expect(readSharedStructuredTranslationEnabled(from: transURL) == false)
        }
        try ModelTest.withTempDefaults("TranslationSettingsTests") { storage in
            #expect(TranslationSettings.isStructuredTranslationEnabled(storage: storage) == false)
            TranslationSettings.setStructuredTranslationEnabled(true, storage: storage)
            #expect(TranslationSettings.isStructuredTranslationEnabled(storage: storage) == true)
            TranslationSettings.setStructuredTranslationEnabled(false, storage: storage)
            #expect(TranslationSettings.isStructuredTranslationEnabled(storage: storage) == false)
        }

        let chunks = ModelTest.Locked([String]())
        let emitter = BalancedEmitter(duration: 0.001, frequency: 2) { chunks.append($0) }
        await emitter.add("ABCDE")
        await emitter.wait()
        #expect(await ModelTest.eventually(deadline: .seconds(1), interval: .milliseconds(5)) { chunks.value.count >= 2 })
        #expect(chunks.value == ["ABC", "DE"] && chunks.value.joined() == "ABCDE")

        let hfData = Data(#"[{"type":"directory","path":"weights"},{"type":"file","size":1519,"path":".gitattributes"},{"type":"file","size":278064920,"path":"model.safetensors"},{"type":"file","path":"tokenizer.json"}]"#.utf8)
        let api = HuggingFaceAPI()
        let files = try api.decodeFiles(from: hfData)
        #expect(files.map(\.path) == [".gitattributes", "model.safetensors", "tokenizer.json"] && files.map(\.size) == [1519, 278_064_920, nil] && api.totalSize(of: files) == 278_066_439)

        let missingFormat: CloudModel.ResponseFormat? = nil
        #expect(CloudModel.ResponseFormat.inferredFormat(fromEndpoint: " HTTPS://api.example.com/v1/chat/completions/?query=1#fragment ") == .chatCompletions)
        #expect(CloudModel.ResponseFormat.inferredFormat(fromEndpoint: "https://api.example.com/responses/") == .responses)
        #expect(CloudModel.ResponseFormat.inferredFormat(fromEndpoint: "") == missingFormat)
        #expect(CloudModel.ResponseFormat.chatCompletions.defaultModelListEndpoint == "$INFERENCE_ENDPOINT$/../../models" && CloudModel.ResponseFormat.responses.defaultModelListEndpoint == "$INFERENCE_ENDPOINT$/../models")

        let progress = ModelManager.HubDownloadProgress()
        progress.acquiredFileList(["a.bin", "b.bin"])
        #expect(progress.progressMap.keys.sorted() == ["a.bin", "b.bin"] && progress.progressMap["a.bin"]?.completedUnitCount == 0 && progress.progressMap["a.bin"]?.totalUnitCount == 100)
        progress.completeFile("a.bin", size: 64)
        progress.finalizeDownload()
        #expect(progress.progressMap["a.bin"]?.completedUnitCount == 64 && progress.progressMap["b.bin"]?.completedUnitCount == progress.progressMap["b.bin"]?.totalUnitCount)
        progress.isCancelled = true
        #expect(throws: (any Error).self) { try progress.checkContinue() }
    }

    private func captureRequest(bodyFields: String) async throws -> (body: ChatRequestBody, fields: [String: Any]) {
        let manager = ModelManager.shared
        let model = CloudModel(deviceId: Storage.deviceId, model_identifier: "unit/temperature-\(UUID().uuidString.prefix(8))", endpoint: "https://example.invalid/v1/chat/completions", bodyFields: bodyFields, response_format: .chatCompletions)
        await MainActor.run { manager.insertCloudModel(model) }
        let originalFactory = manager.chatServiceFactory
        let service = ChatServiceSpy()
        let fields = ModelTest.Locked<[String: Any]?>(nil)
        manager.chatServiceFactory = { _, additional in
            fields.withLock { $0 = additional }
            return service
        }
        var failure: (any Error)?
        do { _ = try await manager.infer(with: model.id, input: ModelTest.ping) } catch { failure = error }
        manager.chatServiceFactory = originalFactory
        await MainActor.run { manager.removeCloudModel(identifier: model.id) }
        if let failure { throw failure }
        return (try #require(service.receivedBodies.first), try #require(fields.value))
    }

    private func encodedRequestJSON(_ capture: (body: ChatRequestBody, fields: [String: Any])) throws -> [String: Any] {
        let client = RemoteCompletionsChatClient(model: "unit/model", baseURL: "https://example.invalid", path: "/v1/chat/completions", additionalBodyField: capture.fields)
        let data = try #require(client.makeURLRequest(body: client.resolve(body: capture.body, stream: true)).httpBody)
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}
