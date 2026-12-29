import AlertController
import Combine
@preconcurrency @testable import FlowDown
import Foundation
import MCP
import os
@testable import Storage
import Testing

/// The default model and the tool servers. The ones named `control, …` run the same steps without the trigger.
@Suite(.serialized, .globalAppState)
struct KeptToolServerTests {
    // MARK: iCloud Unavailable And Back

    @Test @MainActor
    func `when iCloud is unavailable for a while the default model, tool servers and sign-ins stay`() async throws {
        let result = try await Self.iCloudGoesAndReturns("return", unavailable: true)
        try #require(result.modelIsBack && result.serverIsBack)
        #expect(result.defaultModel == result.chosenModel, "default model: \"\(result.defaultModel)\", chosen: \"\(result.chosenModel)\"")
        #expect(result.isServerOn, "tool server switched on: \(result.isServerOn)")
        #expect(result.accessToken == "my-access-token", "sign-in of the tool server: \(result.accessToken ?? "nil")")
        #expect(result.clientID == "my-client-id", "Client ID typed by hand: \(result.clientID ?? "nil")")
    }

    @Test @MainActor
    func `control, an account notification without a change keeps default model, tool servers and sign-ins`() async throws {
        let result = try await Self.iCloudGoesAndReturns("return-control", unavailable: false)
        #expect(result.modelIsBack && result.serverIsBack)
        #expect(result.defaultModel == result.chosenModel)
        #expect(result.isServerOn)
        #expect(result.accessToken == "my-access-token")
        #expect(result.clientID == "my-client-id")
    }

    private struct AfterReturn {
        var chosenModel = ""
        var modelIsBack = false
        var serverIsBack = false
        var defaultModel = ""
        var isServerOn = false
        var accessToken: String?
        var clientID: String?
    }

    @MainActor
    private static func iCloudGoesAndReturns(_ label: String, unavailable: Bool) async throws -> AfterReturn {
        var result = AfterReturn()
        try await SyncedDevice.with(label) { device in
            let iCloud = try await device.open()
            try #require(iCloud.kind == .iCloud)
            let model = CloudModel(
                deviceId: "device-a", model_identifier: "audit/default", endpoint: "https://api.example.invalid/v1/chat/completions",
                token: "key", name: "My Default Model",
            )
            ModelManager.shared.insertCloudModel(model)
            let endpoint = "https://mcp.example.invalid/mcp"
            let server = MCPService.shared.create {
                $0.update(\.name, to: "My Server")
                $0.update(\.endpoint, to: endpoint)
                $0.update(\.isEnabled, to: true)
            }
            await SmallFilesCoordinator.shared.waitForPendingWrites()
            ModelManager.ModelIdentifier.defaultModelForConversation = model.id
            device.signIns.setTokens(MCPOAuthTokenRecord(
                endpoint: endpoint, resource: endpoint, issuer: nil, accessToken: "my-access-token", refreshToken: "my-refresh-token",
                expiresAt: nil, scopes: [], clientID: "my-client-id", tokenEndpoint: nil,
            ), for: server.id)
            device.signIns.setClient(MCPOAuthClientRecord(
                clientID: "my-client-id", clientSecret: "my-client-secret", tokenEndpointAuthMethod: "client_secret_basic",
                source: .manual, issuer: nil, endpoint: endpoint,
            ), for: server.id)
            await device.settle()
            try #require(ModelManager.ModelIdentifier.defaultModelForConversation == model.id)
            try #require(MCPService.shared.isEnabled(for: server.id))
            try #require(device.signIns.tokens(for: server.id) != nil && device.signIns.client(for: server.id) != nil)

            let account = device.account.withLock { $0 }
            let between = try await device.changeAccount(container: unavailable ? nil : account.container, token: account.token)
            try #require(between.kind == (unavailable ? .local : .iCloud))
            // Removing sign-ins runs in the background: give it its time before iCloud returns.
            for _ in 0 ..< 30 where device.signIns.tokens(for: server.id) != nil {
                try await Task.sleep(for: .milliseconds(100))
            }
            let back = try await device.changeAccount(container: account.container, token: account.token)
            try #require(back.kind == .iCloud)

            result = AfterReturn(
                chosenModel: model.id,
                modelIsBack: ModelManager.shared.cloudModel(identifier: model.id) != nil,
                serverIsBack: MCPService.shared.server(with: server.id) != nil,
                defaultModel: ModelManager.ModelIdentifier.defaultModelForConversation,
                isServerOn: MCPService.shared.isEnabled(for: server.id),
                accessToken: device.signIns.tokens(for: server.id)?.accessToken,
                clientID: device.signIns.client(for: server.id)?.clientID,
            )
        }
        return result
    }

