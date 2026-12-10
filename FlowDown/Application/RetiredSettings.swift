import ConfigurableKit
import Foundation

enum RetiredAudioSettings {
    static let streamAudioEffectKey = "app.audio.stream.effect"
    static let liveActivityEnabledKey = "app.liveactivity.enabled"
    static let customAudioDirectoryName = "Audio"
    static let customAudioFileName = "streaming_audio_effect.m4a"

    static func remove(
        storage: KeyValueStorage = ConfigurableKit.storage,
        documentsDirectory: URL? = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first,
        fileManager: FileManager = .default,
    ) {
        storage.setValue(nil, forKey: streamAudioEffectKey)
        storage.setValue(nil, forKey: liveActivityEnabledKey)
        guard let documentsDirectory else { return }
        let directory = documentsDirectory.appendingPathComponent(customAudioDirectoryName, isDirectory: true)
        let file = directory.appendingPathComponent(customAudioFileName)
        if fileManager.fileExists(atPath: file.path) { try? fileManager.removeItem(at: file) }
        if (try? fileManager.contentsOfDirectory(atPath: directory.path))?.isEmpty == true { try? fileManager.removeItem(at: directory) }
    }
}

enum RetiredMemorySettings {
    static let memoryEnabledKey = "app.memory.enabled"
    static let proactiveScopeKey = "app.memory.proactive.provision.scope"
    static let legacyToolKeys = [
        "wiki.qaq.ModelTools.StoreMemoryTool.enabled",
        "wiki.qaq.ModelTools.RecallMemoryTool.enabled",
        "wiki.qaq.ModelTools.ListMemoriesTool.enabled",
        "wiki.qaq.ModelTools.UpdateMemoryTool.enabled",
        "wiki.qaq.ModelTools.DeleteMemoryTool.enabled",
    ]
    static var keys: [String] { [memoryEnabledKey, proactiveScopeKey] + legacyToolKeys }

    static func remove(storage: KeyValueStorage = ConfigurableKit.storage) {
        for key in keys { storage.setValue(nil, forKey: key) }
    }
}
