@testable import ChatClientKit
@preconcurrency @testable import FlowDown
import Foundation
import MarkdownParser
import MarkdownView
import Storage
import Testing
import UIKit

let sampleRichMarkdown = """
Some **bold** text and a [link](https://example.com) that has to wrap when
the container gets narrow enough to break the line.

- first item
- second item

```swift
let value = 42
```

| Name | Cost |
| --- | --- |
| one | 3 ms |

A closing paragraph so the document has more than one block to stack.
"""

@MainActor
func withTemporarySession(prefix: String = "Interface", _ body: @MainActor (ConversationSession) async throws -> Void) async throws {
    try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
    let conversation = sdb.conversationMake { $0.update(\.title, to: "\(prefix) \(UUID().uuidString.prefix(8))") }
    defer { ConversationManager.shared.deleteConversation(identifier: conversation.id) }
    let session = ConversationSessionManager.shared.session(for: conversation.id)
    await session.waitUntilOpen()
    try await body(session)
}

@MainActor
func withWindow<T>(size: CGSize = CGSize(width: 400, height: 800), root: UIViewController? = nil, makeKey: Bool = false, _ body: @MainActor (UIWindow, UIViewController) throws -> T) throws -> T {
    let controller = root ?? UIViewController()
    let window = UIWindow(frame: CGRect(origin: .zero, size: size))
    window.rootViewController = controller
    if makeKey { window.makeKeyAndVisible() } else { window.isHidden = false }
    defer { window.isHidden = true }
    return try body(window, controller)
}

@MainActor
func withAsyncWindow<T>(size: CGSize = CGSize(width: 400, height: 800), root: UIViewController? = nil, makeKey: Bool = false, _ body: @MainActor (UIWindow, UIViewController) async throws -> T) async throws -> T {
    let controller = root ?? UIViewController()
    let window = UIWindow(frame: CGRect(origin: .zero, size: size))
    window.rootViewController = controller
    if makeKey { window.makeKeyAndVisible() } else { window.isHidden = false }
    defer { window.isHidden = true }
    return try await body(window, controller)
}

func withUserDefaultsKey(_ key: String, _ body: (UserDefaults) throws -> Void) rethrows {
    let defaults = UserDefaults.standard
    let previous = defaults.object(forKey: key)
    defer { defaults.set(previous, forKey: key) }
    try body(defaults)
}

func withIsolatedDefaults(_ prefix: String = "InterfaceTests", _ body: (UserDefaults) throws -> Void) throws {
    let suite = "\(prefix).\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defaults.removePersistentDomain(forName: suite)
    defer { defaults.removePersistentDomain(forName: suite) }
    try body(defaults)
}

func withTemporaryStorage(_ body: (TemporaryStorage) throws -> Void) rethrows {
    let storage = TemporaryStorage(id: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: storage.storageDir) }
    try body(storage)
}

@MainActor
func makeMarkdownContent(_ text: String, theme: MarkdownTheme) -> MarkdownContent {
    MarkdownContent(repairing: MarkdownParser().parse(text), theme: theme)
}

@MainActor
extension ConversationSession {
    @discardableResult func addUser(_ text: String) -> Message { appendNewMessage(role: .user) { $0.update(\.document, to: text) } }
    @discardableResult func addSearch(_ status: Message.WebSearchStatus) -> Message { appendNewMessage(role: .webSearch) { $0.update(\.webSearchStatus, to: status) } }

    @discardableResult
    func addAssistant(_ text: String? = nil, reasoning: String? = nil, duration: Double? = nil, placeholder: Bool = false) -> Message {
        let message = appendNewMessage(role: .assistant) {
            if let reasoning { $0.update(\.reasoningContent, to: reasoning) }
            if let duration { $0.update(\.thinkingDuration, to: duration) }
            if let text { $0.update(\.document, to: text) }
        }
        if placeholder { markDocumentAsPlaceholder(message) }
        return message
    }

    @discardableResult
    func addTool(_ name: String, state: Int = 1, message text: String = "Done.", request: ToolRequest? = nil) -> Message {
        let message = appendNewMessage(role: .toolHint)
        if let request { encodeToolRequestAndAttachToToolMessage(request, message: message) }
        message.update(\.toolStatus, to: .init(name: name, state: state, message: text))
        return message
    }

    func listEntries(isExecuting: Bool = false, showsSteps: Bool = false) -> [MessageListView.Entry] {
        let listView = MessageListView()
        listView.session = self
        return listView.entries(from: messages, isExecuting: isExecuting, showsSteps: showsSteps)
    }

    func entriesWithoutDates(isExecuting: Bool = false) -> [MessageListView.Entry] {
        listEntries(isExecuting: isExecuting).filter { if case let .hint(id, _) = $0 { !id.hasPrefix("date.") } else { true } }
    }

    func nonHintEntries(isExecuting: Bool = false) -> [MessageListView.Entry] { listEntries(isExecuting: isExecuting).filter { !$0.isHint } }
    func activitySummaries(isExecuting: Bool = false, showsSteps: Bool = false) -> [MessageListView.ActivitySummary] { listEntries(isExecuting: isExecuting, showsSteps: showsSteps).compactMap(\.activity) }
}

extension MessageListView.Entry {
    var isUser: Bool { if case .userContent = self { true } else { false } }
    var isHint: Bool { if case .hint = self { true } else { false } }
    var activity: MessageListView.ActivitySummary? { if case let .activity(s) = self { s } else { nil } }
    var aiReply: MessageListView.MessageRepresentation? { if case let .aiContent(_, r, _) = self { r } else { nil } }
    var aiAttachments: MessageListView.Attachments? { if case let .aiContent(_, _, a) = self { a } else { nil } }
    var toolAttachments: MessageListView.Attachments? { if case let .toolAttachments(_, a) = self { a } else { nil } }
    var errorDescription: String? { if case let .error(_, _, d) = self { d } else { nil } }
}
