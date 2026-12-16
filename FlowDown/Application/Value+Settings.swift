import ChatClientKit
import Combine
import ConfigurableKit
import Foundation
import MarkdownView
import MLX
import UIKit

private extension ConfigurableKit {
    static func boolPublisher(forKey key: String, default defaultValue: Bool, storage: KeyValueStorage = ConfigurableKit.storage) -> AnyPublisher<Bool, Never> {
        publisher(forKey: key, type: Bool.self, storage: storage).map { $0 ?? defaultValue }.removeDuplicates().eraseToAnyPublisher()
    }
}

extension UIUserInterfaceStyle {
    static let cases: [UIUserInterfaceStyle] = [.light, .dark, .unspecified]
    static let storageKey = "app.appearance.UIUserInterfaceStyle"
    private static var cancellables: Set<AnyCancellable> = []

    var icon: String { self == .light ? "sun.max" : self == .dark ? "moon" : "circle" }
    var title: String.LocalizationValue {
        switch self {
        case .light: "Light"
        case .dark: "Dark"
        default: "System"
        }
    }

    var catalystAppearance: NSObject? {
        let name: String? = self == .light ? "NSAppearanceNameAqua" : self == .dark ? "NSAppearanceNameDarkAqua" : nil
        return name.flatMap {
            (NSClassFromString("NSAppearance") as? NSObject.Type)?
                .perform(NSSelectorFromString("appearanceNamed:"), with: $0)?.takeUnretainedValue() as? NSObject
        }
    }

    static let configurableObject = ConfigurableObject(
        icon: "lightbulb", title: "Appearance", explain: "Override system appearance, either light or dark.",
        key: storageKey, defaultValue: UIUserInterfaceStyle.unspecified.rawValue,
        annotation: .menu { cases.map { .init(icon: $0.icon, title: $0.title, rawValue: $0.rawValue) } },
    )

    static func subscribeToConfigurableItem() {
        assert(cancellables.isEmpty)
        ConfigurableKit.publisher(forKey: storageKey, type: Int.self).sink { input in
            UIView.animate(withDuration: 0.25) { apply(style: input.flatMap(UIUserInterfaceStyle.init(rawValue:)) ?? .unspecified) }
        }.store(in: &cancellables)
        reapplyConfiguredStyle()
    }

    static func apply(style: Self) {
        #if targetEnvironment(macCatalyst)
            let selector = Selector(("setAppearance:"))
            guard let app = (NSClassFromString("NSApplication") as? NSObject.Type)?.value(forKey: "sharedApplication") as? NSObject,
                  app.responds(to: selector)
            else { return }
            app.perform(selector, with: style.catalystAppearance)
        #else
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows).forEach { $0.overrideUserInterfaceStyle = style }
        #endif
    }

    static func configuredStyle() -> UIUserInterfaceStyle {
        (ConfigurableKit.value(forKey: storageKey) as Int?).flatMap(UIUserInterfaceStyle.init(rawValue:)) ?? .unspecified
    }
    static func reapplyConfiguredStyle() { apply(style: configuredStyle()) }
}

extension MarkdownTheme.FontScale {
    var title: String.LocalizationValue {
        switch self {
        case .tiny: "Tiny"
        case .small: "Small"
        case .middle: "Middle"
        case .large: "Large"
        case .huge: "Huge"
        }
    }
}

extension MarkdownTheme {
    static let storageKey = "app.appearance.MarkdownTheme.font.scale"
    private static var cancellables: Set<AnyCancellable> = []
    static let fontScaleDidChange = PassthroughSubject<Void, Never>()
    static let configurableObject = ConfigurableObject(
        icon: "wand.and.rays", title: "Font Size", explain: "Adjust the font size of the markdown content.",
        key: storageKey, defaultValue: FontScale.middle.rawValue,
        annotation: .menu { FontScale.allCases.map { .init(icon: "circle", title: $0.title, rawValue: $0.rawValue) } },
    )

    @MainActor
    static func subscribeToConfigurableItem() {
        assert(cancellables.isEmpty)
        ConfigurableKit.publisher(forKey: storageKey, type: String.self).receive(on: RunLoop.main).sink { input in
            guard let scale = input.flatMap(FontScale.init(rawValue:)) else { return }
            Logger.ui.debugFile("applying font scale to markdown fonts: \(scale)")
            MarkdownTheme.default.scaleFont(by: scale)
            fontScaleDidChange.send(())
        }.store(in: &cancellables)
    }
}

enum MessageContentWidth: String, CaseIterable {
    case compact, relaxed

    static let storageKey = "app.appearance.message.content.width"
    static let defaultValue: MessageContentWidth = .compact
    @MainActor private(set) static var current: MessageContentWidth = defaultValue
    @MainActor static let didChange = PassthroughSubject<MessageContentWidth, Never>()
    @MainActor private static var cancellables: Set<AnyCancellable> = []

    var icon: String { self == .compact ? "text.justify" : "arrow.left.and.right" }
    var title: String.LocalizationValue {
        switch self {
        case .compact: "Compact"
        case .relaxed: "Relaxed"
        }
    }

