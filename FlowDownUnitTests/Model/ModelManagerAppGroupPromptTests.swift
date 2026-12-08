@preconcurrency @testable import FlowDown
import ConfigurableKit
import Foundation
import Testing

struct ModelManagerAppGroupPromptTests {
    @Test
    func `writeSharedAdditionalPrompt writes trimmed text and creates parent folders`() throws {
        let root = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root
            .appendingPathComponent("a")
            .appendingPathComponent("b")
            .appendingPathComponent("Additional.txt")

        try ModelManager.writeSharedAdditionalPrompt("  Always end with ZZTEST.\n", to: url)

        #expect(FileManager.default.fileExists(atPath: url.path))
        let contents = try String(decoding: Data(contentsOf: url), as: UTF8.self)
        #expect(contents == "Always end with ZZTEST.")
    }

    @Test
    func `writeSharedAdditionalPrompt removes the file when the prompt is blank`() throws {
        let root = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("Additional.txt")

        try ModelManager.writeSharedAdditionalPrompt("x", to: url)
        #expect(FileManager.default.fileExists(atPath: url.path))

        try ModelManager.writeSharedAdditionalPrompt(" \n\t", to: url)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test
    func `writeSharedAdditionalPrompt tolerates a blank prompt with no existing file`() {
        let root = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root
            .appendingPathComponent("missing")
            .appendingPathComponent("Additional.txt")

        #expect(throws: Never.self) {
            try ModelManager.writeSharedAdditionalPrompt("   ", to: url)
        }
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test
    func `sharedPrivateCloudComputeEnabled round-trips true and false and defaults to true when missing`() throws {
        let root = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root
            .appendingPathComponent("Models")
            .appendingPathComponent("PrivateCloudComputeEnabled.txt")

        #expect(readSharedPrivateCloudComputeEnabled(from: url) == true)

        try ModelManager.writeSharedPrivateCloudComputeEnabled(false, to: url)
        #expect(readSharedPrivateCloudComputeEnabled(from: url) == false)

        try ModelManager.writeSharedPrivateCloudComputeEnabled(true, to: url)
        #expect(readSharedPrivateCloudComputeEnabled(from: url) == true)
    }

    @Test
    func `sharedStructuredTranslationEnabled round-trips false and true and defaults to false when missing`() throws {
        let root = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root
            .appendingPathComponent("Translation")
            .appendingPathComponent("StructuredTranslationEnabled.txt")

        #expect(readSharedStructuredTranslationEnabled(from: url) == false)

        try TranslationSettings.writeSharedStructuredTranslationEnabled(true, to: url)
        #expect(readSharedStructuredTranslationEnabled(from: url) == true)

        try TranslationSettings.writeSharedStructuredTranslationEnabled(false, to: url)
        #expect(readSharedStructuredTranslationEnabled(from: url) == false)
    }

    @Test
    func `TranslationSettings defaults to false and persists changes`() {
        let suiteName = "TranslationSettingsTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let storage = UserDefaultKeyValueStorage(suite: defaults)

        #expect(TranslationSettings.isStructuredTranslationEnabled(storage: storage) == false)

        TranslationSettings.setStructuredTranslationEnabled(true, storage: storage)
        #expect(TranslationSettings.isStructuredTranslationEnabled(storage: storage) == true)

        TranslationSettings.setStructuredTranslationEnabled(false, storage: storage)
        #expect(TranslationSettings.isStructuredTranslationEnabled(storage: storage) == false)
    }

    private func makeTemporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("ModelManagerAppGroupPromptTests-\(UUID().uuidString)")
    }
}
