import Foundation

enum AppGroup {
    static let identifier = "group.wiki.qaq"

    static var sharedDefaults: UserDefaults? { UserDefaults(suiteName: identifier) }

    private static func path(_ components: String...) -> URL? {
        guard let root = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: identifier)?.appendingPathComponent("FlowDown") else { return nil }
        return components.reduce(root) { $0.appendingPathComponent($1) }
    }

    static var sharedCloudModelsURL: URL? { path("Models", "Cloud") }
    static var sharedSubscriptionAccountsURL: URL? { path("Models", "Subscriptions") }
    static var sharedSubscriptionLocksURL: URL? { path("Locks") }
    static var sharedKeyboardDirectoryURL: URL? { path("Keyboard") }
    static var sharedKeyboardRecoveryWAVURL: URL? { path("Keyboard", "recovery.wav") }
    static var sharedKeyboardRecoveryTextURL: URL? { path("Keyboard", "recovery.txt") }
    static var sharedKeyboardFallbackTranscriptURL: URL? { path("Keyboard", "fallback-transcript.json") }
    static var sharedAdditionalPromptURL: URL? { path("Prompts", "Additional.txt") }
    static var sharedPrivateCloudComputeEnabledURL: URL? { path("Models", "PrivateCloudComputeEnabled.txt") }
    static var sharedStructuredTranslationEnabledURL: URL? { path("Translation", "StructuredTranslationEnabled.txt") }

    static let subscriptionStateDidChangeNotification = "wiki.qaq.flowdown.subscription.stateDidChange"
    static let keyboardSettingsDidChangeNotification = "wiki.qaq.flowdown.keyboard.settingsDidChange"

    static func ensureDirectoryExcludedFromBackup(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        var target = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? target.setResourceValues(values)
    }

    static func readText(from url: URL?) -> String {
        guard let url, let data = try? Data(contentsOf: url) else { return "" }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func readBool(from url: URL?, default defaultValue: Bool) -> Bool {
        guard let url, let data = try? Data(contentsOf: url) else { return defaultValue }
        let value = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return defaultValue ? !(value == "0" || value == "false") : (value == "1" || value == "true")
    }

    static func writeBool(_ value: Bool, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data((value ? "1" : "0").utf8).write(to: url, options: .atomic)
    }
}