    static let configurableObject = ConfigurableObject(
        icon: "arrow.left.and.right.square", title: "Content Width", explain: "Adjust the width of messages and the input box in conversations.",
        key: storageKey, defaultValue: defaultValue.rawValue,
        annotation: .menu { allCases.map { .init(icon: $0.icon, title: $0.title, rawValue: $0.rawValue) } },
    )

    static func configured(storage: KeyValueStorage = ConfigurableKit.storage) -> MessageContentWidth {
        (ConfigurableKit.value(forKey: storageKey, storage: storage) as String?).flatMap(Self.init(rawValue:)) ?? defaultValue
    }
    static func set(_ value: MessageContentWidth, storage: KeyValueStorage = ConfigurableKit.storage) {
        ConfigurableKit.set(value: value.rawValue, forKey: storageKey, storage: storage)
    }
    @discardableResult
    static func normalise(storage: KeyValueStorage = ConfigurableKit.storage) -> MessageContentWidth {
        if let raw: String = ConfigurableKit.value(forKey: storageKey, storage: storage), !allCases.contains(where: { $0.rawValue == raw }) { set(defaultValue, storage: storage) }
        return configured(storage: storage)
    }
    static func publisher(storage: KeyValueStorage = ConfigurableKit.storage) -> AnyPublisher<MessageContentWidth, Never> {
        ConfigurableKit.publisher(forKey: storageKey, type: String.self, storage: storage)
            .map { $0.flatMap(Self.init(rawValue:)) ?? defaultValue }.removeDuplicates().eraseToAnyPublisher()
    }

    @MainActor
    static func subscribeToConfigurableItem() {
        assert(cancellables.isEmpty)
        current = normalise()
        publisher().receive(on: RunLoop.main).sink { value in
            MainActor.assumeIsolated {
                guard current != value else { return }
                current = value
                didChange.send(value)
            }
        }.store(in: &cancellables)
    }
}

extension EditorBehavior {
    static let pasteAsFileStorageKey = "app.editor.paste.as.file"
    static let useConfirmationOnSendKey = "app.editor.confirmation.on.send"
    private static var cancellables: Set<AnyCancellable> = []
    static let useConfirmationOnSendConfigurableObject = ConfigurableObject(
        icon: "checkmark.circle", title: "Confirmation on Send",
        explain: "Enable this to require Command + Enter to send message. On touch devices, you will need to tap the send button manually.",
        key: useConfirmationOnSendKey, defaultValue: false, annotation: .toggle,
    )
    static let pasteAsFileConfigurableObject = ConfigurableObject(
        icon: "doc.text", title: "Paste as File",
        explain: "When enabled, large content pasted into the editor will be attached as a file. You can tap on the file to edit it.",
        key: pasteAsFileStorageKey, defaultValue: true, annotation: .toggle,
    )

    static func subscribeToConfigurableItem() {
        assert(cancellables.isEmpty)
        let bindings: [(String, String, (Bool) -> Void)] = [
            (useConfirmationOnSendKey, "confirmation on send", { useConfirmationOnSend = $0 }),
            (pasteAsFileStorageKey, "paste as file", { pasteLargeTextContentAsFile = $0 }),
        ]
        for (key, label, apply) in bindings {
            ConfigurableKit.publisher(forKey: key, type: Bool.self).sink {
                guard let value = $0 else { return }
                Logger.ui.debugFile("applying editor behavior: \(label): \(value)")
                apply(value)
            }.store(in: &cancellables)
        }
    }
}

enum InlineActivityStepsSetting {
    static let storageKey = "app.chat.activity.inline.steps"
    static let defaultValue = false
    static let configurableObject = ConfigurableObject(
        icon: "text.bubble", title: "Show Thinking and Tool Calls",
        explain: "Show the model's thinking and each tool call as text in the chat while it replies. Trace is still available.",
        key: storageKey, defaultValue: defaultValue, annotation: .toggle,
    )

    static func isEnabled() -> Bool { (ConfigurableKit.value(forKey: storageKey) as Bool?) ?? defaultValue }
    static func setEnabled(_ enabled: Bool) { ConfigurableKit.set(value: enabled, forKey: storageKey) }
    static var publisher: AnyPublisher<Bool, Never> { ConfigurableKit.boolPublisher(forKey: storageKey, default: defaultValue) }
}

/// Development switch for the FlowDown 6.0 conversation path (kwwk sends the requests and runs the tools, conversations
/// live in `.fdconv` files). Off by default and for internal testing only; it has no settings UI. While it is off the
/// app behaves exactly as before.
///
/// On when the stored value is true, or for one launch when the launch arguments contain `launchArgument` (Xcode: the
/// scheme's or the test plan's arguments; `xcrun simctl launch <device> wiki.qaq.flow -FDKWWKPath`) or the environment
/// has `environmentVariable` set to 1 (the simulator tool passes only environment variables: `simulator launch
/// wiki.qaq.flow --env FD_KWWK_PATH=1`).
enum KWWKPathSwitch {
    static let storageKey = "app.development.kwwk.path"
    static let launchArgument = "-FDKWWKPath"
    static let environmentVariable = "FD_KWWK_PATH"
    static let defaultValue = false

