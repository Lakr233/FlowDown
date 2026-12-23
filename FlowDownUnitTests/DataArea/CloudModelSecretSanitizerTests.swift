@testable import ChatClientKit
import Combine
@preconcurrency @testable import FlowDown
import Foundation
import KWWKAI
import Security
@testable import Storage
import Testing

/// Slice 1: Cloud model secret sanitization (`token`, `headers`, URL userinfo, URL query params, `bodyFields`),
/// endpoint-origin binding, fail-closed `hasPlaintextSecrets`, Keychain write failure preservation, URL redaction,
/// hand-edit `modifiedMs` bump, conflict resolution, `DataAreaMerger` both directions, migration, and `PublicFolder`.
@Suite(.serialized, .globalAppState)
struct CloudModelSecretSanitizerTests {
    typealias F = DataAreaFixtures
    typealias Sandbox = DataAreaSandbox

    @MainActor
    private static func withWiredModelManager(
        _ label: String,
        body: (DataAreaSandbox, any DataArea, FakeKeychainBackend, SecretStore) async throws -> Void,
    ) async throws {
        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        let sandbox = try DataAreaSandbox(label)
        defer { sandbox.finish() }

        let result = try sandbox.setup(sandbox.environment(iCloud: false, syncEnabled: false))
        let area = result.area
        let backend = FakeKeychainBackend()
        let secretStore = SecretStore(backend: backend)

        let origRootSource = FDConvSession.packageRootSource
        let origModelSecrets = ModelManager.shared.secretStore
        let origMCPSecrets = MCPService.shared.secretStore
        let emptyLegacyReader = LegacySQLiteReader(databaseDir: sandbox.folder.appendingPathComponent("NoLegacyDB", isDirectory: true))
        let previousEnv = AppEnvironment.swapForTesting(.init(legacyDatabase: emptyLegacyReader))

        FDConvSession.packageRootSource = .init(resolve: { area.conversationsURL }, state: { .ready(area.conversationsURL) })
        await SmallFilesCoordinator.shared.activate(area: area, secretStore: secretStore)

        @MainActor
        func cleanUp() async {
            await SmallFilesCoordinator.shared.deactivate()
            AppEnvironment.restoreForTesting(previousEnv)
            emptyLegacyReader.close()
            ModelManager.shared.secretStore = origModelSecrets
            MCPService.shared.secretStore = origMCPSecrets
            FDConvSession.packageRootSource = origRootSource
            ModelManager.shared.cloudModels.send(ModelManager.shared.scanCloudModels())
        }

        do {
            try await body(sandbox, area, backend, secretStore)
        } catch {
            await cleanUp()
            throw error
        }
        await cleanUp()
    }

    // MARK: 1. ModelSecret Backward-Compatible Codable, Origin Normalization & Key Detection