    // MARK: What Is Really Deleted

    private struct Used {
        var modelId: String
        var serverId: String
    }

    /// A default model, and a tool server that is on and signed in.
    @MainActor
    private static func makeUsed(on device: SyncedDevice, _ name: String = "used") async -> Used {
        let model = CloudModel(
            deviceId: "device-a", model_identifier: "test/\(name)", endpoint: "https://api.example.invalid/v1/chat/completions", token: "key",
        )
        ModelManager.shared.insertCloudModel(model)
        let endpoint = "https://\(name).example.invalid/mcp"
        let server = MCPService.shared.create {
            $0.update(\.name, to: name)
            $0.update(\.endpoint, to: endpoint)
            $0.update(\.isEnabled, to: true)
        }
        await SmallFilesCoordinator.shared.waitForPendingWrites()
        ModelManager.ModelIdentifier.defaultModelForConversation = model.id
        device.signIns.setTokens(MCPOAuthTokenRecord(
            endpoint: endpoint, resource: endpoint, issuer: nil, accessToken: "access", refreshToken: "refresh",
            expiresAt: nil, scopes: [], clientID: "client", tokenEndpoint: nil,
        ), for: server.id)
        await device.settle()
        return Used(modelId: model.id, serverId: server.id)
    }

    @Test @MainActor
    func `a model and tool server deleted on another device are forgotten here`() async throws {
        try await SyncedDevice.with("deleted-elsewhere") { device in
            let iCloud = try await device.open()
            let used = await Self.makeUsed(on: device)
            try await DataAreaQueue.shared.perform {
                for (kind, id) in [(SmallFileKind.model, used.modelId), (.mcp, used.serverId)] {
                    try DataAreaFiles.writeSmallFile(Data(), to: kind.markerURL(in: iCloud, id: id))
                    try DataAreaFiles.remove(kind.fileURL(in: iCloud, id: id))
                }
            }
            await SmallFilesCoordinator.shared.reloadNow()
            await device.settle()
            #expect(ModelManager.ModelIdentifier.defaultModelForConversation == "")
            #expect(!MCPService.shared.isEnabled(for: used.serverId))
            try await ConvTest.waitUntil(timeout: .seconds(5)) { device.signIns.storedServerIDs().isEmpty }
        }
    }

    @Test @MainActor
    func `a model and tool server deleted here are forgotten`() async throws {
        try await SyncedDevice.with("deleted-here") { device in
            try await device.open()
            let used = await Self.makeUsed(on: device)
            ModelManager.shared.removeCloudModel(identifier: used.modelId)
            MCPService.shared.remove(used.serverId)
            await SmallFilesCoordinator.shared.waitForPendingWrites()
            await device.settle()
            #expect(ModelManager.ModelIdentifier.defaultModelForConversation == "")
            #expect(!MCPService.shared.isEnabled(for: used.serverId))
            #expect(device.signIns.storedServerIDs().isEmpty)
        }
    }

    @Test @MainActor
    func `a deleted local model is not the default model any more`() async throws {
        let previous = ModelManager.ModelIdentifier.defaultModelForConversation
        defer { ModelManager.ModelIdentifier.defaultModelForConversation = previous }
        try await ModelTest.withIsolatedManager("KeptToolServerTests", createDirs: true, gpu: true) { manager, _ in
            let model = LocalModel(id: UUID().uuidString, model_identifier: "test/local", downloaded: Date(), size: 1, capabilities: [])
            _ = try ModelTest.writeLocalModel(model, into: manager.localModelDir)
            manager.localModels.send(manager.scanLocalModels())
            try #require(manager.localModels.value.map(\.id) == [model.id])
            ModelManager.ModelIdentifier.defaultModelForConversation = model.id
            #expect(manager.availableDefaultModel == model.id)
            manager.removeLocalModel(identifier: model.id)
            #expect(ModelManager.ModelIdentifier.defaultModelForConversation == "")
        }
    }

