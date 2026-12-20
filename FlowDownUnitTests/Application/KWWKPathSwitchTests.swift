import ConfigurableKit
@testable import FlowDown
import Foundation
import KWWKAgent
import KWWKAI
import Testing

struct KWWKPathSwitchTests {
    @Test
    func `the development switch is off by default and turns on by the stored value, the launch argument or FD_KWWK_PATH=1`() throws {
        let suiteName = "KWWKPathSwitchTests.\(UUID().uuidString)"
        let suite = try #require(UserDefaults(suiteName: suiteName))
        defer { suite.removePersistentDomain(forName: suiteName) }
        let storage = UserDefaultKeyValueStorage(suite: suite)
        let app = "/path/to/FlowDown"

        #expect(!KWWKPathSwitch.isEnabled(arguments: [app], environment: [:], storage: storage))
        #expect(!KWWKPathSwitch.isEnabled(arguments: [], environment: [:], storage: storage))
        // The test host itself is launched without the argument and the variable.
        #expect(!KWWKPathSwitch.isEnabled(storage: storage))
        #expect(KWWKPathSwitch.isEnabled(arguments: [app, "-FDKWWKPath"], environment: [:], storage: storage))
        // Only an argument counts, not the executable path.
        #expect(!KWWKPathSwitch.isEnabled(arguments: ["-FDKWWKPath"], environment: [:], storage: storage))
        // The environment variable (the simulator tool passes only these), set to 1 and nothing else.
        #expect(KWWKPathSwitch.isEnabled(arguments: [app], environment: ["FD_KWWK_PATH": "1"], storage: storage))
        #expect(!KWWKPathSwitch.isEnabled(arguments: [app], environment: ["FD_KWWK_PATH": "0"], storage: storage))
        #expect(!KWWKPathSwitch.isEnabled(arguments: [app], environment: ["FD_KWWK_PATH": ""], storage: storage))
        #expect(!KWWKPathSwitch.isEnabled(arguments: [app], environment: ["OTHER": "1"], storage: storage))

        KWWKPathSwitch.setEnabled(true, storage: storage)
        #expect(KWWKPathSwitch.isEnabled(arguments: [app], environment: [:], storage: storage))
        KWWKPathSwitch.setEnabled(false, storage: storage)
        #expect(!KWWKPathSwitch.isEnabled(arguments: [app], environment: [:], storage: storage))
        #expect(KWWKPathSwitch.isEnabled(arguments: [app, "-FDKWWKPath"], environment: [:], storage: storage))
        #expect(KWWKPathSwitch.isEnabled(arguments: [app], environment: ["FD_KWWK_PATH": "1"], storage: storage))
    }

    /// The test target does not link kwwk itself: hosted tests import the modules the app links (one copy of kwwk, the
    /// app's). Nothing here touches the network.
    @Test
    func `hosted tests reach the app's KWWKAI and KWWKAgent`() async throws {
        let registry = KWWKAI.APIRegistry()
        await registry.register(KWWKAI.OpenAICompletionsProvider(), scope: "fd.test")
        let model = KWWKAI.Model(id: "test-model", api: "openai-completions", provider: "fd.test", baseURL: "http://127.0.0.1:9")
        let provider = await registry.provider(scope: model.provider, api: model.api)
        #expect(provider?.api == "openai-completions")

        let tool = KWWKAgent.AgentTool(name: "echo", label: "Echo", description: "Returns the text it is given.", parameters: ["type": "object"]) { _, args, _, _ in
            var text = ""
            if case let .object(object) = args, case let .string(value)? = object["text"] { text = value }
            return KWWKAgent.AgentToolResult(content: [.text(KWWKAI.TextContent(text: text))])
        }
        let result = try await tool.execute("call-1", ["text": "ping"], nil, nil)
        #expect(result.content == [.text(KWWKAI.TextContent(text: "ping"))])
    }
}
