//
//  ConversationSystemPromptBuilderTests.swift
//  FlowDownUnitTests
//
//  Created by GPT-5 Codex on 4/12/26.
//

@testable import ChatClientKit
@preconcurrency @testable import FlowDown
import Foundation
import Storage
import Testing

@Suite(.serialized)
struct ConversationSystemPromptBuilderTests {
  @Test
  func `tool guidance is added only when tools execute`() async throws {
    let withTools = await buildMessages(
      input: .init(
        userText: "continue",
        modelName: "test-model",
        modelWillExecuteTools: true,
      ),
      dependencies: .init(runtimeSystemInfoProvider: nil),
    )
    let withoutTools = await buildMessages(
      input: .init(
        userText: "continue",
        modelName: "test-model",
        modelWillExecuteTools: false,
      ),
      dependencies: .init(runtimeSystemInfoProvider: nil),
    )

    let guidance = try #require(lastSystemText(in: withTools))
    #expect(guidance == ConversationSystemPromptBuilder.toolGuidance)
    #expect(systemTexts(in: withoutTools).isEmpty)
    #expect(withTools.last?.plainUserText == "continue")
    #expect(withoutTools.last?.plainUserText == "continue")
  }

  @Test(arguments: [true, false])
  func `prompt never mentions memory`(_ modelWillExecuteTools: Bool) async {
    let messages = await buildMessages(
      input: .init(
        userText: "continue",
        modelName: "test-model",
        modelWillExecuteTools: modelWillExecuteTools,
        userMessageTimestamp: Self.sampleTimestamp,
      ),
      dependencies: makeFullDependencies(),
    )

    #expect(
      promptTexts(in: messages).allSatisfy {
        !$0.localizedCaseInsensitiveContains("memor")
      })
    #expect(
      promptTexts(in: messages).allSatisfy {
        !$0.contains("Recent conversation context")
      })
    #expect(!ConversationSystemPromptBuilder.toolGuidance.localizedCaseInsensitiveContains("memor"))
  }

  @Test
  func `prompt carries no web search mode`() async {
    let messages = await buildMessages(
      input: .init(
        userText: "search this",
        modelName: "test-model",
        modelWillExecuteTools: false,
      ),
      dependencies: .init(runtimeSystemInfoProvider: nil),
    )

    #expect(
      promptTexts(in: messages).allSatisfy {
        !$0.contains("Web Search Mode:")
      })
  }

  @Test
  func `runtime system info and timestamps are appended only when enabled`() async {
    let enabledMessages = await buildMessages(
      input: .init(
        userText: "hello",
        modelName: "test-model",
        modelWillExecuteTools: false,
        userMessageTimestamp: Self.sampleTimestamp,
      ),
      dependencies: makeFullDependencies(),
    )
    let disabledMessages = await buildMessages(
      input: .init(
        userText: "hello",
        modelName: "test-model",
        modelWillExecuteTools: false,
        userMessageTimestamp: Self.sampleTimestamp,
      ),
      dependencies: .init(runtimeSystemInfoProvider: nil, messageTimestampProvider: nil),
    )

    #expect(systemTexts(in: enabledMessages) == ["runtime info for test-model"])
    #expect(contextText(in: enabledMessages)?.contains(Self.sampleTimestamp) == true)

    #expect(systemTexts(in: disabledMessages).isEmpty)
    #expect(contextText(in: disabledMessages) == nil)
    #expect(disabledMessages.last?.userStringContent == "hello")
  }

  @Test
  func `fixed runtime info and tool guidance lead and only the frozen timestamp rides on the user message`() async throws {
    var messages: [ChatRequestBody.Message] = [
      .system(content: .text("stored prompt")),
      .user(content: .text("earlier question")),
      .assistant(content: .text("earlier answer")),
    ]
    await ConversationSystemPromptBuilder.appendMessages(
      to: &messages,
      input: .init(
        userText: "final user message",
        modelName: "test-model",
        modelWillExecuteTools: true,
        userMessageTimestamp: Self.sampleTimestamp,
      ),
      dependencies: makeFullDependencies(),
    )

    // Fixed: stored prompt, fixed runtime info (model + locale), then tool guidance,
    // all ahead of the history.
    #expect(messages.count == 6)
    #expect(messages[0].systemText == "stored prompt")
    #expect(messages[1].systemText == "runtime info for test-model")
    #expect(messages[2].systemText == ConversationSystemPromptBuilder.toolGuidance)
    #expect(messages[3].plainUserText == "earlier question")
    #expect(systemTexts(in: messages).count == 3)

    // Per-message timestamp: one delimited context block leading the user message,
    // sent as a single string, then a blank line and the user's text.
    let finalText = try #require(messages.last?.userStringContent)
    #expect(finalText.hasSuffix(ConversationSystemPromptBuilder.contextSectionClosing + "\n\nfinal user message"))
    #expect(messages.last?.plainUserText == "final user message")
    let context = try #require(contextText(in: messages))
    #expect(
      context
        == ConversationSystemPromptBuilder.contextSectionOpening
        + "\nCurrent Time: \(Self.sampleTimestamp)\n"
        + ConversationSystemPromptBuilder.contextSectionClosing)
    // Fixed runtime info does not leak into the per-message context block.
    #expect(!context.contains("runtime info for test-model"))
  }

  @Test
  func `apple intelligence placement keeps runtime info and minute timestamp in its instructions`() async throws {
    var messages: [ChatRequestBody.Message] = [.system(content: .text("stored prompt"))]
    await ConversationSystemPromptBuilder.appendMessages(
      to: &messages,
      input: .init(
        userText: "final user message",
        modelName: "test-model",
        modelWillExecuteTools: true,
        userMessageTimestamp: Self.sampleTimestamp,
        contextPlacement: .systemMessages,
      ),
      dependencies: makeFullDependencies(),
    )

    let systemTexts = systemTexts(in: messages)
    #expect(systemTexts.count == 4)
    #expect(systemTexts[0] == "stored prompt")
    #expect(systemTexts[1] == "runtime info for test-model")
    #expect(systemTexts[2] == ConversationSystemPromptBuilder.toolGuidance)
    #expect(systemTexts[3] == "Current Time: \(Self.sampleTimestamp)")
    #expect(messages.last?.userStringContent == "final user message")

    let instructions = AppleIntelligencePromptBuilder.makeInstructions(
      persona: "",
      messages: messages,
      additionalDirectives: [],
    )
    #expect(instructions.contains("runtime info for test-model"))
    #expect(instructions.contains(Self.sampleTimestamp))
    #expect(!instructions.localizedCaseInsensitiveContains("memor"))
    #expect(AppleIntelligencePromptBuilder.makePrompt(from: messages) == "final user message")
  }

  @Test
  func `only apple intelligence and private cloud compute take the context as system messages`() {
    #expect(ConversationSystemPromptBuilder.contextPlacement(for: "cloud-model") == .finalUserMessage)
    #expect(
      ConversationSystemPromptBuilder.contextPlacement(
        for: PrivateCloudComputeCenter.modelIdentifier) == .systemMessages)
    if #available(iOS 26.0, macCatalyst 26.0, *) {
      #expect(
        ConversationSystemPromptBuilder.contextPlacement(
          for: AppleIntelligenceModel.shared.modelIdentifier) == .systemMessages)
    }
  }

  @Test
  func `promptDateTime has minute precision with date weekday and time zone`() throws {
    let timeZone = try #require(TimeZone(identifier: "Asia/Shanghai"))
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = timeZone
    let startOfMinute = try #require(
      calendar.date(from: DateComponents(year: 2026, month: 12, day: 9, hour: 22, minute: 52, second: 3)))
    let endOfMinute = try #require(
      calendar.date(from: DateComponents(year: 2026, month: 12, day: 9, hour: 22, minute: 52, second: 58)))
    let nextMinute = try #require(
      calendar.date(from: DateComponents(year: 2026, month: 12, day: 9, hour: 22, minute: 53, second: 0)))

    #expect(startOfMinute.promptDateTime(in: timeZone) == "2026-12-09 22:52 Wednesday (Asia/Shanghai, GMT+08:00)")
    #expect(endOfMinute.promptDateTime(in: timeZone) == startOfMinute.promptDateTime(in: timeZone))
    #expect(nextMinute.promptDateTime(in: timeZone) == "2026-12-09 22:53 Wednesday (Asia/Shanghai, GMT+08:00)")

    let info = ConversationSystemPromptBuilder.runtimeSystemInfo(
      modelName: "test-model",
      localeIdentifier: "en_US",
    )
    #expect(info.contains("test-model"))
    #expect(info.contains("en_US"))
    #expect(!info.contains("2026-12-09"))
  }

  @Test
  func `live dependencies follow the runtime system prompt setting`() async throws {
    try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
    let manager = ModelManager.shared
    let original = manager.includeDynamicSystemInfo
    defer { manager.includeDynamicSystemInfo = original }

    manager.includeDynamicSystemInfo = false
    let disabled = ConversationSystemPromptBuilder.Dependencies.live()
    #expect(disabled.runtimeSystemInfoProvider == nil)
    #expect(disabled.messageTimestampProvider == nil)

    manager.includeDynamicSystemInfo = true
    let enabled = ConversationSystemPromptBuilder.Dependencies.live()
    let runtimeProvider = try #require(enabled.runtimeSystemInfoProvider)
    let timestampProvider = try #require(enabled.messageTimestampProvider)
    let info = runtimeProvider("test-model")
    #expect(info.contains("test-model"))
    #expect(info.contains(Locale.current.identifier))
    let timestampText = timestampProvider(Self.sampleTimestamp)
    #expect(timestampText.contains(Self.sampleTimestamp))
  }

  @Test
  @MainActor
  func `session replay preserves frozen timestamps leaves legacy messages untouched and respects setting`() async throws {
    try await withTemporarySession { _, session in
      session.appendNewMessage(role: .system) { $0.update(\.document, to: "System prompt") }

      // Legacy user message without timestamp metadata.
      session.appendNewMessage(role: .user) { $0.update(\.document, to: "Legacy question") }
      session.appendNewMessage(role: .assistant) { $0.update(\.document, to: "Legacy answer") }

      // New user message with frozen timestamp metadata.
      let stampedUser = session.appendNewMessage(role: .user) { $0.update(\.document, to: "New question") }
      session.recordPromptTimestamp(Self.sampleTimestamp, on: stampedUser)

      // Attachment holder row should never receive a timestamp even if metadata is written.
      let holder = session.appendNewMessage(role: .user) { $0.update(\.document, to: "Received an image") }
      session.markAsAttachmentHolder(holder)
      session.recordPromptTimestamp(Self.sampleTimestamp, on: holder)

      session.appendNewMessage(role: .assistant) { $0.update(\.document, to: "New answer") }

      // 1. Enabled + .finalUserMessage: stamped user gets exact frozen context, legacy & holder stay plain.
      var enabledReplay: [ChatRequestBody.Message] = []
      await session.buildInitialRequestMessages(
        &enabledReplay,
        [],
        contextPlacement: .finalUserMessage,
        includeDynamicSystemInfo: true,
      )
      let enabledUserTexts = enabledReplay.compactMap(\.userStringContent)
      #expect(enabledUserTexts == [
        "Legacy question",
        ConversationSystemPromptBuilder.userMessageText("New question", timestamp: Self.sampleTimestamp),
        "Received an image",
      ])

      // 2. Disabled: omits every timestamp, including stamped messages.
      var disabledReplay: [ChatRequestBody.Message] = []
      await session.buildInitialRequestMessages(
        &disabledReplay,
        [],
        contextPlacement: .finalUserMessage,
        includeDynamicSystemInfo: false,
      )
      let disabledUserTexts = disabledReplay.compactMap(\.userStringContent)
      #expect(disabledUserTexts == [
        "Legacy question",
        "New question",
        "Received an image",
      ])

      // 3. .systemMessages (Apple Intelligence / PCC): user history stays free of <context> blocks.
      var systemPlacementReplay: [ChatRequestBody.Message] = []
      await session.buildInitialRequestMessages(
        &systemPlacementReplay,
        [],
        contextPlacement: .systemMessages,
        includeDynamicSystemInfo: true,
      )
      let systemPlacementUserTexts = systemPlacementReplay.compactMap(\.userStringContent)
      #expect(systemPlacementUserTexts == [
        "Legacy question",
        "New question",
        "Received an image",
      ])

      // 4. Editing a stamped user message keeps its frozen timestamp immutable.
      session.update(messageIdentifier: stampedUser.objectId, content: "Edited question")
      try await waitUntil { stampedUser.document == "Edited question" }
      #expect(session.promptTimestamp(of: stampedUser) == Self.sampleTimestamp)
    }
  }

  private static let sampleTimestamp = "2026-12-09 22:52 Wednesday (Asia/Shanghai, GMT+08:00)"

  private func buildMessages(
    input: ConversationSystemPromptBuilder.Input,
    dependencies: ConversationSystemPromptBuilder.Dependencies,
  ) async -> [ChatRequestBody.Message] {
    var messages: [ChatRequestBody.Message] = []
    await ConversationSystemPromptBuilder.appendMessages(
      to: &messages,
      input: input,
      dependencies: dependencies,
    )
    return messages
  }

  private func makeFullDependencies() -> ConversationSystemPromptBuilder.Dependencies {
    .init(
      runtimeSystemInfoProvider: { modelName in
        "runtime info for \(modelName)"
      },
      messageTimestampProvider: { timestamp in
        "Current Time: \(timestamp)"
      },
    )
  }

  private func systemTexts(in messages: [ChatRequestBody.Message]) -> [String] {
    messages.compactMap(\.systemText)
  }

  /// The context block leading the final user message, nil when it has none.
  private func contextText(in messages: [ChatRequestBody.Message]) -> String? {
    messages.last?.userTextSplit.context
  }

  /// Everything the builder adds as prompt text: system messages and the
  /// final user message's context part.
  private func promptTexts(in messages: [ChatRequestBody.Message]) -> [String] {
    systemTexts(in: messages) + [contextText(in: messages)].compactMap { $0 }
  }

  private func lastSystemText(in messages: [ChatRequestBody.Message]) -> String? {
    systemTexts(in: messages).last
  }

  @MainActor
  private func withTemporarySession(
    _ body: @MainActor (Conversation, ConversationSession) async throws -> Void,
  ) async throws {
    try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
    let conversation = sdb.conversationMake { conversation in
      conversation.update(\.title, to: "Prompt Builder Tests \(UUID().uuidString.prefix(8))")
    }
    let session = ConversationSessionManager.shared.session(for: conversation.id)
    do {
      try await body(conversation, session)
      ConversationManager.shared.deleteConversation(identifier: conversation.id)
    } catch {
      ConversationManager.shared.deleteConversation(identifier: conversation.id)
      throw error
    }
  }

  @MainActor
  private func waitUntil(
    timeout: Duration = .seconds(5),
    pollInterval: Duration = .milliseconds(20),
    _ condition: @MainActor () -> Bool,
  ) async throws {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
      if condition() { return }
      try await Task.sleep(for: pollInterval)
    }
    throw NSError(
      domain: "ConversationSystemPromptBuilderTests",
      code: 1,
      userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for condition."],
    )
  }
}

extension ChatRequestBody.Message {
  fileprivate var systemText: String? {
    switch self {
    case .system(let content, _):
      if case .text(let text) = content {
        return text
      }
      return nil
    default:
      return nil
    }
  }

  /// The text the user typed, without any leading context block.
  fileprivate var plainUserText: String? {
    userTextSplit.text
  }

  /// The whole content of a user message sent as a single string.
  fileprivate var userStringContent: String? {
    if case .user(.text(let text), _) = self { return text }
    return nil
  }

  /// A user string split into its leading `<context>` block and the text
  /// after the blank line that follows it.
  fileprivate var userTextSplit: (context: String?, text: String?) {
    guard let text = userStringContent else { return (nil, nil) }
    let opening = ConversationSystemPromptBuilder.contextSectionOpening
    let closing = ConversationSystemPromptBuilder.contextSectionClosing + "\n\n"
    guard text.hasPrefix(opening), let end = text.range(of: closing) else { return (nil, text) }
    return (
      String(text[..<end.lowerBound]) + ConversationSystemPromptBuilder.contextSectionClosing,
      String(text[end.upperBound...])
    )
  }
}