    @Test @MainActor
    func `while the default model is away no model is selected and none is chosen instead`() async throws {
        try await SyncedDevice.with("default-away") { device in
            try await device.open()
            let used = await Self.makeUsed(on: device)
            let chatView = ChatView()
            #expect(chatView.modelIdentifier() == used.modelId)
            let account = device.account.withLock { $0 }
            let between = try await device.changeAccount(container: nil, token: account.token)
            try #require(between.kind == .local)
            let other = CloudModel(deviceId: "device-a", model_identifier: "test/other", endpoint: "https://other.example.invalid/v1/chat/completions")
            ModelManager.shared.insertCloudModel(other)
            await SmallFilesCoordinator.shared.waitForPendingWrites()
            await device.settle()

            #expect(chatView.modelIdentifier() == "")
            #expect(chatView.onRichEditorRequestCurrentModelName() == nil)
            chatView.onRichEditorRequestAutomaticModelSelection()
            #expect(ModelManager.ModelIdentifier.defaultModelForConversation == used.modelId)

            _ = try await device.changeAccount(container: account.container, token: account.token)
            #expect(chatView.modelIdentifier() == used.modelId)
        }
    }

    @Test @MainActor
    func `a model is selected also while no conversation is open yet`() async throws {
        try await SyncedDevice.with("no-chat-yet") { device in
            try await device.open()
            let model = CloudModel(deviceId: "device-a", model_identifier: "test/only", endpoint: "https://only.example.invalid/v1/chat/completions")
            ModelManager.shared.insertCloudModel(model)
            await SmallFilesCoordinator.shared.waitForPendingWrites()
            await device.settle()
            ModelManager.ModelIdentifier.defaultModelForConversation = ""
            let chatView = ChatView()
            try #require(chatView.conversationIdentifier == nil)
            let candidate = try #require(ModelManager.shared.automaticSelectionCandidate())

            chatView.onRichEditorRequestAutomaticModelSelection()
            #expect(ModelManager.ModelIdentifier.defaultModelForConversation == candidate)
        }
    }

    /// It said that a model has to be added.
    @available(iOS 27.0, macCatalyst 27.0, *) @Test @MainActor
    func `sending with only Private Cloud Compute to choose opens the menu of the models, and chooses nothing`() async throws {
        try await SyncedDevice.with("only-private-cloud") { device in
            try await device.open()
            let manager = ModelManager.shared
            let (cloud, local) = (manager.privateCloudComputeEnabled, manager.appleIntelligenceEnabled)
            setenv(PrivateCloudComputeFixture.environmentKey, PrivateCloudComputeFixture.available.rawValue, 1)
            defer {
                unsetenv(PrivateCloudComputeFixture.environmentKey)
                (manager.privateCloudComputeEnabled, manager.appleIntelligenceEnabled) = (cloud, local)
            }
            try #require(PrivateCloudComputeCenter.shared.isAvailable, "needs iOS 27")
            try #require(manager.cloudModels.value.isEmpty && manager.localModels.value.isEmpty)
            manager.appleIntelligenceEnabled = false
            ModelManager.ModelIdentifier.defaultModelForConversation = ""
            let conversation = ConversationManager.shared.createNewConversation().id

            /// Sends "Hello" as the button does. The titles in the menu that is open then, and whether an alert is.
            func send() async throws -> (menu: [String]?, hasAlert: Bool) {
                try await withAsyncWindow(size: CGSize(width: 390, height: 844), makeKey: true) { window, controller in
                    window.windowScene = try #require(UIApplication.shared.connectedScenes.first { $0 is UIWindowScene } as? UIWindowScene)
                    let chatView = ChatView()
                    chatView.frame = controller.view.bounds
                    controller.view.addSubview(chatView)
                    chatView.use(conversation: conversation)
                    // The view is not freed, and else opens its conversation in the data area of every later test.
                    defer { chatView.prepareForReuse() }
                    let editor = chatView.editor
                    var menu: [String]?
                    func look() {
                        editor.quickSettingBar.modelPicker.contextMenuInteraction?.updateVisibleMenu {
                            menu = Self.titles(in: $0)
                            return $0
                        }
                    }
                    try await Task.sleep(for: .seconds(1))
                    look()
                    try #require(menu == nil && controller.presentedViewController == nil)
                    editor.refill(withText: "Hello", attachments: [])
                    editor.submitValues()
                    try await ConvTest.waitUntil(timeout: .seconds(10)) {
                        look()
                        return editor.isUserInteractionEnabled && (menu?.isEmpty == false || controller.presentedViewController != nil)
                    }
                    #expect(editor.collectObject().text == "Hello")
                    #expect(manager.automaticSelectionCandidate() == nil && chatView.modelIdentifier()?.isEmpty != false)
                    let hasAlert = controller.presentedViewController is AlertViewController
                    editor.quickSettingBar.modelPicker.contextMenuInteraction?.dismissMenu()
                    controller.dismiss(animated: false)
                    return (menu, hasAlert)
                }
            }

            manager.privateCloudComputeEnabled = true
            let shown = try await send()
            #expect(shown.menu?.contains(AppleIntelligenceModelNames.privateCloudComputeModel) == true && !shown.hasAlert, "\(shown)")

            // Without that choice a model has to be added.
            manager.privateCloudComputeEnabled = false
            let off = try await send()
            #expect(off.menu == nil && off.hasAlert)
            manager.privateCloudComputeEnabled = true
            setenv(PrivateCloudComputeFixture.environmentKey, PrivateCloudComputeFixture.systemNotReady.rawValue, 1)
            let notReady = try await send()
            #expect(notReady.menu == nil && notReady.hasAlert)
        }
    }