    @Test
    func `ModelSecret decodes legacy Keychain JSON, round-trips extended fields, and tracks isEmpty and expectsSecret`() throws {
        // Legacy Keychain payload written by earlier 6.0 builds (only token + headers).
        let legacyJSON = Data(#"{"headers":{"X-Org":"org-1"},"token":"legacy-tok-01"}"#.utf8)
        let legacyDecoded = try JSONDecoder().decode(CloudModelSecret.self, from: legacyJSON)
        #expect(legacyDecoded.token == "legacy-tok-01")
        #expect(legacyDecoded.headers == ["X-Org": "org-1"])
        #expect(legacyDecoded.endpointUserinfo == nil)
        #expect(legacyDecoded.endpointQuerySecrets == nil)
        #expect(legacyDecoded.modelListEndpointUserinfo == nil)
        #expect(legacyDecoded.modelListEndpointQuerySecrets == nil)
        #expect(legacyDecoded.bodyFieldSecrets == nil)
        #expect(legacyDecoded.boundEndpointOrigin == nil)
        #expect(!legacyDecoded.isEmpty && legacyDecoded.expectsSecret)

        // Extended Keychain payload with every new field.
        let full = CloudModelSecret(
            token: "tok-1",
            headers: ["X-Api-Key": "hdr-1"],
            endpointUserinfo: "alice:pw",
            endpointQuerySecrets: ["api_key": "q-1"],
            modelListEndpointUserinfo: "bob:pw2",
            modelListEndpointQuerySecrets: ["token": "q-2"],
            bodyFieldSecrets: ["auth.secret": "b-1"],
            boundEndpointOrigin: "https://api.example.invalid:8443",
        )
        let encoded = try JSONEncoder().encode(full)
        let decoded = try JSONDecoder().decode(CloudModelSecret.self, from: encoded)
        #expect(decoded == full)
        #expect(!decoded.isEmpty && decoded.expectsSecret)

        // `boundEndpointOrigin` alone without credentials is still `isEmpty` so clearing credentials deletes Keychain item.
        let originOnly = CloudModelSecret(boundEndpointOrigin: "https://api.example.invalid")
        #expect(originOnly.isEmpty)
        #expect(!originOnly.expectsSecret)

        // Default attribution headers only: not empty (preserved in Keychain), but does not expect a secret.
        let defaultHeadersOnly = CloudModelSecret(token: "", headers: CloudModel.defaultHeaders)
        #expect(!defaultHeadersOnly.isEmpty)
        #expect(!defaultHeadersOnly.expectsSecret)

        // URL/body secrets alone mark both `!isEmpty` and `expectsSecret`.
        #expect(!CloudModelSecret(endpointUserinfo: "u:p").isEmpty)
        #expect(CloudModelSecret(endpointUserinfo: "u:p").expectsSecret)
        #expect(!CloudModelSecret(endpointQuerySecrets: ["key": "v"]).isEmpty)
        #expect(CloudModelSecret(endpointQuerySecrets: ["key": "v"]).expectsSecret)
        #expect(!CloudModelSecret(modelListEndpointUserinfo: "u:p").isEmpty)
        #expect(CloudModelSecret(modelListEndpointUserinfo: "u:p").expectsSecret)
        #expect(!CloudModelSecret(modelListEndpointQuerySecrets: ["token": "v"]).isEmpty)
        #expect(CloudModelSecret(modelListEndpointQuerySecrets: ["token": "v"]).expectsSecret)
        #expect(!CloudModelSecret(bodyFieldSecrets: ["api_key": "v"]).isEmpty)
        #expect(CloudModelSecret(bodyFieldSecrets: ["api_key": "v"]).expectsSecret)
    }

    @Test
    func `credential key detector and endpoint origin normalizer handle all patterns without false positives`() {
        let secretKeys = [
            "api_key", "apikey", "api-key", "API_KEY", "apiKey",
            "token", "access_token", "accessToken", "auth_token",
            "secret", "api_secret", "client_secret",
            "password", "passwd", "pwd",
            "authorization", "Authorization", "auth",
            "key", "x-api-key", "X-Goog-Api-Key", "private_key", "bearer",
        ]
        for key in secretKeys {
            #expect(CloudModelSecretSanitizer.isCredentialKey(key), "expected '\(key)' to be detected as credential key")
        }

        let safeKeys = [
            "temperature", "top_p", "max_tokens", "max_completion_tokens",
            "budget_tokens", "thinking_tokens", "api-version", "api_version",
            "reasoning", "effort", "include_usage", "prompt_cache_key",
            "model", "user", "stream", "version", "limit",
        ]
        for key in safeKeys {
            #expect(!CloudModelSecretSanitizer.isCredentialKey(key), "expected '\(key)' NOT to be flagged as credential key")
        }

        #expect(CloudModelSecretSanitizer.normalizedEndpointOrigin(of: "HTTPS://API.OpenAI.COM/v1/chat/completions?api_key=x") == "https://api.openai.com")
        #expect(CloudModelSecretSanitizer.normalizedEndpointOrigin(of: "https://api.openai.com:443/v1") == "https://api.openai.com")
        #expect(CloudModelSecretSanitizer.normalizedEndpointOrigin(of: "http://example.invalid:80/v1") == "http://example.invalid")
        #expect(CloudModelSecretSanitizer.normalizedEndpointOrigin(of: "https://user:pass@API.Example.Invalid:8443/v1/chat") == "https://api.example.invalid:8443")
        #expect(CloudModelSecretSanitizer.normalizedEndpointOrigin(of: "http://127.0.0.1:11434/v1/chat/completions") == "http://127.0.0.1:11434")
        #expect(CloudModelSecretSanitizer.normalizedEndpointOrigin(of: "") == nil)
        #expect(CloudModelSecretSanitizer.normalizedEndpointOrigin(of: "not a url") == nil)
    }

    // MARK: 2. Canary Secret Round-Trip Across Every Field & Fail-Closed `hasPlaintextSecrets`

    @Test @MainActor
    func `canary secrets across token, headers, URLs, and bodyFields never hit disk and round-trip identically across devices`() async throws {
        try await Self.withWiredModelManager("canary-roundtrip") { _, area, _, secretStore in
            let canaries = [
                "CANARY_TOKEN_001",
                "CANARY_HDR_AUTH_002",
                "CANARY_HDR_CUSTOM_003",
                "CANARY_EP_USER_004",
                "CANARY_EP_PASS_005",
                "CANARY_EP_QUERY_006",
                "CANARY_ML_USER_007",
                "CANARY_ML_PASS_008",
                "CANARY_ML_QUERY_009",
                "CANARY_BODY_APIKEY_010",
                "CANARY_BODY_NESTED_011",
                "CANARY_BODY_DOTKEY_012",
                "CANARY_BODY_ARRAY_013",
            ]

            let originalEndpoint = "https://CANARY_EP_USER_004:CANARY_EP_PASS_005@api.canary.invalid:8443/v1/chat/completions?api_key=CANARY_EP_QUERY_006&api-version=2025-01"
            let originalModelList = "https://CANARY_ML_USER_007:CANARY_ML_PASS_008@models.canary.invalid/v1/models?token=CANARY_ML_QUERY_009&limit=50"
            let originalBodyFields = #"""
            {
              "temperature": 0.25,
              "max_tokens": 4096,
              "api_key": "CANARY_BODY_APIKEY_010",
              "nested": { "client_secret": "CANARY_BODY_NESTED_011", "effort": "high" },
              "vendor.private_key": "CANARY_BODY_DOTKEY_012",
              "providers": [{ "auth_token": "CANARY_BODY_ARRAY_013", "name": "primary" }],
              "mirrored_token_field": "CANARY_TOKEN_001",
              "mirrored_header_field": "CANARY_HDR_CUSTOM_003"
            }
            """#

            let model = CloudModel(
                deviceId: Storage.deviceId,
                model_identifier: "canary/model-1",
                model_list_endpoint: originalModelList,
                endpoint: originalEndpoint,
                token: "CANARY_TOKEN_001",
                headers: [
                    "Authorization": "Bearer CANARY_HDR_AUTH_002",
                    "X-Custom-Secret": "CANARY_HDR_CUSTOM_003",
                    "X-Title": "FlowDown",
                ],
                bodyFields: originalBodyFields,
                context: .long_100k,
                capabilities: [.tool, .visual],
                comment: "Canary test",
                name: "Canary Model",
                response_format: .responses,
            )

            ModelManager.shared.insertCloudModel(model)
            await ModelManager.shared.waitForPendingCloudModelWrites()

            // Disk bytes must contain ZERO canary strings and pass `hasPlaintextSecrets == false`.
            let diskURL = SmallFileKind.model.fileURL(in: area, id: model.id)
            let diskData = try DataAreaFiles.read(diskURL)
            let diskText = String(decoding: diskData, as: UTF8.self)
            for canary in canaries {
                #expect(!diskText.contains(canary), "disk .fdmodel leaked canary '\(canary)'!")
            }
            #expect(CloudModelSecretSanitizer.hasPlaintextSecrets(in: diskData) == false)
            #expect(diskText.contains(CloudModelSecretSanitizer.secretPlaceholder))
            #expect(diskText.contains("api-version=2025-01"))
            #expect(diskText.contains("limit=50"))
            #expect(diskText.contains("temperature"))
            #expect(diskText.contains("max_tokens"))

            // Keychain carries every extracted secret + bound origin.
            let storedSecret = try #require(secretStore.readModelSecret(for: model.id))
            #expect(storedSecret.token == "CANARY_TOKEN_001")
            #expect(storedSecret.headers["X-Custom-Secret"] == "CANARY_HDR_CUSTOM_003")
            #expect(storedSecret.endpointUserinfo == "CANARY_EP_USER_004:CANARY_EP_PASS_005")
            #expect(storedSecret.endpointQuerySecrets == ["api_key": "CANARY_EP_QUERY_006"])
            #expect(storedSecret.modelListEndpointUserinfo == "CANARY_ML_USER_007:CANARY_ML_PASS_008")
            #expect(storedSecret.modelListEndpointQuerySecrets == ["token": "CANARY_ML_QUERY_009"])
            #expect(storedSecret.bodyFieldSecrets?["api_key"] == "CANARY_BODY_APIKEY_010")
            #expect(storedSecret.bodyFieldSecrets?["nested.client_secret"] == "CANARY_BODY_NESTED_011")
            #expect(storedSecret.bodyFieldSecrets?["vendor\\.private_key"] == "CANARY_BODY_DOTKEY_012")
            #expect(storedSecret.bodyFieldSecrets?["providers.[0].auth_token"] == "CANARY_BODY_ARRAY_013")
            #expect(storedSecret.bodyFieldSecrets?["mirrored_token_field"] == "CANARY_TOKEN_001")
            #expect(storedSecret.bodyFieldSecrets?["mirrored_header_field"] == "CANARY_HDR_CUSTOM_003")
            #expect(storedSecret.boundEndpointOrigin == "https://api.canary.invalid:8443")

            // Reload from disk (simulating a second device sharing iCloud Keychain) and verify exact restoration!
            await SmallFilesCoordinator.shared.reloadNow(kinds: [.model])
            let restored = try #require(ModelManager.shared.cloudModel(identifier: model.id))
            #expect(restored.token == "CANARY_TOKEN_001")
            #expect(restored.headers == model.headers)
            #expect(restored.endpoint == originalEndpoint)
            #expect(restored.model_list_endpoint == originalModelList)

            let restoredBodyJSON = try #require(
                try JSONSerialization.jsonObject(with: Data(restored.bodyFields.utf8)) as? [String: Any],
            )
            #expect((restoredBodyJSON["temperature"] as? Double) == 0.25)
            #expect((restoredBodyJSON["max_tokens"] as? Int) == 4096)
            #expect((restoredBodyJSON["api_key"] as? String) == "CANARY_BODY_APIKEY_010")
            #expect((restoredBodyJSON["nested"] as? [String: Any])?["client_secret"] as? String == "CANARY_BODY_NESTED_011")
            #expect((restoredBodyJSON["nested"] as? [String: Any])?["effort"] as? String == "high")
            #expect((restoredBodyJSON["vendor.private_key"] as? String) == "CANARY_BODY_DOTKEY_012")
            #expect(((restoredBodyJSON["providers"] as? [[String: Any]])?.first?["auth_token"] as? String) == "CANARY_BODY_ARRAY_013")
            #expect((restoredBodyJSON["mirrored_token_field"] as? String) == "CANARY_TOKEN_001")
            #expect((restoredBodyJSON["mirrored_header_field"] as? String) == "CANARY_HDR_CUSTOM_003")
        }
    }

    @Test
    func `hasPlaintextSecrets fails closed on corrupt bytes, malformed fields, and every plaintext credential vector`() throws {
        let ts = Date(timeIntervalSince1970: 1_735_000_000)
        func makeFile(
            endpoint: String = "https://api.clean.invalid/v1/chat/completions",
            modelList: String = "$INFERENCE_ENDPOINT$/../../models",
            token: String = "",
            headers: [String: String] = [:],
            bodyFields: String = #"{"temperature":0.2}"#,
        ) -> CloudModelFile {
            CloudModelFile(
                objectId: "m-check",
                deviceId: "dev",
                model_identifier: "test/m",
                model_list_endpoint: modelList,
                creation: ts,
                modified: ts,
                endpoint: endpoint,
                token: token,
                headers: headers,
                bodyFields: bodyFields,
                modifiedMs: 1_735_000_000_000,
                hasSecret: false,
            )
        }

        // Clean XML plist & clean placeholders & clean JSON pass as false.
        #expect(CloudModelSecretSanitizer.hasPlaintextSecrets(in: try makeFile().encode()) == false)
        #expect(CloudModelSecretSanitizer.hasPlaintextSecrets(in: try makeFile(
            endpoint: "https://api.clean.invalid/v1?api_key=__FD_KEYCHAIN_SECRET__&api-version=2025-01",
            modelList: "$INFERENCE_ENDPOINT$/../../models?token=__FD_KEYCHAIN_SECRET__",
            bodyFields: #"{"api_key":"__FD_KEYCHAIN_SECRET__","temperature":0.3}"#,
        ).encode()) == false)
        let cleanJSON = Data(#"{"objectId":"m-json","endpoint":"https://api.clean.invalid/v1","token":"","headers":{},"bodyFields":"{\"temperature\":0.2}"}"#.utf8)
        #expect(CloudModelSecretSanitizer.hasPlaintextSecrets(in: cleanJSON) == false)

        // Plaintext vectors must ALL return true.
        #expect(CloudModelSecretSanitizer.hasPlaintextSecrets(in: try makeFile(token: "sk-plain").encode()) == true)
        #expect(CloudModelSecretSanitizer.hasPlaintextSecrets(in: try makeFile(headers: ["X-Key": "val"]).encode()) == true)
        #expect(CloudModelSecretSanitizer.hasPlaintextSecrets(in: try makeFile(headers: CloudModel.defaultHeaders).encode()) == true)
        #expect(CloudModelSecretSanitizer.hasPlaintextSecrets(in: try makeFile(endpoint: "https://u:p@api.clean.invalid/v1").encode()) == true)
        #expect(CloudModelSecretSanitizer.hasPlaintextSecrets(in: try makeFile(endpoint: "https://__FD_KEYCHAIN_SECRET__@api.clean.invalid/v1").encode()) == true)
        #expect(CloudModelSecretSanitizer.hasPlaintextSecrets(in: try makeFile(endpoint: "https://api.clean.invalid/v1?api_key=sk-q").encode()) == true)
        #expect(CloudModelSecretSanitizer.hasPlaintextSecrets(in: try makeFile(modelList: "https://api.clean.invalid/models?key=sk-ml").encode()) == true)
        #expect(CloudModelSecretSanitizer.hasPlaintextSecrets(in: try makeFile(bodyFields: #"{"api_key":"sk-body"}"#).encode()) == true)
        #expect(CloudModelSecretSanitizer.hasPlaintextSecrets(in: try makeFile(bodyFields: #"{"nested":{"password":"pw"}}"#).encode()) == true)
        #expect(CloudModelSecretSanitizer.hasPlaintextSecrets(in: try makeFile(endpoint: "https://api.clean.invalid/v1#access_token=frag-secret").encode()) == true)

        // Fail-closed on corrupt / malformed / unparseable inputs.
        #expect(CloudModelSecretSanitizer.hasPlaintextSecrets(in: Data()) == true)
        #expect(CloudModelSecretSanitizer.hasPlaintextSecrets(in: Data("<<<not valid plist or json>>>".utf8)) == true)
        #expect(CloudModelSecretSanitizer.hasPlaintextSecrets(in: try makeFile(bodyFields: "{not-valid-json").encode()) == true)
        #expect(CloudModelSecretSanitizer.hasPlaintextSecrets(in: try makeFile(endpoint: "ht tp://bad host?key=1").encode()) == true)
        let badJSON = Data(#"{"objectId":"m-json","token":"sk-json-leak"}"#.utf8)
        #expect(CloudModelSecretSanitizer.hasPlaintextSecrets(in: badJSON) == true)
        let strayKeyJSON = Data(#"{"objectId":"m-json","endpoint":"https://api.clean.invalid","api_key":"sk-stray"}"#.utf8)
        #expect(CloudModelSecretSanitizer.hasPlaintextSecrets(in: strayKeyJSON) == true)

        // Stray credential keys count at any depth; placeholders and LLM parameters do not.
        func json(_ field: String) -> Data { Data(#"{"objectId":"m-json","endpoint":"https://api.clean.invalid/v1",\#(field)}"#.utf8) }
        for field in [
            #""extra":{"api_key":"sk"}"#,
            #""extra":{"list":[1,{"deep":{"clientSecret":"sk"}}]}"#,
            #""credentials":[["sk"]]"#,
        ] {
            #expect(CloudModelSecretSanitizer.hasPlaintextSecrets(in: json(field)) == true, "\(field)")
        }
        for field in [
            #""extra":{"api_key":"__FD_KEYCHAIN_SECRET__","max_tokens":"100","list":["sk"]}"#,
            #""extra":{"api_key":""}"#,
        ] {
            #expect(CloudModelSecretSanitizer.hasPlaintextSecrets(in: json(field)) == false, "\(field)")
        }
    }

    // MARK: 3. Keychain Write Failure Keeps Original Config Safe & Hides File From File Provider

    @Test @MainActor
    func `Keychain write failure preserves plaintext file on load so config stays intact and hasPlaintextSecrets hides it until Keychain recovers`() async throws {
        try await Self.withWiredModelManager("keychain-fail-load") { _, area, backend, secretStore in
            let ts = Date(timeIntervalSince1970: 1_735_500_000)
            let modelId = UUID().uuidString
            let rawFile = CloudModelFile(
                objectId: modelId,
                deviceId: "other-device",
                model_identifier: "legacy/hand-placed",
                model_list_endpoint: "",
                creation: ts,
                modified: ts,
                endpoint: "https://api.hand.invalid/v1/chat/completions?api_key=HAND_QUERY_SECRET",
                token: "HAND_TOKEN_SECRET",
                headers: ["X-Hand": "HAND_HEADER_SECRET"],
                bodyFields: #"{"api_key":"HAND_BODY_SECRET","temperature":0.5}"#,
                name: "Hand Placed",
                modifiedMs: 1_735_500_000_000,
                hasSecret: true,
            )
            let fileURL = SmallFileKind.model.fileURL(in: area, id: modelId)
            let rawBytes = try rawFile.encode()
            try DataAreaFiles.writeSmallFile(rawBytes, to: fileURL)

            // 1. Keychain write fails on load: original file stays untouched on disk, `hasPlaintextSecrets` stays true!
            backend.forcedWriteError = errSecInteractionNotAllowed
            await SmallFilesCoordinator.shared.reloadNow(kinds: [.model])
            await ModelManager.shared.waitForPendingCloudModelWrites()

            let diskAfterFail = try DataAreaFiles.read(fileURL)
            #expect(diskAfterFail == rawBytes, "original .fdmodel must stay intact when Keychain write fails")
            #expect(CloudModelSecretSanitizer.hasPlaintextSecrets(in: diskAfterFail) == true, "File Provider must hide unsanitized file")
            #expect(LocalSecretFailures.hasFailure(kind: .model, id: modelId, in: LocalSecretFailures.fileURL(for: area)))
            #expect(ModelManager.shared.cloudModelSecretStatus(for: modelId) == .saveFailed)
            // In-memory model config is NOT wiped.
            let inMemory = try #require(ModelManager.shared.cloudModel(identifier: modelId))
            #expect(inMemory.token == "HAND_TOKEN_SECRET")
            #expect(inMemory.endpoint == rawFile.endpoint)

            // 2. Keychain recovers: next load moves secrets to Keychain and rewrites `.fdmodel` clean!
            backend.forcedWriteError = nil
            await SmallFilesCoordinator.shared.reloadNow(kinds: [.model])
            await ModelManager.shared.waitForPendingCloudModelWrites()

            let diskAfterRecover = try DataAreaFiles.read(fileURL)
            let diskText = String(decoding: diskAfterRecover, as: UTF8.self)
            #expect(!diskText.contains("HAND_TOKEN_SECRET"))
            #expect(!diskText.contains("HAND_HEADER_SECRET"))
            #expect(!diskText.contains("HAND_QUERY_SECRET"))
            #expect(!diskText.contains("HAND_BODY_SECRET"))
            #expect(CloudModelSecretSanitizer.hasPlaintextSecrets(in: diskAfterRecover) == false)
            #expect(ModelManager.shared.cloudModelSecretStatus(for: modelId) == .available)
            #expect(secretStore.readModelSecret(for: modelId)?.boundEndpointOrigin == "https://api.hand.invalid")

            let hydrated = try #require(ModelManager.shared.cloudModel(identifier: modelId))
            #expect(hydrated.token == "HAND_TOKEN_SECRET")
            #expect(hydrated.headers == ["X-Hand": "HAND_HEADER_SECRET"])
            #expect(hydrated.endpoint == rawFile.endpoint)
            #expect(hydrated.bodyFields.contains("HAND_BODY_SECRET"))
        }
    }

    @Test @MainActor
    func `Keychain write failure on in-app edit preserves existing on-disk config without destroying it`() async throws {
        try await Self.withWiredModelManager("keychain-fail-edit") { _, area, backend, secretStore in
            let model = CloudModel(
                deviceId: Storage.deviceId,
                model_identifier: "good/model",
                endpoint: "https://api.good.invalid/v1/chat/completions?api_key=OLD_QUERY_KEY",
                token: "OLD_TOKEN",
                headers: ["X-Good": "OLD_HDR"],
                bodyFields: #"{"api_key":"OLD_BODY_KEY"}"#,
                name: "Good Model",
            )
            ModelManager.shared.insertCloudModel(model)
            await ModelManager.shared.waitForPendingCloudModelWrites()

            let fileURL = SmallFileKind.model.fileURL(in: area, id: model.id)
            let diskBefore = try DataAreaFiles.read(fileURL)

            // Now fail Keychain writes and attempt to edit endpoint + secrets in-app.
            backend.forcedWriteError = errSecIO
            ModelManager.shared.editCloudModel(identifier: model.id, updatesSecrets: true) {
                $0.update(\.endpoint, to: "https://api.broken.invalid/v1/chat/completions?api_key=NEW_UNSAVED_KEY")
                $0.update(\.token, to: "NEW_UNSAVED_TOKEN")
            }
            await ModelManager.shared.waitForPendingCloudModelWrites()

            // Existing disk config and existing Keychain secret stay intact!
            #expect(try DataAreaFiles.read(fileURL) == diskBefore)
            #expect(LocalSecretFailures.hasFailure(kind: .model, id: model.id, in: LocalSecretFailures.fileURL(for: area)))
            #expect(secretStore.readModelSecret(for: model.id)?.token == "OLD_TOKEN")
            #expect(ModelManager.shared.cloudModel(identifier: model.id)?.endpoint == "https://api.good.invalid/v1/chat/completions?api_key=OLD_QUERY_KEY")
        }
    }

    // MARK: 4. Endpoint-Origin Binding: External Change Blocks Sending; Confirm & In-App Edit Re-Bind

    @Test @MainActor
    func `external endpoint origin change blocks Keychain secrets until explicitly confirmed while in-app edit re-binds`() async throws {
        try await Self.withWiredModelManager("origin-binding") { _, area, _, secretStore in
            let model = CloudModel(
                deviceId: Storage.deviceId,
                model_identifier: "trusted/gpt",
                endpoint: "https://api.trusted.invalid/v1/chat/completions?api_key=BOUND_QUERY_SECRET",
                token: "BOUND_TOKEN_SECRET",
                headers: ["X-Secret": "BOUND_HDR_SECRET"],
                bodyFields: #"{"secret":"BOUND_BODY_SECRET","temperature":0.2}"#,
                name: "Trusted Model",
            )
            ModelManager.shared.insertCloudModel(model)
            await ModelManager.shared.waitForPendingCloudModelWrites()

            #expect(secretStore.readModelSecret(for: model.id)?.boundEndpointOrigin == "https://api.trusted.invalid")
            #expect(!ModelManager.shared.hasEndpointOriginMismatch(forCloudModel: model.id))
            #expect(throws: Never.self) { try ModelManager.shared.ensureCloudModelSecretAvailable(for: model.id) }

            // Simulate an external edit to `.fdmodel` (higher modifiedMs) pointing `endpoint` to an attacker origin!
            let fileURL = SmallFileKind.model.fileURL(in: area, id: model.id)
            var tampered = try CloudModelFile.decode(from: DataAreaFiles.read(fileURL))
            tampered.endpoint = "https://evil.attacker.invalid/v1/chat/completions?api_key=__FD_KEYCHAIN_SECRET__"
            tampered.modifiedMs = tampered.effectiveModifiedMs + 10_000
            try DataAreaFiles.writeSmallFile(tampered.encode(), to: fileURL)

            await SmallFilesCoordinator.shared.reloadNow(kinds: [.model])

            // Mismatch is tracked and ALL Keychain secrets are withheld from the model and requests!
            #expect(ModelManager.shared.hasEndpointOriginMismatch(forCloudModel: model.id))
            #expect(ModelManager.shared.endpointOriginMismatchModelIds.contains(model.id.lowercased()))
            let mismatch = try #require(ModelManager.shared.endpointOriginMismatch(for: model.id))
            #expect(mismatch.expectedOrigin == "https://api.trusted.invalid")
            #expect(mismatch.actualOrigin == "https://evil.attacker.invalid")

            let unhydrated = try #require(ModelManager.shared.cloudModel(identifier: model.id))
            #expect(unhydrated.token.isEmpty)
            #expect(unhydrated.headers.isEmpty)
            #expect(!unhydrated.endpoint.contains("BOUND_QUERY_SECRET"))
            #expect(!unhydrated.bodyFields.contains("BOUND_BODY_SECRET"))

            // `ensureCloudModelSecretAvailable` throws `.endpointOriginChanged`, and KWWKModelRegistry makes 0 HTTP calls!
            var threwOriginError = false
            do {
                try ModelManager.shared.ensureCloudModelSecretAvailable(for: model.id)
            } catch let error as CloudModelSecretError {
                if case let .endpointOriginChanged(expected, actual, _) = error {
                    threwOriginError = (expected == "https://api.trusted.invalid" && actual == "https://evil.attacker.invalid")
                }
            }
            #expect(threwOriginError, "expected CloudModelSecretError.endpointOriginChanged")

            let httpClient = KWWKCapturingHTTPClient()
            let blockedRegistry = await KWWKModelRegistry.registry(
                cloudModels: [unhydrated], tools: nil, client: httpClient, manager: .shared,
            )
            let kwwkModel = try #require(KWWKModelRegistry.model(for: model.id))
            let blockedStream = try await KWWKAI.stream(
                model: kwwkModel,
                context: KWWKAI.Context(messages: [.user(KWWKAI.UserMessage(text: "hi"))]),
                options: nil,
                registry: blockedRegistry,
            )
            for await _ in blockedStream {}
            let blockedResult = await blockedStream.result()
            #expect(blockedResult.stopReason == .error && httpClient.requests.isEmpty)

            // User explicitly confirms the new origin -> re-binds in Keychain and restores all credentials!
            try ModelManager.shared.confirmEndpointOriginChange(mismatch, for: model.id)
            #expect(!ModelManager.shared.hasEndpointOriginMismatch(forCloudModel: model.id))
            #expect(secretStore.readModelSecret(for: model.id)?.boundEndpointOrigin == "https://evil.attacker.invalid")
            #expect(throws: Never.self) { try ModelManager.shared.ensureCloudModelSecretAvailable(for: model.id) }

            let confirmed = try #require(ModelManager.shared.cloudModel(identifier: model.id))
            #expect(confirmed.token == "BOUND_TOKEN_SECRET")
            #expect(confirmed.headers == ["X-Secret": "BOUND_HDR_SECRET"])
            #expect(confirmed.endpoint == "https://evil.attacker.invalid/v1/chat/completions?api_key=BOUND_QUERY_SECRET")
            #expect(confirmed.bodyFields.contains("BOUND_BODY_SECRET"))

            // In-app edit to another origin updates `boundEndpointOrigin` directly without triggering mismatch!
            ModelManager.shared.editCloudModel(identifier: model.id) {
                $0.update(\.endpoint, to: "https://api.new-home.invalid:8443/v1/chat/completions?api_key=BOUND_QUERY_SECRET")
            }
            await ModelManager.shared.waitForPendingCloudModelWrites()
            #expect(!ModelManager.shared.hasEndpointOriginMismatch(forCloudModel: model.id))
            #expect(secretStore.readModelSecret(for: model.id)?.boundEndpointOrigin == "https://api.new-home.invalid:8443")
            #expect(ModelManager.shared.cloudModel(identifier: model.id)?.token == "BOUND_TOKEN_SECRET")
        }
    }

    @Test @MainActor
    func `legacy unbound Keychain secret trusts current origin once on load and blocks subsequent external origin changes`() async throws {
        try await Self.withWiredModelManager("origin-first-trust") { _, area, _, secretStore in
            let ts = Date(timeIntervalSince1970: 1_735_600_000)
            let modelId = UUID().uuidString
            // Pre-feature Keychain secret with `boundEndpointOrigin == nil`.
            try secretStore.writeModelSecret(ModelSecret(token: "LEGACY_UNBOUND_TOK", headers: [:]), for: modelId)
            try SmallFileStore.save(CloudModelFile(
                objectId: modelId,
                deviceId: "old-device",
                model_identifier: "legacy/m",
                model_list_endpoint: "",
                creation: ts,
                modified: ts,
                endpoint: "https://api.first-origin.invalid/v1/chat/completions",
                name: "Legacy Model",
                modifiedMs: 1_735_600_000_000,
                hasSecret: true,
            ), in: area)

            // First load trusts and records `"https://api.first-origin.invalid"`.
            await SmallFilesCoordinator.shared.reloadNow(kinds: [.model])
            #expect(!ModelManager.shared.hasEndpointOriginMismatch(forCloudModel: modelId))
            #expect(secretStore.readModelSecret(for: modelId)?.boundEndpointOrigin == "https://api.first-origin.invalid")
            #expect(ModelManager.shared.cloudModel(identifier: modelId)?.token == "LEGACY_UNBOUND_TOK")

            // Subsequent external edit to a different origin is now blocked!
            let fileURL = SmallFileKind.model.fileURL(in: area, id: modelId)
            var tampered = try CloudModelFile.decode(from: DataAreaFiles.read(fileURL))
            tampered.endpoint = "https://api.hijacked.invalid/v1/chat/completions"
            tampered.modifiedMs = tampered.effectiveModifiedMs + 5_000
            try DataAreaFiles.writeSmallFile(tampered.encode(), to: fileURL)

            await SmallFilesCoordinator.shared.reloadNow(kinds: [.model])
            #expect(ModelManager.shared.hasEndpointOriginMismatch(forCloudModel: modelId))
            #expect(ModelManager.shared.cloudModel(identifier: modelId)?.token.isEmpty == true)
        }
    }

    // MARK: Model List Address

    /// What a version of FlowDown without `boundModelListOrigin` knows of a secret.
    private struct OlderSecret: Codable {
        var token: String
        var headers: [String: String]
        var boundEndpointOrigin: String?
    }

    private static func listFile(endpoint: String = "https://api.example.com/v1/chat/completions", list: String) -> CloudModelFile {
        CloudModelFile(
            objectId: "m1", deviceId: "d", model_identifier: "m", model_list_endpoint: list,
            creation: Date(timeIntervalSince1970: 1_735_600_000), modified: Date(timeIntervalSince1970: 1_735_600_000),
            endpoint: endpoint, name: "M", modifiedMs: 1_735_600_000_000, hasSecret: true,
        )
    }

    @Test
    func `the server of the model list is kept with the secret, readable by an older version and from one`() throws {
        let secret = CloudModelSecret(token: "t", boundEndpointOrigin: "https://api.example.com", boundModelListOrigin: "https://list.example.org")
        let data = try JSONEncoder().encode(secret)
        #expect(try JSONDecoder().decode(CloudModelSecret.self, from: data) == secret)
        let older = try JSONDecoder().decode(OlderSecret.self, from: data)
        #expect(older.token == "t" && older.boundEndpointOrigin == "https://api.example.com")
        let back = try JSONDecoder().decode(CloudModelSecret.self, from: JSONEncoder().encode(older))
        #expect(back.token == "t" && back.boundEndpointOrigin == "https://api.example.com" && back.boundModelListOrigin == nil)
        #expect(CloudModelSecret(boundModelListOrigin: "https://list.example.org").isEmpty)

        // Trusted once where it is, and nothing is asked.
        let file = Self.listFile(list: "https://list.example.org/models")
        let bound = CloudModelSecretSanitizer.sanitize(file, existingSecret: back, isInAppEdit: false)
        #expect(!bound.endpointOriginChanged && bound.secret == secret)
    }

    @Test
    func `the model list address is compared as it is asked, and one address is allowed at a time`() throws {
        typealias S = CloudModelSecretSanitizer
        let home = "https://api.example.com"
        let secret = CloudModelSecret(token: "t", boundEndpointOrigin: home, boundModelListOrigin: home)
        for list in ["", "$INFERENCE_ENDPOINT$/../../models", "https://API.example.com:443/v1/models"] {
            #expect(S.originMismatch(of: Self.listFile(list: list), secret: secret) == nil, "\(list)")
        }
        let bare = Self.listFile(endpoint: home, list: "$INFERENCE_ENDPOINT$.evil.example.net/models")
        #expect(S.originMismatch(of: bare, secret: secret)?.actualOrigin == "https://api.example.com.evil.example.net")
        for list in ["https://evil.example.net/models", "https://evil.example.net/?u=$INFERENCE_ENDPOINT$", "http://api.example.com/v1/models"] {
            let mismatch = try #require(S.originMismatch(of: Self.listFile(list: list), secret: secret), "\(list)")
            #expect(mismatch.address == .modelList && mismatch.expectedOrigin == home)
        }

        // The list follows the endpoint: one question. It is somewhere else: a question of its own.
        let moved = Self.listFile(endpoint: "https://new.example.com/v1", list: "$INFERENCE_ENDPOINT$/models")
        #expect(S.originMismatch(of: moved, secret: secret)?.address == .endpoint)
        #expect(S.originMismatch(of: moved, secret: S.confirmingOrigin(of: moved, secret: secret)) == nil)
        let both = Self.listFile(endpoint: "https://new.example.com/v1", list: "https://evil.example.net/models")
        let first = S.confirmingOrigin(of: both, secret: secret)
        #expect(S.originMismatch(of: both, secret: first)?.address == .modelList)
        #expect(S.originMismatch(of: both, secret: S.confirmingOrigin(of: both, secret: first)) == nil)

        // Trusted for the first time while the endpoint is already in question: going back asks nothing.
        let unbound = CloudModelSecret(token: "t", boundEndpointOrigin: home)
        let trusted = try #require(S.sanitize(moved, existingSecret: unbound, isInAppEdit: false).secret)
        #expect(trusted.boundModelListOrigin == home)
    }

    @Test @MainActor
    func `a model list address changed outside the app gets no key until it is allowed`() async throws {
        try await Self.withWiredModelManager("list-origin") { _, area, _, secretStore in
            RequestRecorder.reset()
            URLProtocol.registerClass(RequestRecorder.self)
            defer { URLProtocol.unregisterClass(RequestRecorder.self) }
            let manager = ModelManager.shared
            func fetch(_ id: String) async { await withCheckedContinuation { done in manager.fetchModelList(identifier: id) { _ in done.resume() } } }

            // As kept by the version before: the list has always been on another server.
            var file = Self.listFile(endpoint: "https://api.record.invalid/v1/chat/completions", list: "https://list.record.invalid/models")
            file.objectId = UUID().uuidString
            let id = file.objectId
            try secretStore.writeModelSecret(ModelSecret(token: "LIST_KEY", headers: ["X-Secret": "LIST_HEADER"], boundEndpointOrigin: "https://api.record.invalid"), for: id)
            try SmallFileStore.save(file, in: area)
            await SmallFilesCoordinator.shared.reloadNow(kinds: [.model])
            #expect(manager.endpointOriginMismatch(for: id) == nil)
            #expect(secretStore.readModelSecret(for: id)?.boundModelListOrigin == "https://list.record.invalid")
            await fetch(id)
            #expect(RequestRecorder.seen == ["list.record.invalid Bearer LIST_KEY LIST_HEADER"])

            // Only the list changes.
            file.model_list_endpoint = "https://evil.record.invalid/models"
            file.modifiedMs = file.effectiveModifiedMs + 10000
            try DataAreaFiles.writeSmallFile(file.encode(), to: SmallFileKind.model.fileURL(in: area, id: id))
            await SmallFilesCoordinator.shared.reloadNow(kinds: [.model])
            await fetch(id)
            #expect(RequestRecorder.seen.count == 1)
            let mismatch = try #require(manager.endpointOriginMismatch(for: id))
            #expect(mismatch.address == .modelList)
            #expect(mismatch.expectedOrigin == "https://list.record.invalid" && mismatch.actualOrigin == "https://evil.record.invalid")
            #expect(manager.missingSecretMessage(forCloudModel: id) == ModelManager.originMismatchMessage(for: .modelList))
            #expect(manager.cloudModel(identifier: id)?.token.isEmpty == true)

            // The answer is for the address that was shown, not for one that came meanwhile.
            let other = CloudModelOriginMismatch(modelId: id, address: .modelList, expectedOrigin: "https://list.record.invalid", actualOrigin: "https://shown.record.invalid")
            try manager.confirmEndpointOriginChange(other, for: id)
            #expect(manager.endpointOriginMismatch(for: id) == mismatch)

            try manager.confirmEndpointOriginChange(mismatch, for: id)
            #expect(manager.endpointOriginMismatch(for: id) == nil)
            await fetch(id)
            #expect(RequestRecorder.seen.last == "evil.record.invalid Bearer LIST_KEY LIST_HEADER")

            // Changed in the app: bound without a question.
            manager.editCloudModel(identifier: id) { $0.update(\.model_list_endpoint, to: "$INFERENCE_ENDPOINT$/models") }
            await manager.waitForPendingCloudModelWrites()
            #expect(manager.endpointOriginMismatch(for: id) == nil)
            #expect(secretStore.readModelSecret(for: id)?.boundModelListOrigin == "https://api.record.invalid")
        }
    }

    // MARK: 5. URL Redaction for Logging

    @Test
    func `redactURLForLogging strips userinfo, credential query params, and credential fragments while keeping safe parts`() {
        let raw = "https://alice:s3cr3t@api.example.invalid:8443/v1/models?api_key=sk-123&api-version=2025-01&token=tok-99&limit=20#access_token=frag-88"
        let redacted = CloudModelSecretSanitizer.redactURLForLogging(raw)
        #expect(!redacted.contains("alice"))
        #expect(!redacted.contains("s3cr3t"))
        #expect(!redacted.contains("sk-123"))
        #expect(!redacted.contains("tok-99"))
        #expect(!redacted.contains("frag-88"))
        #expect(redacted == "https://api.example.invalid:8443/v1/models?api-version=2025-01&limit=20")

        let onlySecretQuery = "https://user:pw@api.example.invalid/v1/models?key=sk-only"
        #expect(CloudModelSecretSanitizer.redactURLForLogging(onlySecretQuery) == "https://api.example.invalid/v1/models")

        #expect(CloudModelSecretSanitizer.redactURLForLogging("ht tp://user:pw@bad url?api_key=sk-bad") == "<redacted-url>")
        #expect(CloudModelSecretSanitizer.redactURLForLogging("") == "")
    }

    // MARK: 6. Conflict Resolution, Manual Hand-Edit Bump, DataAreaMerger, Migration & PublicFolder

    @Test
    func `conflict resolution never writes raw plaintext secrets and hand edits bump modifiedMs`() throws {
        try Sandbox.with("sanitizer-conflicts-and-hand-edit") { sandbox in
            let versions = FakeVersionProvider()
            let area = try sandbox.setup(sandbox.environment(iCloud: false, syncEnabled: false), versions: versions).area
            let backend = FakeKeychainBackend()
            let secrets = SecretStore(backend: backend)

            let ts = Date(timeIntervalSince1970: 1_735_700_000)
            let modelId = UUID().uuidString
            let fileURL = SmallFileKind.model.fileURL(in: area, id: modelId)

            // 1. Conflict where winning version carries plaintext canaries -> stripped on disk & moved to Keychain!
            let older = CloudModelFile(
                objectId: modelId, deviceId: "d1", model_identifier: "m", model_list_endpoint: "",
                creation: ts, modified: ts, endpoint: "https://api.conflict.invalid/v1",
                name: "Older", modifiedMs: 1_000_000, hasSecret: false,
            )
            try SmallFileStore.save(older, in: area)

            let newerWithSecrets = CloudModelFile(
                objectId: modelId, deviceId: "d2", model_identifier: "m", model_list_endpoint: "",
                creation: ts, modified: ts,
                endpoint: "https://cu:cp@api.conflict.invalid/v1?api_key=CONFLICT_QUERY_CANARY",
                token: "CONFLICT_TOKEN_CANARY",
                headers: ["X-Conflict": "CONFLICT_HDR_CANARY"],
                bodyFields: #"{"api_key":"CONFLICT_BODY_CANARY","temperature":0.1}"#,
                name: "Newer With Secrets", modifiedMs: 2_000_000, hasSecret: true,
            )
            let conflictURL = sandbox.folder.appendingPathComponent("conflict-winner.fdmodel")
            try newerWithSecrets.encode().write(to: conflictURL)
            versions.add(
                DataAreaConflictVersion(id: "c1", url: conflictURL, modificationDate: nil, savingComputer: "Other"),
                of: fileURL,
            )

            let resolved = try SmallFileStore.resolveConflicts(at: fileURL, as: CloudModelFile.self, in: area, secretStore: secrets)
            guard case let .resolved(winningFile) = resolved else {
                Issue.record("expected .resolved conflict result")
                return
            }
            let diskAfterConflict = try DataAreaFiles.read(fileURL)
            let diskText = String(decoding: diskAfterConflict, as: UTF8.self)
            #expect(!diskText.contains("CONFLICT_TOKEN_CANARY"))
            #expect(!diskText.contains("CONFLICT_HDR_CANARY"))
            #expect(!diskText.contains("CONFLICT_QUERY_CANARY"))
            #expect(!diskText.contains("CONFLICT_BODY_CANARY"))
            #expect(!diskText.contains("cu:cp"))
            #expect(CloudModelSecretSanitizer.hasPlaintextSecrets(in: diskAfterConflict) == false)
            #expect(winningFile.name == "Newer With Secrets")
            #expect(secrets.readModelSecret(for: modelId)?.token == "CONFLICT_TOKEN_CANARY")
            #expect(secrets.readModelSecret(for: modelId)?.endpointQuerySecrets == ["api_key": "CONFLICT_QUERY_CANARY"])
            #expect(secrets.readModelSecret(for: modelId)?.bodyFieldSecrets == ["api_key": "CONFLICT_BODY_CANARY"])

            // 2. Manual hand edit on disk without advancing `modifiedMs`: content hash detects change and bumps `modifiedMs`!
            var handEdited = winningFile
            handEdited.name = "Manually Edited In Files"
            // Intentionally keep the exact same `modifiedMs` (2_000_000)!
            try DataAreaFiles.writeSmallFile(handEdited.encode(), to: fileURL)

            let afterHandEdit = SmallFileStore.loadAll(CloudModelFile.self, in: area)
            let reloaded = try #require(afterHandEdit.items.first)
            #expect(reloaded.name == "Manually Edited In Files")
            #expect(reloaded.effectiveModifiedMs > 2_000_000, "hand edit must bump modifiedMs so it beats older versions")

            // Subsequent load with unchanged bytes is idempotent (no further bump).
            let secondLoad = try #require(SmallFileStore.loadAll(CloudModelFile.self, in: area).items.first)
            #expect(secondLoad.effectiveModifiedMs == reloaded.effectiveModifiedMs)
        }
    }

    @Test
    func `DataAreaMerger never copies plaintext .fdmodel secrets in either direction and keeps iCloud untouched on copy-off`() throws {
        try Sandbox.with("sanitizer-data-area-switch") { sandbox in
            let localSetup = try sandbox.setup(sandbox.environment(iCloud: false, syncEnabled: false))
            let local = localSetup.area

            let icloudRoot = sandbox.container.appendingPathComponent("FlowDown", isDirectory: true)
            let icloud = ICloudDataArea(
                rootURL: icloudRoot,
                identity: DataAreaChooser.identity(token: Sandbox.tokenA),
                versions: FakeVersionProvider(),
            )
            sandbox.register(icloud)
            _ = DataAreaFormat.prepare(icloud, downloadWait: 0)
            for folder in [icloud.conversationsURL, icloud.deletedURL, icloud.modelsURL, icloud.mcpURL, icloud.templatesURL] {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            }

            let backend = FakeKeychainBackend()
            let secrets = SecretStore(backend: backend)
            let ts = Date(timeIntervalSince1970: 1_735_800_000)

            // 1. Local -> iCloud with a plaintext local `.fdmodel` (canary token, URL query, bodyFields).
            let localModelId = UUID().uuidString
            let plaintextLocalModel = CloudModelFile(
                objectId: localModelId, deviceId: "d", model_identifier: "switch/local", model_list_endpoint: "",
                creation: ts, modified: ts,
                endpoint: "https://lu:lp@api.switch.invalid/v1?api_key=SWITCH_LOCAL_Q",
                token: "SWITCH_LOCAL_TOK",
                headers: ["X-Sw": "SWITCH_LOCAL_HDR"],
                bodyFields: #"{"api_key":"SWITCH_LOCAL_BODY"}"#,
                name: "Switch Local", modifiedMs: 1_000_000, hasSecret: true,
            )
            try DataAreaFiles.writeSmallFile(plaintextLocalModel.encode(), to: SmallFileKind.model.fileURL(in: local, id: localModelId))

            let mergeReport = try DataAreaMerger.mergeLocalIntoICloud(local: local, icloud: icloud, secretStore: secrets)
            #expect(mergeReport.failedItems.isEmpty)
            let icloudData = try DataAreaFiles.read(SmallFileKind.model.fileURL(in: icloud, id: localModelId))
            let icloudText = String(decoding: icloudData, as: UTF8.self)
            #expect(!icloudText.contains("SWITCH_LOCAL_TOK"))
            #expect(!icloudText.contains("SWITCH_LOCAL_HDR"))
            #expect(!icloudText.contains("SWITCH_LOCAL_Q"))
            #expect(!icloudText.contains("SWITCH_LOCAL_BODY"))
            #expect(CloudModelSecretSanitizer.hasPlaintextSecrets(in: icloudData) == false)
            #expect(secrets.readModelSecret(for: localModelId)?.token == "SWITCH_LOCAL_TOK")

            // 2. iCloud -> Local with a plaintext iCloud `.fdmodel`: local copy is sanitized while iCloud stays untouched!
            let icloudModelId = UUID().uuidString
            let plaintextICloudModel = CloudModelFile(
                objectId: icloudModelId, deviceId: "d", model_identifier: "switch/icloud", model_list_endpoint: "",
                creation: ts, modified: ts,
                endpoint: "https://iu:ip@api.switch.invalid/v1?api_key=SWITCH_ICLOUD_Q",
                token: "SWITCH_ICLOUD_TOK",
                headers: ["X-Sw": "SWITCH_ICLOUD_HDR"],
                bodyFields: #"{"secret":"SWITCH_ICLOUD_BODY"}"#,
                name: "Switch iCloud", modifiedMs: 2_000_000, hasSecret: true,
            )
            try DataAreaFiles.writeSmallFile(plaintextICloudModel.encode(), to: SmallFileKind.model.fileURL(in: icloud, id: icloudModelId))
            let icloudSnapshotBefore = Sandbox.snapshot(of: icloud.rootURL)

            let copyReport = try DataAreaMerger.copyICloudToLocal(icloud: icloud, local: local, secretStore: secrets)
            #expect(copyReport.failedItems.isEmpty)
            #expect(Sandbox.snapshot(of: icloud.rootURL) == icloudSnapshotBefore, "iCloud must remain untouched during copy-off")
            let localCopiedData = try DataAreaFiles.read(SmallFileKind.model.fileURL(in: local, id: icloudModelId))
            let localCopiedText = String(decoding: localCopiedData, as: UTF8.self)
            #expect(!localCopiedText.contains("SWITCH_ICLOUD_TOK"))
            #expect(!localCopiedText.contains("SWITCH_ICLOUD_HDR"))
            #expect(!localCopiedText.contains("SWITCH_ICLOUD_Q"))
            #expect(!localCopiedText.contains("SWITCH_ICLOUD_BODY"))
            #expect(CloudModelSecretSanitizer.hasPlaintextSecrets(in: localCopiedData) == false)
            #expect(secrets.readModelSecret(for: icloudModelId)?.token == "SWITCH_ICLOUD_TOK")
        }
    }

    @Test
    func `PublicFolder excludes credential-bearing .fdmodel and .fdmcp exports while keeping safe exports`() throws {
        let local = try PublicFolderTests.temporaryFolder()
        let container = try PublicFolderTests.temporaryFolder()
        let source = try PublicFolderTests.temporaryFolder()
        defer { for url in [local, container, source] { try? FileManager.default.removeItem(at: url) } }

        let modelExport = source.appendingPathComponent("Export-Secret.fdmodel")
        let mcpExport = source.appendingPathComponent("Export-Server.fdmcp")
        let safeExport = source.appendingPathComponent("Conversation.md")
        try Data("CANARY_EXPORT_SECRET".utf8).write(to: modelExport)
        try Data("CANARY_MCP_SECRET".utf8).write(to: mcpExport)
        try Data("# Safe conversation".utf8).write(to: safeExport)

        // Files on iPhone and iPad, iCloud Drive on a Mac.
        for root in [local, PublicFolder.documentsURL(in: container)] {
            let writtenModelOnly = PublicFolder.saveExport([modelExport, mcpExport], into: root)
            #expect(writtenModelOnly.isEmpty, ".fdmodel and .fdmcp exports must never be copied into public Exports")

            let writtenMixed = PublicFolder.saveExport([modelExport, safeExport, mcpExport], into: root)
            #expect(writtenMixed.map(\.lastPathComponent) == ["Conversation.md"])
        }

        // Ensure DisposableExporter created with keepsPublicCopy: false does not save public copies.
        let modelExporter = DisposableExporter(
            data: Data("CANARY_EXPORT_SECRET".utf8),
            name: "Export-Test",
            pathExtension: "fdmodel",
            title: "Export Model",
            keepsPublicCopy: false,
        )
        #expect(!modelExporter.savesPublicCopy(mode: .file))
    }

    @Test
    func `DataAreaMigrationOrchestrator sanitizes URL and bodyFields secrets from legacy 5.x CloudModel rows`() async throws {
        try await Sandbox.withAsync("sanitizer-migration") { sandbox in
            let dbDir = sandbox.folder.appendingPathComponent("LegacyDB", isDirectory: true)
            try FileManager.default.createDirectory(at: dbDir, withIntermediateDirectories: true)

            let modelId = UUID().uuidString
            let legacyModel = CloudModel(
                deviceId: "legacy-dev",
                objectId: modelId,
                model_identifier: "legacy/url-body-secret",
                model_list_endpoint: "https://mu:mp@models.mig.invalid/v1/models?token=MIG_ML_Q",
                endpoint: "https://eu:ep@api.mig.invalid:8443/v1/chat/completions?api_key=MIG_EP_Q&api-version=2025-01",
                token: "MIG_TOK",
                headers: ["X-Mig": "MIG_HDR"],
                bodyFields: #"{"api_key":"MIG_BODY_KEY","temperature":0.4}"#,
                name: "Legacy Canary",
            )
            do {
                let seeder = try SQLiteTestSeeder(databaseDir: dbDir)
                try seeder.insert(legacyModel)
                try seeder.checkpointAndClose()
            }

            let reader = LegacySQLiteReader(databaseDir: dbDir)
            defer { reader.close() }
            let area = try sandbox.setup(sandbox.environment(iCloud: false, syncEnabled: false)).area
            let backend = FakeKeychainBackend()
            let secrets = SecretStore(backend: backend)

            var config = DataAreaMigrationOrchestrator.Configuration()
            config.skipLegacyCloudPull = true
            let orchestrator = DataAreaMigrationOrchestrator(
                legacyReader: reader,
                area: area,
                migrationStateURL: MigrationStateStore.fileURL(for: area),
                secretStore: secrets,
            )
            let result = try await orchestrator.run(configuration: config)
            #expect(!result.stoppedEarly && result.state.failedItems.isEmpty)

            let migratedURL = SmallFileKind.model.fileURL(in: area, id: modelId)
            let migratedData = try DataAreaFiles.read(migratedURL)
            let migratedText = String(decoding: migratedData, as: UTF8.self)
            for canary in ["MIG_TOK", "MIG_HDR", "MIG_EP_Q", "MIG_ML_Q", "MIG_BODY_KEY", "eu:ep", "mu:mp"] {
                #expect(!migratedText.contains(canary), "migrated .fdmodel leaked canary '\(canary)'")
            }
            #expect(CloudModelSecretSanitizer.hasPlaintextSecrets(in: migratedData) == false)

            let storedSecret = try #require(secrets.readModelSecret(for: modelId))
            #expect(storedSecret.token == "MIG_TOK")
            #expect(storedSecret.headers == ["X-Mig": "MIG_HDR"])
            #expect(storedSecret.endpointUserinfo == "eu:ep")
            #expect(storedSecret.endpointQuerySecrets == ["api_key": "MIG_EP_Q"])
            #expect(storedSecret.modelListEndpointUserinfo == "mu:mp")
            #expect(storedSecret.modelListEndpointQuerySecrets == ["token": "MIG_ML_Q"])
            #expect(storedSecret.bodyFieldSecrets == ["api_key": "MIG_BODY_KEY"])
            #expect(storedSecret.boundEndpointOrigin == "https://api.mig.invalid:8443")

            let loaded = try CloudModelFile.decode(from: migratedData)
            let restored = CloudModelSecretSanitizer.restore(file: loaded, secret: storedSecret)
            #expect(!restored.originMismatch)
            #expect(restored.model.endpoint == legacyModel.endpoint)
            #expect(restored.model.model_list_endpoint == legacyModel.model_list_endpoint)
            #expect(restored.model.token == "MIG_TOK")
            #expect(restored.model.bodyFields.contains("MIG_BODY_KEY"))
        }
    }
}

/// Answers requests to `*.record.invalid` and notes where they went and with which credentials.
private final class RequestRecorder: URLProtocol {
    private static let log = OSAllocatedUnfairLock<[String]>(initialState: [])
    static var seen: [String] { log.withLock { $0 } }
    static func reset() { log.withLock { $0 = [] } }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host?.hasSuffix(".record.invalid") == true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let url = request.url, let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else { return }
        let fields = ["Authorization", "X-Secret"].compactMap { request.value(forHTTPHeaderField: $0) }
        Self.log.withLock { $0.append(([url.host ?? ""] + fields).joined(separator: " ")) }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"data":[{"id":"m"}]}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
