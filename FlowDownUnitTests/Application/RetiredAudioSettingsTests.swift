import ConfigurableKit
@testable import FlowDown
import Foundation
import Testing

struct RetiredAudioSettingsTests {
    @Test
    func `launch deletes the sound effect and Live Activity values and the custom sound file`() throws {
        let suiteName = "retired.audio.\(UUID().uuidString)"
        let suite = try #require(UserDefaults(suiteName: suiteName))
        defer { suite.removePersistentDomain(forName: suiteName) }
        let storage = UserDefaultKeyValueStorage(suite: suite)
        storage.setValue(Data("12".utf8), forKey: RetiredAudioSettings.streamAudioEffectKey)
        storage.setValue(Data("false".utf8), forKey: RetiredAudioSettings.liveActivityEnabledKey)
        storage.setValue(Data("1".utf8), forKey: InlineActivityStepsSetting.storageKey)

        let documents = FileManager.default.temporaryDirectory
            .appendingPathComponent("RetiredAudioSettingsTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: documents) }
        let audioDirectory = documents.appendingPathComponent(RetiredAudioSettings.customAudioDirectoryName, isDirectory: true)
        try FileManager.default.createDirectory(at: audioDirectory, withIntermediateDirectories: true)
        let soundFile = audioDirectory.appendingPathComponent(RetiredAudioSettings.customAudioFileName)
        try Data("m4a".utf8).write(to: soundFile)

        RetiredAudioSettings.remove(storage: storage, documentsDirectory: documents)

        #expect(storage.value(forKey: RetiredAudioSettings.streamAudioEffectKey) == nil)
        #expect(storage.value(forKey: RetiredAudioSettings.liveActivityEnabledKey) == nil)
        #expect(storage.value(forKey: InlineActivityStepsSetting.storageKey) != nil)
        #expect(!FileManager.default.fileExists(atPath: soundFile.path))
        #expect(!FileManager.default.fileExists(atPath: audioDirectory.path))
        #expect(FileManager.default.fileExists(atPath: documents.path))
    }

    @Test
    func `the app asks for no background audio`() {
        let modes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String] ?? []
        #expect(!modes.contains("audio"))
    }

    @Test
    func `launch keeps other files in the Audio folder`() throws {
        let documents = FileManager.default.temporaryDirectory
            .appendingPathComponent("RetiredAudioSettingsTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: documents) }
        let audioDirectory = documents.appendingPathComponent(RetiredAudioSettings.customAudioDirectoryName, isDirectory: true)
        try FileManager.default.createDirectory(at: audioDirectory, withIntermediateDirectories: true)
        let soundFile = audioDirectory.appendingPathComponent(RetiredAudioSettings.customAudioFileName)
        try Data("m4a".utf8).write(to: soundFile)
        let otherFile = audioDirectory.appendingPathComponent("mine.m4a")
        try Data("m4a".utf8).write(to: otherFile)

        let suiteName = "retired.audio.\(UUID().uuidString)"
        let suite = try #require(UserDefaults(suiteName: suiteName))
        defer { suite.removePersistentDomain(forName: suiteName) }

        RetiredAudioSettings.remove(storage: UserDefaultKeyValueStorage(suite: suite), documentsDirectory: documents)

        #expect(!FileManager.default.fileExists(atPath: soundFile.path))
        #expect(FileManager.default.fileExists(atPath: otherFile.path))
    }
}