    @MainActor
    private static func titles(in menu: UIMenu) -> [String] {
        menu.children.flatMap { ($0 as? UIMenu).map(titles) ?? [$0.title] }
    }

    @Test @MainActor
    func `Erase All Data forgets the default model, tool servers and sign-ins`() async throws {
        try await SyncedDevice.with("forget-erase") { device in
            try await device.open()
            let used = await Self.makeUsed(on: device)
            try await DataMaintenance.eraseAllData()
            #expect(ModelManager.ModelIdentifier.defaultModelForConversation == "")
            #expect(!MCPService.shared.isEnabled(for: used.serverId))
            #expect(device.signIns.storedServerIDs().isEmpty)
        }
    }

    @Test @MainActor
    func `Erase All Data removes unfinished model downloads`() async throws {
        try await SyncedDevice.with("erase-downloads") { device in
            try await device.open()
            let downloads = DataMaintenance.localModelDownloadTempDirProvider()
            try #require(downloads.path.hasPrefix(device.sandbox.folder.path))
            let unfinished = downloads.appendingPathComponent("0a1b2c/partial", isDirectory: true)
            try FileManager.default.createDirectory(at: unfinished, withIntermediateDirectories: true)
            try Data("half-a-model".utf8).write(to: unfinished.appendingPathComponent("weights.bin"))
            try await DataMaintenance.eraseAllData()
            #expect(try FileManager.default.contentsOfDirectory(atPath: downloads.path).isEmpty)
        }
    }

    @Test @MainActor
    func `deleting the iCloud data in use forgets the default model, tool servers and sign-ins`() async throws {
        try await SyncedDevice.with("forget-icloud-used") { device in
            try await device.open()
            let used = await Self.makeUsed(on: device)
            try await DataMaintenance.deleteICloudData()
            await device.settle()
            #expect(ModelManager.ModelIdentifier.defaultModelForConversation == "")
            #expect(!MCPService.shared.isEnabled(for: used.serverId))
            #expect(device.signIns.storedServerIDs().isEmpty)
        }
    }

