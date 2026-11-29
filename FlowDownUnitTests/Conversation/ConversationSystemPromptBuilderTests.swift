//
//  ConversationSystemPromptBuilderTests.swift
//  FlowDownUnitTests
//
//  Created by GPT-5 Codex on 4/12/26.
//

@testable import ChatClientKit
import Foundation
import Testing

@testable import FlowDown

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
  func `runtime system info is appended only when enabled`() async {
    let enabledMessages = await buildMessages(
      input: .init(
        userText: "hello",
        modelName: "test-model",
        modelWillExecuteTools: false,
      ),
      dependencies: makeFullDependencies(),
    )
    let disabledMessages = await buildMessages(
      input: .init(
        userText: "hello",
        modelName: "test-model",
        modelWillExecuteTools: false,
      ),
      dependencies: .init(runtimeSystemInfoProvider: nil),
    )

    #expect(contextText(in: enabledMessages)?.contains("runtime info for test-model") == true)
    #expect(
      promptTexts(in: disabledMessages).allSatisfy {
        !$0.contains("runtime info for")
      })
    // Nothing variable left: the user message goes out exactly as stored.
    #expect(contextText(in: disabledMessages) == nil)
    #expect(disabledMessages.last?.plainUserText == "hello")
  }

  @Test
  func `fixed parts lead and variable context rides on the final user message`() async throws {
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
      ),
      dependencies: makeFullDependencies(),
    )

    // Fixed: stored prompt, then tool guidance, both ahead of the history.
    #expect(messages.count == 5)
    #expect(messages[0].systemText == "stored prompt")
    #expect(messages[1].systemText == ConversationSystemPromptBuilder.toolGuidance)
    #expect(messages[2].plainUserText == "earlier question")
    #expect(systemTexts(in: messages).count == 2)

    // Variable: one delimited context block leading the final user message,
    // sent as a single string, then a blank line and the user's text.
    let finalText = try #require(messages.last?.userStringContent)
    #expect(finalText.hasSuffix(ConversationSystemPromptBuilder.contextSectionClosing + "\n\nfinal user message"))
    #expect(messages.last?.plainUserText == "final user message")
    let context = try #require(contextText(in: messages))
    #expect(
      context
        == ConversationSystemPromptBuilder.contextSectionOpening
        + "\nruntime info for test-model\n"
        + ConversationSystemPromptBuilder.contextSectionClosing)
  }

  @Test
  func `apple intelligence placement keeps the context in its instructions`() async throws {
    var messages: [ChatRequestBody.Message] = [.system(content: .text("stored prompt"))]
    await ConversationSystemPromptBuilder.appendMessages(
      to: &messages,
      input: .init(
        userText: "final user message",
        modelName: "test-model",
        modelWillExecuteTools: true,
        contextPlacement: .systemMessages,
      ),
      dependencies: makeFullDependencies(),
    )

    let systemTexts = systemTexts(in: messages)
    #expect(systemTexts.count == 3)
    #expect(systemTexts[0] == "stored prompt")
    #expect(systemTexts[1] == ConversationSystemPromptBuilder.toolGuidance)
    #expect(systemTexts[2] == "runtime info for test-model")
    #expect(messages.last?.plainUserText == "final user message")

    let instructions = AppleIntelligencePromptBuilder.makeInstructions(
      persona: "",
      messages: messages,
      additionalDirectives: [],
    )
    #expect(instructions.contains("runtime info for test-model"))
    #expect(!instructions.localizedCaseInsensitiveContains("memor"))
    #expect(AppleIntelligencePromptBuilder.makePrompt(from: messages) == "final user message")
  }

  @Test
  func `only apple intelligence takes the context as system messages`() {
    #expect(ConversationSystemPromptBuilder.contextPlacement(for: "cloud-model") == .finalUserMessage)
    if #available(iOS 26.0, macCatalyst 26.0, *) {
      #expect(
        ConversationSystemPromptBuilder.contextPlacement(
          for: AppleIntelligenceModel.shared.modelIdentifier) == .systemMessages)
    }
  }

  @Test
  func `runtime date has day precision with the time zone`() throws {
    let timeZone = try #require(TimeZone(identifier: "Asia/Shanghai"))
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = timeZone
    let morning = try #require(
      calendar.date(from: DateComponents(year: 2026, month: 11, day: 11, hour: 0, minute: 5)))
    let night = try #require(
      calendar.date(from: DateComponents(year: 2026, month: 11, day: 11, hour: 23, minute: 55)))

    #expect(morning.promptDay(in: timeZone) == "2026-11-11 Wednesday (Asia/Shanghai, GMT+08:00)")
    #expect(night.promptDay(in: timeZone) == morning.promptDay(in: timeZone))

    let info = ConversationSystemPromptBuilder.runtimeSystemInfo(
      modelName: "test-model",
      date: morning.promptDay(in: timeZone),
    )
    #expect(info.contains("test-model"))
    #expect(info.contains("2026-11-11 Wednesday (Asia/Shanghai, GMT+08:00)"))
    #expect(!info.contains("00:05"))
  }

  @Test
  func `live dependencies follow the runtime system prompt setting`() async throws {
    try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
    let manager = ModelManager.shared
    let original = manager.includeDynamicSystemInfo
    defer { manager.includeDynamicSystemInfo = original }

    manager.includeDynamicSystemInfo = false
    #expect(ConversationSystemPromptBuilder.Dependencies.live().runtimeSystemInfoProvider == nil)

    manager.includeDynamicSystemInfo = true
    let provider = try #require(
      ConversationSystemPromptBuilder.Dependencies.live().runtimeSystemInfoProvider)
    let info = provider("test-model")
    #expect(info.contains("test-model"))
    #expect(info.contains(Date().promptDay()))
  }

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
    .init(runtimeSystemInfoProvider: { modelName in
      "runtime info for \(modelName)"
    })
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
