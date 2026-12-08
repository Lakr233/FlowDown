//
//  Value+TranslationSettings.swift
//  FlowDown
//

import Combine
import ConfigurableKit
import Foundation

/// Persisted settings shared with the iOS system Translation extension (`FlowDownTranslationProvider`).
enum TranslationSettings {
    static let structuredTranslationKey = "Translation.StructuredOutput.Enabled"
    static let structuredTranslationDefaultValue = false

    static let structuredTranslationConfigurableObject: ConfigurableObject = .init(
        icon: "list.bullet.rectangle",
        title: "Structured Translation",
        explain: "Show source and translated text segment by segment using tool calling. Requires a model that supports tool calling; otherwise only the translation is shown.",
        key: structuredTranslationKey,
        defaultValue: structuredTranslationDefaultValue,
        annotation: .toggle,
    )

    static func isStructuredTranslationEnabled(
        storage: KeyValueStorage = ConfigurableKit.storage,
    ) -> Bool {
        (ConfigurableKit.value(forKey: structuredTranslationKey, storage: storage) as Bool?)
            ?? structuredTranslationDefaultValue
    }

    static func setStructuredTranslationEnabled(
        _ enabled: Bool,
        storage: KeyValueStorage = ConfigurableKit.storage,
    ) {
        ConfigurableKit.set(value: enabled, forKey: structuredTranslationKey, storage: storage)
        syncToAppGroup(storage: storage)
    }

    static func publisher(
        storage: KeyValueStorage = ConfigurableKit.storage,
    ) -> AnyPublisher<Bool, Never> {
        ConfigurableKit.publisher(forKey: structuredTranslationKey, type: Bool.self, storage: storage)
            .map { $0 ?? structuredTranslationDefaultValue }
            .removeDuplicates()
            .eraseToAnyPublisher()
    }

    @MainActor private static var cancellables: Set<AnyCancellable> = []

    @MainActor
    static func subscribeToConfigurableItem() {
        assert(cancellables.isEmpty)
        syncToAppGroup()
        publisher()
            .receive(on: RunLoop.main)
            .sink { enabled in
                syncStructuredTranslationEnabled(enabled)
            }
            .store(in: &cancellables)
    }

    static func syncToAppGroup(storage: KeyValueStorage = ConfigurableKit.storage) {
        syncStructuredTranslationEnabled(isStructuredTranslationEnabled(storage: storage))
    }

    static func syncStructuredTranslationEnabled(_ enabled: Bool) {
        guard let url = AppGroup.sharedStructuredTranslationEnabledURL else {
            Logger.app.errorFile("unable to determine app group location, skipping structured translation setting sync")
            return
        }
        do {
            try writeSharedStructuredTranslationEnabled(enabled, to: url)
        } catch {
            Logger.app.errorFile(
                "unable to write structured translation setting on \(url.path) with error \(error.localizedDescription)"
            )
        }
    }

    static func writeSharedStructuredTranslationEnabled(_ enabled: Bool, to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true,
        )
        try Data((enabled ? "1" : "0").utf8).write(to: url, options: .atomic)
    }
}