    @Test @MainActor
    func `deleting the iCloud data forgets what was only there`() async throws {
        try await SyncedDevice.with("forget-icloud") { device in
            _ = try await device.open()
            _ = try await device.setSync(false)
            let here = await Self.makeUsed(on: device, "here")
            // Written straight to iCloud: it is not in `LocalData/`.
            let thereId = UUID().uuidString
            let root = try #require(device.sandbox.container).appendingPathComponent(DataAreaLayout.iCloudFolderName(isDebug: false), isDirectory: true)
            let now = Date()
            try await DataAreaQueue.shared.perform {
                let listing = LocalDataArea(rootURL: root, versions: FakeVersionProvider())
                try SmallFileStore.save(MCPServerFile(
                    objectId: thereId, deviceId: "device-b", name: "There", endpoint: "https://there.example.invalid/mcp",
                    creation: now, modified: now, modifiedMs: ConversationTimestamp.milliseconds(of: now), hasSecret: false,
                ), in: listing)
            }
            device.signIns.setTokens(MCPOAuthTokenRecord(
                endpoint: "https://there.example.invalid/mcp", resource: "https://there.example.invalid/mcp", issuer: nil,
                accessToken: "access", refreshToken: nil, expiresAt: nil, scopes: [], clientID: "client", tokenEndpoint: nil,
            ), for: thereId)
            MCPService.shared.enabledStore.setEnabled(true, for: thereId)

            DataMaintenance.iCloudAreaRootProvider = { root }
            try await DataMaintenance.deleteICloudData()
            #expect(device.signIns.storedServerIDs() == [here.serverId])
            #expect(!MCPService.shared.enabledStore.isEnabled(for: thereId))
            #expect(MCPService.shared.enabledStore.isEnabled(for: here.serverId))
            #expect(ModelManager.ModelIdentifier.defaultModelForConversation == here.modelId)
        }
    }

    @Test @MainActor
    func `Reset forgets the sign-ins`() async throws {
        try await SyncedDevice.with("forget-reset") { device in
            try await device.open()
            _ = await Self.makeUsed(on: device)
            _ = try await device.resetAndStartAgain()
            #expect(device.signIns.storedServerIDs().isEmpty)
        }
    }

    // MARK: A Tool Server Changed On Another Device

    @Test @MainActor
    func `a tool server whose address was changed on another device is used at its new address`() async throws {
        let result = try await Self.changeAddressOnAnotherDevice("address", isConnected: true)
        #expect(result.newConnects > 0, "connections to the new address: \(result.newConnects)")
        #expect(result.inUse == "new", "address used for tool calls: \(result.inUse)")
        #expect(!result.isOldConnected, "still connected to the old address: \(result.isOldConnected)")
    }

    @Test @MainActor
    func `control, a tool server whose address changed while it was off is used at its new address`() async throws {
        let result = try await Self.changeAddressOnAnotherDevice("address-control", isConnected: false)
        #expect(result.newConnects > 0)
        #expect(result.inUse == "new", "address used for tool calls: \(result.inUse)")
        #expect(!result.isOldConnected)
    }

    private struct AfterAddressChange {
        var newConnects = 0
        var inUse = ""
        var isOldConnected = false
    }

    @MainActor
    private static func changeAddressOnAnotherDevice(_ label: String, isConnected: Bool) async throws -> AfterAddressChange {
        var result = AfterAddressChange()
        try await SyncedDevice.with(label) { device in
            let area = try await device.open()
            let oldAddress = "https://old.example.invalid/mcp"
            let newAddress = "https://new.example.invalid/mcp"
            let old = MCPTestSpy(toolNames: ["old_tool"])
            let new = MCPTestSpy(toolNames: ["new_tool"])
            let fixture = MCPServiceFixture(routes: [oldAddress: [old], newAddress: [new]])
            defer { fixture.tearDown() }
            let service = fixture.service
            let server = try await fixture.insertSyncedServer(name: "Shared Server", endpoint: oldAddress, isEnabled: true)
            if isConnected {
                service.setEnabled(true, for: server.id)
                try #require(await MCPTest.eventually { await MCPTest.isRegistered(old, for: server.id) })
            }

            let changed = ModelContextServer(name: "Shared Server", endpoint: newAddress, isEnabled: true)
            changed.update(\.objectId, to: server.id)
            changed.update(\.creation, to: server.creation)
            let later = Date.now.addingTimeInterval(60)
            changed.markModified(later)
            let file = MCPServerFile(server: changed, modifiedMs: ConversationTimestamp.milliseconds(of: later), hasSecret: false, stripSecrets: true)
            let data = try file.encode()
            let url = SmallFileKind.mcp.fileURL(in: area, id: server.id)
            try await DataAreaQueue.smallFiles(.mcp).perform { try DataAreaFiles.writeSmallFile(data, to: url) }
            await SmallFilesCoordinator.shared.reloadNow(kinds: [.mcp])
            try #require(service.server(with: server.id)?.endpoint == newAddress)
            if !isConnected { service.setEnabled(true, for: server.id) }

            // A new conversation asks for its tool servers, as before every reply.
            _ = await service.prepareForConversation()
            _ = await MCPTest.eventually(deadline: .seconds(3)) { await MCPTest.isRegistered(new, for: server.id) }
            let current = service.connections[server.id]
            result = AfterAddressChange(
                newConnects: new.connectCount,
                inUse: current === new ? "new" : current === old ? "old" : "none",
                isOldConnected: old.isConnected,
            )
        }
        return result
    }

