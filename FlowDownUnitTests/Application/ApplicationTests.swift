import Combine
import ConfigurableKit
@preconcurrency @testable import FlowDown
import Foundation
import MarkdownView
import Storage
import Testing
import UIKit

private final class InMemoryKeyValueStorage: KeyValueStorage {
    static let valueUpdatePublisher = PassthroughSubject<(String, Data?), Never>()
    let valueUpdatePublisher = PassthroughSubject<(String, Data?), Never>()
    private var values: [String: Data] = [:]

    func value(forKey key: String) -> Data? { values[key] }

    func setValue(_ data: Data?, forKey key: String) {
        values[key] = data
        valueUpdatePublisher.send((key, data))
    }
}

struct ApplicationTests {
    @Test
    func `application settings expose stable titles icons and option ordering`() {
        #expect(UIUserInterfaceStyle.cases == [.light, .dark, .unspecified])
        #expect(UIUserInterfaceStyle.light.icon == "sun.max" && UIUserInterfaceStyle.dark.icon == "moon")
        #expect(!String(localized: UIUserInterfaceStyle.unspecified.title).isEmpty)
        for scale in [MarkdownTheme.FontScale.tiny, .middle, .huge] { #expect(!String(localized: scale.title).isEmpty) }
    }

    @Test
    @MainActor
    func `sidebarOrderedIdentifiers places favorites first and preserves storage order`() {
        let conversations = (0 ..< 3).map { _ in Conversation(deviceId: "test") }
        #expect(MenuCommands.sidebarOrderedIdentifiers(conversations) == conversations.map(\.id))
        conversations[2].update(\.isFavorite, to: true)
        #expect(MenuCommands.sidebarOrderedIdentifiers(conversations) == [conversations[2].id, conversations[0].id, conversations[1].id])
    }

    @Test
    @MainActor
    func `sceneDelegate parses new conversation URLs and handles edge paths`() throws {
        for text in ["What is 50% of 80?", "Encode A as %41", "A/B testing", "100%", "Hello"] {
            let url = try ShortcutUtilities.newConversationURL(initialMessage: text)
            #expect(SceneDelegate.newConversationMessage(from: url) == text)
        }
        let emptyURL = try ShortcutUtilities.newConversationURL(initialMessage: nil)
        #expect(SceneDelegate.newConversationMessage(from: emptyURL) == "")
        let slashURL = try #require(URL(string: "flowdown://new/A/B%20c"))
        #expect(SceneDelegate.newConversationMessage(from: slashURL) == "A/B c")
        let noPathURL = try #require(URL(string: "flowdown://new"))
        #expect(SceneDelegate.newConversationMessage(from: noPathURL) == nil)
    }

    @Test
    func `retired audio and memory settings cleanups remove legacy keys and sound files safely`() throws {
        let modes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String] ?? []
        #expect(!modes.contains("audio"))

        try withTempStorage("retired.audio") { storage in
            try withTempDocuments { documents, audioDir, soundFile in
                storage.setValue(Data("12".utf8), forKey: RetiredAudioSettings.streamAudioEffectKey)
                storage.setValue(Data("false".utf8), forKey: RetiredAudioSettings.liveActivityEnabledKey)
                storage.setValue(Data("1".utf8), forKey: InlineActivityStepsSetting.storageKey)
                RetiredAudioSettings.remove(storage: storage, documentsDirectory: documents)
                #expect(storage.value(forKey: RetiredAudioSettings.streamAudioEffectKey) == nil && storage.value(forKey: RetiredAudioSettings.liveActivityEnabledKey) == nil)
                #expect(storage.value(forKey: InlineActivityStepsSetting.storageKey) != nil)
                #expect(!FileManager.default.fileExists(atPath: soundFile.path) && !FileManager.default.fileExists(atPath: audioDir.path) && FileManager.default.fileExists(atPath: documents.path))
            }
            try withTempDocuments { documents, audioDir, soundFile in
                let otherFile = audioDir.appendingPathComponent("mine.m4a")
                try Data("m4a".utf8).write(to: otherFile)
                RetiredAudioSettings.remove(storage: storage, documentsDirectory: documents)
                #expect(!FileManager.default.fileExists(atPath: soundFile.path) && FileManager.default.fileExists(atPath: otherFile.path))
            }
        }

        #expect(RetiredMemorySettings.memoryEnabledKey == "app.memory.enabled")
        #expect(RetiredMemorySettings.proactiveScopeKey == "app.memory.proactive.provision.scope")
        #expect(RetiredMemorySettings.legacyToolKeys.count == 5)
        try withTempStorage("retired.memory") { storage in
            for key in RetiredMemorySettings.keys { storage.setValue(Data("false".utf8), forKey: key) }
            storage.setValue(Data("1".utf8), forKey: InlineActivityStepsSetting.storageKey)
            RetiredMemorySettings.remove(storage: storage)
            for key in RetiredMemorySettings.keys { #expect(storage.value(forKey: key) == nil, "\(key) is still stored") }
            #expect(storage.value(forKey: InlineActivityStepsSetting.storageKey) != nil)
            RetiredMemorySettings.remove(storage: storage)
            #expect(storage.value(forKey: InlineActivityStepsSetting.storageKey) != nil)
        }
    }

    @Test
    func `content width defaults stores validates normalises and publishes changes`() {
        let storage = InMemoryKeyValueStorage()
        #expect(MessageContentWidth.defaultValue == .compact && MessageContentWidth.configured(storage: storage) == .compact)

        var received: [MessageContentWidth] = []
        let cancellable = MessageContentWidth.publisher(storage: storage).sink { received.append($0) }
        defer { cancellable.cancel() }

        MessageContentWidth.set(.relaxed, storage: storage)
        #expect(storage.value(forKey: MessageContentWidth.storageKey) != nil && ConfigurableKit.value(forKey: MessageContentWidth.storageKey, storage: storage) == "relaxed" && MessageContentWidth.configured(storage: storage) == .relaxed)

        MessageContentWidth.set(.relaxed, storage: storage)
        MessageContentWidth.set(.compact, storage: storage)
        #expect(ConfigurableKit.value(forKey: MessageContentWidth.storageKey, storage: storage) == "compact" && MessageContentWidth.configured(storage: storage) == .compact)
        #expect(received == [.compact, .relaxed, .compact])

        for unknown in ["half", "reading", "fill", ""] {
            ConfigurableKit.set(value: unknown, forKey: MessageContentWidth.storageKey, storage: storage)
            #expect(MessageContentWidth.configured(storage: storage) == .compact)
        }
        ConfigurableKit.set(value: "fill", forKey: MessageContentWidth.storageKey, storage: storage)
        #expect(MessageContentWidth.normalise(storage: storage) == .compact && ConfigurableKit.value(forKey: MessageContentWidth.storageKey, storage: storage) == "compact")

        MessageContentWidth.set(.relaxed, storage: storage)
        #expect(MessageContentWidth.normalise(storage: storage) == .relaxed && ConfigurableKit.value(forKey: MessageContentWidth.storageKey, storage: storage) == "relaxed")

        let empty = InMemoryKeyValueStorage()
        #expect(MessageContentWidth.normalise(storage: empty) == .compact && empty.value(forKey: MessageContentWidth.storageKey) == nil)
    }

    @Test
    @MainActor
    func `compact rows centre in the reading width and relaxed rows span the window`() {
        let compact = MessageListView.listRowInsets(for: 1400, contentWidth: .compact)
        #expect(1400 - compact.left - compact.right == MessageListView.rowReadableWidth && compact.left == compact.right)
        let relaxed = MessageListView.listRowInsets(for: 1400, contentWidth: .relaxed)
        #expect(relaxed.left == MessageListView.rowHorizontalPadding && relaxed.right == MessageListView.rowHorizontalPadding)
        #expect(MessageListView.listRowInsets(for: 390, contentWidth: .compact) == MessageListView.listRowInsets(for: 390, contentWidth: .relaxed))
    }

    private func withTempStorage(_ prefix: String, _ body: (UserDefaultKeyValueStorage) throws -> Void) throws {
        let suiteName = "\(prefix).\(UUID().uuidString)"
        let suite = try #require(UserDefaults(suiteName: suiteName))
        defer { suite.removePersistentDomain(forName: suiteName) }
        try body(UserDefaultKeyValueStorage(suite: suite))
    }

    private func withTempDocuments(_ body: (URL, URL, URL) throws -> Void) throws {
        let documents = FileManager.default.temporaryDirectory.appendingPathComponent("RetiredAudioSettingsTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: documents) }
        let audioDir = documents.appendingPathComponent(RetiredAudioSettings.customAudioDirectoryName, isDirectory: true)
        try FileManager.default.createDirectory(at: audioDir, withIntermediateDirectories: true)
        let soundFile = audioDir.appendingPathComponent(RetiredAudioSettings.customAudioFileName)
        try Data("m4a".utf8).write(to: soundFile)
        try body(documents, audioDir, soundFile)
    }
}