    static func isEnabled(
        arguments: [String] = ProcessInfo.processInfo.arguments, environment: [String: String] = ProcessInfo.processInfo.environment,
        storage: KeyValueStorage = ConfigurableKit.storage,
    ) -> Bool {
        if arguments.dropFirst().contains(launchArgument) { return true }
        if environment[environmentVariable] == "1" { return true }
        return (ConfigurableKit.value(forKey: storageKey, storage: storage) as Bool?) ?? defaultValue
    }

    static func setEnabled(_ enabled: Bool, storage: KeyValueStorage = ConfigurableKit.storage) {
        ConfigurableKit.set(value: enabled, forKey: storageKey, storage: storage)
    }
}

enum TranslationSettings {
    static let structuredTranslationKey = "Translation.StructuredOutput.Enabled"
    static let structuredTranslationDefaultValue = false
    @MainActor private static var cancellables: Set<AnyCancellable> = []
    static let structuredTranslationConfigurableObject = ConfigurableObject(
        icon: "list.bullet.rectangle", title: "Structured Translation",
        explain: "Show source and translated text segment by segment using tool calling. Requires a model that supports tool calling; otherwise only the translation is shown.",
        key: structuredTranslationKey, defaultValue: structuredTranslationDefaultValue, annotation: .toggle,
    )

    static func isStructuredTranslationEnabled(storage: KeyValueStorage = ConfigurableKit.storage) -> Bool {
        (ConfigurableKit.value(forKey: structuredTranslationKey, storage: storage) as Bool?) ?? structuredTranslationDefaultValue
    }
    static func setStructuredTranslationEnabled(_ enabled: Bool, storage: KeyValueStorage = ConfigurableKit.storage) {
        ConfigurableKit.set(value: enabled, forKey: structuredTranslationKey, storage: storage)
        syncToAppGroup(storage: storage)
    }
    static func publisher(storage: KeyValueStorage = ConfigurableKit.storage) -> AnyPublisher<Bool, Never> {
        ConfigurableKit.boolPublisher(forKey: structuredTranslationKey, default: structuredTranslationDefaultValue, storage: storage)
    }

    @MainActor
    static func subscribeToConfigurableItem() {
        assert(cancellables.isEmpty)
        syncToAppGroup()
        publisher().receive(on: RunLoop.main).sink { syncStructuredTranslationEnabled($0) }.store(in: &cancellables)
    }

    static func syncToAppGroup(storage: KeyValueStorage = ConfigurableKit.storage) {
        syncStructuredTranslationEnabled(isStructuredTranslationEnabled(storage: storage))
    }
    static func syncStructuredTranslationEnabled(_ enabled: Bool) {
        guard let url = AppGroup.sharedStructuredTranslationEnabledURL else {
            return Logger.app.errorFile("unable to determine app group location, skipping structured translation setting sync")
        }
        do { try writeSharedStructuredTranslationEnabled(enabled, to: url) }
        catch { Logger.app.errorFile("unable to write structured translation setting on \(url.path) with error \(error.localizedDescription)") }
    }
    static func writeSharedStructuredTranslationEnabled(_ enabled: Bool, to url: URL) throws { try AppGroup.writeBool(enabled, to: url) }
}

extension MLX.GPU {
    static let isSupportedKey = "Device.isMlxSupported"
    static var isSupported: Bool { ConfigurableKit.value(forKey: isSupportedKey) ?? false }
    static let retiredCacheSizeKey = "wiki.qaq.MLX.GPU.cacheSize"
    private nonisolated(unsafe) static var memoryPressureSource: DispatchSourceMemoryPressure?
    private nonisolated(unsafe) static var memoryWarningObserver: NSObjectProtocol?

    static func startMemoryPressureMonitoring() {
        (ConfigurableKit.storage as? UserDefaultKeyValueStorage)?.setValue(nil, forKey: retiredCacheSizeKey)
        #if targetEnvironment(simulator) || arch(x86_64)
            return
        #else
            assert(Thread.isMainThread)
            guard memoryPressureSource == nil else { return }
            memoryWarningObserver = NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { _ in
                requestOffload(reason: "memory warning")
            }
            let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
            source.setEventHandler { [weak source] in
                if let event = source?.data {
                    requestOffload(reason: event.contains(.critical) ? "critical memory pressure" : "memory pressure warning")
                }
            }
            source.activate()
            memoryPressureSource = source
        #endif
    }

    static func requestOffload(reason: String) {
        guard isSupported else { return }
        Logger.model.infoFile("requesting MLX offload: \(reason)")
        Task { await LocalInferenceQueue.shared.requestOffload() }
    }

    static func offloadRuntimeResources() async {
        guard isSupported else { return }
        await MLXModelCoordinator.shared.reset()
        MLX.Memory.clearCache()
        Logger.model.infoFile("offloaded MLX runtime resources")
    }
}
