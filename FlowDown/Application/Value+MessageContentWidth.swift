//
//  Value+MessageContentWidth.swift
//  FlowDown
//

import Combine
import ConfigurableKit
import Foundation

/// How wide a conversation's messages and its input run. Compact, the
/// default, keeps them to a centred column no wider than
/// `MessageListView.rowReadableWidth` (the input card, 750 pt); relaxed, they
/// span the window less the usual side padding.
enum MessageContentWidth: String, CaseIterable {
    case compact
    case relaxed

    static let storageKey = "app.appearance.message.content.width"
    static let defaultValue: MessageContentWidth = .compact

    var icon: String {
        switch self {
        case .compact: "text.justify"
        case .relaxed: "arrow.left.and.right"
        }
    }

    var title: String.LocalizationValue {
        switch self {
        case .compact: "Compact"
        case .relaxed: "Relaxed"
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

    /// The value in effect, with a stored value this build does not know — one
    /// an older build wrote — replaced by the default: the settings row reads
    /// its title from what is stored, and an unknown string would show as
    /// itself there.
    @discardableResult
    static func normalise(storage: KeyValueStorage = ConfigurableKit.storage) -> MessageContentWidth {
        let rawValue: String? = ConfigurableKit.value(forKey: storageKey, storage: storage)
        if let rawValue, !allCases.contains(where: { $0.rawValue == rawValue }) {
            set(defaultValue, storage: storage)
        }
        return configured(storage: storage)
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
        current = normalise()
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
