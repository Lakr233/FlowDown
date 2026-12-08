//
//  Value+MessageContentWidth.swift
//  FlowDown
//

import Combine
import ConfigurableKit
import Foundation

/// How wide a conversation's messages and its input run. At reading width,
/// the default, they keep to a centred column no wider than
/// `MessageListView.rowReadableWidth` (the input card, 750 pt); filling the
/// window, they span it less the usual side padding.
enum MessageContentWidth: String, CaseIterable {
    case readingWidth = "reading"
    case fillWindow = "fill"

    static let storageKey = "app.appearance.message.content.width"
    static let defaultValue: MessageContentWidth = .readingWidth

    var icon: String {
        switch self {
        case .readingWidth: "text.justify"
        case .fillWindow: "arrow.left.and.right"
        }
    }

    var title: String.LocalizationValue {
        switch self {
        case .readingWidth: "Align to Reading Width"
        case .fillWindow: "Expand to Fill Window"
        }
    }

    static let configurableObject: ConfigurableObject = .init(
        icon: "arrow.left.and.right.square",
        title: "Content Width",
        explain: "Adjust the width of messages and the input box in conversations.",
        key: storageKey,
        defaultValue: defaultValue.rawValue,
        annotation: .menu {
            MessageContentWidth.allCases.map { item in
                MenuAnnotation.Option(
                    icon: item.icon,
                    title: item.title,
                    rawValue: item.rawValue,
                )
            }
        },
    )

    /// The stored choice, or the default when nothing (or nothing known) is stored.
    static func configured(storage: KeyValueStorage = ConfigurableKit.storage) -> MessageContentWidth {
        let rawValue: String? = ConfigurableKit.value(forKey: storageKey, storage: storage)
        return rawValue.flatMap(MessageContentWidth.init(rawValue:)) ?? defaultValue
    }

    static func set(_ value: MessageContentWidth, storage: KeyValueStorage = ConfigurableKit.storage) {
        ConfigurableKit.set(value: value.rawValue, forKey: storageKey, storage: storage)
    }

    /// The current value, then each change.
    static func publisher(storage: KeyValueStorage = ConfigurableKit.storage) -> AnyPublisher<MessageContentWidth, Never> {
        ConfigurableKit.publisher(forKey: storageKey, type: String.self, storage: storage)
            .map { $0.flatMap(MessageContentWidth.init(rawValue:)) ?? defaultValue }
            .removeDuplicates()
            .eraseToAnyPublisher()
    }

    /// What layout reads: kept on the main thread, set before
    /// `didChange` tells the open conversations to lay out again.
    @MainActor private(set) static var current: MessageContentWidth = defaultValue
    @MainActor static let didChange = PassthroughSubject<MessageContentWidth, Never>()
    @MainActor private static var cancellables: Set<AnyCancellable> = []

    @MainActor
    static func subscribeToConfigurableItem() {
        assert(cancellables.isEmpty)
        current = configured()
        publisher()
            .receive(on: RunLoop.main)
            .sink { value in
                MainActor.assumeIsolated {
                    guard current != value else { return }
                    current = value
                    didChange.send(value)
                }
            }
            .store(in: &cancellables)
    }
}
