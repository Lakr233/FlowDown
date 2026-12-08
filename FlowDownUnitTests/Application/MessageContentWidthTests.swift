import Combine
import ConfigurableKit
@preconcurrency @testable import FlowDown
import Foundation
import Testing
import UIKit

/// Its own store and publisher: what the tests write never reaches the app's
/// settings, whose shared publisher the running app listens to.
private final class InMemoryKeyValueStorage: KeyValueStorage {
    static let valueUpdatePublisher = PassthroughSubject<(String, Data?), Never>()
    let valueUpdatePublisher = PassthroughSubject<(String, Data?), Never>()
    private var values: [String: Data] = [:]

    func value(forKey key: String) -> Data? {
        values[key]
    }

    func setValue(_ data: Data?, forKey key: String) {
        values[key] = data
        valueUpdatePublisher.send((key, data))
    }
}

struct MessageContentWidthTests {
    @Test
    func `content width is compact until the reader chooses otherwise`() {
        let storage = InMemoryKeyValueStorage()

        #expect(MessageContentWidth.defaultValue == .compact)
        #expect(MessageContentWidth.configured(storage: storage) == .compact)
    }

    @Test
    func `the choice is stored under its key and read back`() {
        let storage = InMemoryKeyValueStorage()

        MessageContentWidth.set(.relaxed, storage: storage)
        #expect(storage.value(forKey: MessageContentWidth.storageKey) != nil)
        #expect(ConfigurableKit.value(forKey: MessageContentWidth.storageKey, storage: storage) == "relaxed")
        #expect(MessageContentWidth.configured(storage: storage) == .relaxed)

        MessageContentWidth.set(.compact, storage: storage)
        #expect(ConfigurableKit.value(forKey: MessageContentWidth.storageKey, storage: storage) == "compact")
        #expect(MessageContentWidth.configured(storage: storage) == .compact)
    }

    @Test
    func `an unknown stored value reads as the default`() {
        let storage = InMemoryKeyValueStorage()

        for unknown in ["half", "reading", "fill", ""] {
            ConfigurableKit.set(value: unknown, forKey: MessageContentWidth.storageKey, storage: storage)
            #expect(MessageContentWidth.configured(storage: storage) == .compact)
        }
    }

    @Test
    func `an unknown stored value is replaced by the default at launch`() {
        let storage = InMemoryKeyValueStorage()

        ConfigurableKit.set(value: "fill", forKey: MessageContentWidth.storageKey, storage: storage)
        #expect(MessageContentWidth.normalise(storage: storage) == .compact)
        #expect(ConfigurableKit.value(forKey: MessageContentWidth.storageKey, storage: storage) == "compact")

        // A known choice, or none at all, is left as it is.
        MessageContentWidth.set(.relaxed, storage: storage)
        #expect(MessageContentWidth.normalise(storage: storage) == .relaxed)
        #expect(ConfigurableKit.value(forKey: MessageContentWidth.storageKey, storage: storage) == "relaxed")

        let empty = InMemoryKeyValueStorage()
        #expect(MessageContentWidth.normalise(storage: empty) == .compact)
        #expect(empty.value(forKey: MessageContentWidth.storageKey) == nil)
    }

    @Test
    func `the publisher sends the current choice and then each change`() {
        let storage = InMemoryKeyValueStorage()

        var received: [MessageContentWidth] = []
        let cancellable = MessageContentWidth.publisher(storage: storage).sink { received.append($0) }
        defer { cancellable.cancel() }

        MessageContentWidth.set(.relaxed, storage: storage)
        MessageContentWidth.set(.relaxed, storage: storage)
        MessageContentWidth.set(.compact, storage: storage)
        #expect(received == [.compact, .relaxed, .compact])
    }

    @Test
    @MainActor
    func `compact rows centre in the reading width and relaxed rows span the window`() {
        let wide: CGFloat = 1400
        let compact = MessageListView.listRowInsets(for: wide, contentWidth: .compact)
        #expect(wide - compact.left - compact.right == MessageListView.rowReadableWidth)
        #expect(compact.left == compact.right)

        let relaxed = MessageListView.listRowInsets(for: wide, contentWidth: .relaxed)
        #expect(relaxed.left == MessageListView.rowHorizontalPadding)
        #expect(relaxed.right == MessageListView.rowHorizontalPadding)

        // Narrower than the reading width, both keep the same padding.
        let narrow: CGFloat = 390
        #expect(
            MessageListView.listRowInsets(for: narrow, contentWidth: .compact)
                == MessageListView.listRowInsets(for: narrow, contentWidth: .relaxed),
        )
    }
}