    @Test @MainActor
    func `a connected tool server stays connected while its headers are not on this device`() async throws {
        try await SyncedDevice.with("late-headers") { device in
            _ = try await device.open()
            let address = "https://headers.example.invalid/mcp"
            let first = MCPTestSpy(toolNames: ["tool"])
            let second = MCPTestSpy(toolNames: ["tool"])
            let fixture = MCPServiceFixture(routes: [address: [first, second]])
            defer { fixture.tearDown() }
            let service = fixture.service
            let server = service.create {
                $0.update(\.name, to: "With Headers")
                $0.update(\.endpoint, to: address)
                $0.update(\.header, to: #"{"Authorization":"Bearer first"}"#)
                $0.update(\.isEnabled, to: true)
            }
            await SmallFilesCoordinator.shared.waitForPendingWrites()
            try #require(await MCPTest.eventually { await MCPTest.isRegistered(first, for: server.id) })

            try device.secretStore.deleteMCPHeader(for: server.id)
            await SmallFilesCoordinator.shared.reloadNow(kinds: [.mcp])
            _ = await service.prepareForConversation()
            await device.settle()
            #expect(first.isConnected && service.connections[server.id] === first)

            try device.secretStore.writeMCPHeader(#"{"Authorization":"Bearer second"}"#, for: server.id)
            _ = await service.prepareForConversation()
            #expect(!first.isConnected && service.connections[server.id] === second)
        }
    }

    // MARK: A Token Server That Refuses For A Moment

    @Test(arguments: [429, 403])
    func `a tool server stays signed in when its sign-in server refuses for a moment`(status: Int) async throws {
        let result = try await Self.refuseOnce(status: status, error: status == 429 ? "slow_down" : "temporarily_unavailable")
        #expect(result.refreshToken == result.seeded, "stored refresh token after \(status): \(result.refreshToken ?? "nil"), before: \(result.seeded)")
        #expect(result.connectsLater, "connects again without a new sign-in: \(result.connectsLater)")
        #expect(!result.looksSignedIn && result.looksSignedInLater, "offers Sign In only until the sign-in was renewed")
        #expect(result.signInSheets == 0)
    }

    @Test
    func `control, a tool server stays signed in when its sign-in server is down`() async throws {
        let result = try await Self.refuseOnce(status: 503, error: "server_error")
        #expect(result.refreshToken == result.seeded, "stored refresh token: \(result.refreshToken ?? "nil")")
        #expect(result.connectsLater)
        #expect(result.signInSheets == 0)
    }

    @Test
    func `control, a sign-in the server has ended is deleted`() async throws {
        let result = try await Self.refuseOnce(status: 400, error: "invalid_grant")
        #expect(result.refreshToken == nil)
        #expect(!result.connectsLater)
    }

    private struct AfterRefusal {
        var seeded: String
        var refreshToken: String?
        var refreshTokenLater: String?
        var looksSignedIn: Bool
        var looksSignedInLater: Bool
        var connectsLater: Bool
        var signInSheets: Int
    }

    /// The access token has expired; the token server answers `status` to the refresh, then works again.
    private static func refuseOnce(status: Int, error: String, signsInAgain: Bool = false) async throws -> AfterRefusal {
        let backend = MCPOAuthTestServer()
        let store = MCPOAuthMemoryStore()
        let presenter = MCPOAuthStubPresenter(server: backend)
        let manager = MCPOAuthManager(store: store, presenter: presenter, configureSession: {
            MCPOAuthStubProtocol.configure($0)
            $0.protocolClasses = [RefusingTokenServer.self] + ($0.protocolClasses ?? [])
        })
        let endpoint = backend.endpoint.absoluteString
        let server = ModelContextServer(name: "OAuth MCP", endpoint: endpoint)
        backend.registerClient("existing-client")
        let seeded = backend.issueTokens().refresh
        store.setClient(MCPOAuthClientRecord(
            clientID: "existing-client", clientSecret: nil, tokenEndpointAuthMethod: "none", source: .dynamic,
            issuer: backend.issuer.absoluteString, endpoint: endpoint,
        ), for: server.id)
        store.setTokens(MCPOAuthTokenRecord(
            endpoint: endpoint, resource: endpoint, issuer: backend.issuer.absoluteString, accessToken: "expired", refreshToken: seeded,
            expiresAt: Date.now.addingTimeInterval(-3600), scopes: [], clientID: "existing-client", tokenEndpoint: "https://\(backend.authHost)/token",
        ), for: server.id)

        func connect() async throws {
            let connection = MCPConnection(config: server) { try $0.createTransport(oauth: manager) }
            try await connection.connect()
            connection.disconnect()
        }

        RefusingTokenServer.refuse(host: backend.authHost, with: (status, error))
        defer { RefusingTokenServer.refuse(host: backend.authHost, with: nil) }
        await #expect(throws: (any Error).self) { try await connect() }
        try #require(RefusingTokenServer.refusals(host: backend.authHost) > 0)
        let kept = store.tokens(for: server.id)?.refreshToken
        let looksSignedIn = manager.isSignedIn(server)

        RefusingTokenServer.refuse(host: backend.authHost, with: nil)
        if signsInAgain { try await manager.signIn(server: server) }
        var connectsLater = false
        do {
            try await connect()
            connectsLater = true
        } catch {}
        return AfterRefusal(
            seeded: seeded, refreshToken: kept, refreshTokenLater: store.tokens(for: server.id)?.refreshToken,
            looksSignedIn: looksSignedIn, looksSignedInLater: manager.isSignedIn(server),
            connectsLater: connectsLater, signInSheets: presenter.presentCount,
        )
    }

    @Test
    func `a server that refused to renew the sign-in offers Sign In, and signing in works`() async throws {
        let refused = try await Self.refuseOnce(status: 400, error: "unauthorized_client", signsInAgain: true)
        #expect(refused.refreshToken == refused.seeded, "the old sign-in is still stored")
        #expect(!refused.looksSignedIn, "shown as signed in after the refusal")
        #expect(refused.signInSheets == 1 && refused.looksSignedInLater && refused.connectsLater)
        #expect(refused.refreshTokenLater != refused.seeded)
    }

    /// Answers `/token` of a host with an error for as long as it is told to; everything else is `MCPOAuthStubProtocol`'s.
    private final class RefusingTokenServer: URLProtocol, @unchecked Sendable {
        private struct State {
            var answers: [String: (status: Int, error: String)] = [:]
            var refusals: [String: Int] = [:]
        }

        private static let state = OSAllocatedUnfairLock(initialState: State())

        static func refuse(host: String, with answer: (status: Int, error: String)?) { state.withLock { $0.answers[host] = answer } }
        static func refusals(host: String) -> Int { state.withLock { $0.refusals[host] ?? 0 } }

        override class func canInit(with request: URLRequest) -> Bool {
            guard let url = request.url, url.path == "/token", let host = url.host else { return false }
            return state.withLock { $0.answers[host] != nil }
        }

        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}

        override func startLoading() {
            guard let url = request.url, let host = url.host, let answer = Self.state.withLock({ state -> (status: Int, error: String)? in
                state.refusals[host, default: 0] += 1
                return state.answers[host]
            }) else {
                client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
                return
            }
            var headers = ["Content-Type": "application/json"]
            if answer.status == 429 { headers["Retry-After"] = "1" }
            let response = HTTPURLResponse(url: url, statusCode: answer.status, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(#"{"error":"\#(answer.error)"}"#.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }
}
