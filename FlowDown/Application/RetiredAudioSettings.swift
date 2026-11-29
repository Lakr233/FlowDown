//
//  RetiredAudioSettings.swift
//  FlowDown
//
//  Leftovers of the removed streaming sound effect and Live Activity toggle.
//

import ConfigurableKit
import Foundation

/// The app no longer plays a sound while a reply streams, and Live Activity is
/// no longer a setting: it shows whenever the system allows it. Their saved
/// values and the custom sound file picked in Settings are deleted at launch;
/// once gone, this does nothing.
enum RetiredAudioSettings {
    /// The Audio Feedback menu.
    static let streamAudioEffectKey = "app.audio.stream.effect"
    /// The Enable Live Activity toggle. Dropping it turns Live Activity back on
    /// for people who had switched it off.
    static let liveActivityEnabledKey = "app.liveactivity.enabled"

    /// Where Use Custom Sound Effect saved the picked file, inside Documents.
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
        if fileManager.fileExists(atPath: file.path) {
            try? fileManager.removeItem(at: file)
        }
        // The folder held only that file; leave it if anything else is there.
        if let contents = try? fileManager.contentsOfDirectory(atPath: directory.path), contents.isEmpty {
            try? fileManager.removeItem(at: directory)
        }
    }
}
