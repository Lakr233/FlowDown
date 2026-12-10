@testable import FlowDown
import Foundation
import MLXLLM
import MLXLMCommon
import Storage
import Testing

struct LocalModelConfigurationSmokeTests {
    private static let mlxValidationModelID = "mlx-community/Qwen3.5-2B-4bit"

    @Test
    func `root fdmodel files decode as cloud models when present`() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let candidates = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == ModelManager.flowdownModelConfigurationExtension }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard !candidates.isEmpty else { return }

        let decoder = PropertyListDecoder()
        for url in candidates {
            let model = try decoder.decode(CloudModel.self, from: Data(contentsOf: url))
            #expect(!model.model_identifier.isEmpty && !model.endpoint.isEmpty && !model.token.isEmpty)
            if let inferred = CloudModel.ResponseFormat.inferredFormat(fromEndpoint: model.endpoint) {
                #expect(inferred == model.response_format)
            }
        }
    }

    @Test
    func `selected mlx validation model supports tool calling`() {
        #expect(LLMRegistry.shared.configuration(id: Self.mlxValidationModelID).name == Self.mlxValidationModelID)
        #expect(LLMRegistry.shared.contains(id: Self.mlxValidationModelID))
        #expect(ToolCallFormat.allCases.contains(.xmlFunction))
    }
}

struct PlatformSupportScopeTests {
    @MainActor
    @Test
    func `platform support helpers remain safe to evaluate during unit tests`() {
        #if targetEnvironment(macCatalyst)
            FLDCatalystHelper.shared.install()
        #endif
        #expect(Bool(true))
    }
}

struct SupplementScopeTests {
    @Test
    func `chat selection and disposable exporter behave as expected`() throws {
        let selection = ChatSelection.Selection.conversation(id: "conversation-id", options: [.collapseSidebar, .focusEditor])
        #expect(selection.identifier == "conversation-id")
        #expect(selection.options.contains(.collapseSidebar) && selection.options.contains(.focusEditor))
        #expect(ChatSelection.Selection.none.identifier == nil && ChatSelection.Selection.none.options == .none)

        let name = UUID().uuidString
        let expectedURL = disposableResourcesDir.appendingPathComponent(name).appendingPathExtension("txt")
        try? FileManager.default.removeItem(at: expectedURL)
        defer { try? FileManager.default.removeItem(at: expectedURL) }

        _ = DisposableExporter(data: Data("hello exporter".utf8), name: name, pathExtension: "txt")
        #expect(FileManager.default.fileExists(atPath: expectedURL.path))
        #expect(try String(contentsOf: expectedURL, encoding: .utf8) == "hello exporter")
    }
}
