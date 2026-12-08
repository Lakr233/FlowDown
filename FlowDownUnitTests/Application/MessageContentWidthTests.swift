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
    func `content keeps to the reading width until the reader chooses otherwise`() {
        let storage = InMemoryKeyValueStorage()

        #expect(MessageContentWidth.defaultValue == .readingWidth)
        #expect(MessageContentWidth.configured(storage: storage) == .readingWidth)
    }

    @Test
    func `the choice is stored under its key and read back`() {
        let storage = InMemoryKeyValueStorage()

        MessageContentWidth.set(.fillWindow, storage: storage)
        #expect(storage.value(forKey: MessageContentWidth.storageKey) != nil)
        #expect(MessageContentWidth.configured(storage: storage) == .fillWindow)

        MessageContentWidth.set(.readingWidth, storage: storage)
        #expect(MessageContentWidth.configured(storage: storage) == .readingWidth)
    }

    @Test
    func `an unknown stored value reads as the default`() {
        let storage = InMemoryKeyValueStorage()

        ConfigurableKit.set(value: "half", forKey: MessageContentWidth.storageKey, storage: storage)
        #expect(MessageContentWidth.configured(storage: storage) == .readingWidth)
    }

    @Test
    func `the publisher sends the current choice and then each change`() {
        let storage = InMemoryKeyValueStorage()

        var received: [MessageContentWidth] = []
        let cancellable = MessageContentWidth.publisher(storage: storage).sink { received.append($0) }
        defer { cancellable.cancel() }

        MessageContentWidth.set(.fillWindow, storage: storage)
        MessageContentWidth.set(.fillWindow, storage: storage)
        MessageContentWidth.set(.readingWidth, storage: storage)
        #expect(received == [.readingWidth, .fillWindow, .readingWidth])
    }

    @Test
    @MainActor
    func `rows centre in the reading width or span the window`() {
        let wide: CGFloat = 1400
        let reading = MessageListView.listRowInsets(for: wide, contentWidth: .readingWidth)
        #expect(wide - reading.left - reading.right == MessageListView.rowReadableWidth)
        #expect(reading.left == reading.right)

        let filled = MessageListView.listRowInsets(for: wide, contentWidth: .fillWindow)
        #expect(filled.left == MessageListView.rowHorizontalPadding)
        #expect(filled.right == MessageListView.rowHorizontalPadding)

        // Narrower than the reading width, both keep the same padding.
        let narrow: CGFloat = 390
        #expect(
            MessageListView.listRowInsets(for: narrow, contentWidth: .readingWidth)
                == MessageListView.listRowInsets(for: narrow, contentWidth: .fillWindow),
        )
    }
}
