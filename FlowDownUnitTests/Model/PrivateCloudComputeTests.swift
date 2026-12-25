@testable import ChatClientKit
import ConfigurableKit
@testable import FlowDown
import Foundation
import Testing

@Suite(.serialized, .globalAppState)
struct PrivateCloudComputeTests {
    private typealias PCC = PrivateCloudComputePresentation
    private typealias LogLines = ModelTest.Locked<[(PrivateCloudComputeRequestLog.Level, String)]>

    static let appStoreText = String(localized: "Due to Apple's restrictions, Private Cloud Compute is only available in the App Store version of FlowDown.")
    static let macOS27Text = String(localized: "Requires macOS 27 or later.")
    static let iOS27Text = String(localized: "Requires iOS 27 or later.")
    static let deviceText = String(localized: "Not available on this device.")

    @Test(arguments: [
        (PrivateCloudComputeAvailabilityState.available, true, true), (.unavailable(.systemNotReady), true, true), (.unavailable(.other("x")), true, true),
        (.unavailable(.operatingSystemTooOld), true, false), (.unavailable(.deviceNotEligible), true, false),
        (.available, false, false), (.unavailable(.systemNotReady), false, false),
    ])
    func `model menu listing depends on availability and entitlement`(state: PrivateCloudComputeAvailabilityState, isEntitled: Bool, expected: Bool) {
        #expect(PCC.isListedInModelMenu(state, isEntitled: isEntitled) == expected)
    }

    @Test(arguments: [
        (PrivateCloudComputeAvailabilityState.available, false, false, PrivateCloudComputeTests.appStoreText as String?),
        (.unavailable(.systemNotReady), false, false, PrivateCloudComputeTests.appStoreText),
        (.unavailable(.other("x")), false, false, PrivateCloudComputeTests.appStoreText),
        (.unavailable(.operatingSystemTooOld), false, true, PrivateCloudComputeTests.macOS27Text),
        (.unavailable(.deviceNotEligible), false, false, PrivateCloudComputeTests.deviceText),
        (.available, true, false, nil),
        (.unavailable(.deviceNotEligible), true, false, PrivateCloudComputeTests.deviceText),
    ])
    func `unavailable text reflects entitlement and permanent hardware limits`(state: PrivateCloudComputeAvailabilityState, isEntitled: Bool, isMacCatalyst: Bool, expected: String?) {
        #expect(PCC.notEntitledText == Self.appStoreText && PCC.unavailableText(for: state, isEntitled: isEntitled, isMacCatalyst: isMacCatalyst) == expected)
    }

    @Test(arguments: [
        (PrivateCloudComputeAvailabilityState.available, false, false, nil as String?),
        (.unavailable(.systemNotReady), false, false, nil),
        (.unavailable(.operatingSystemTooOld), false, true, PrivateCloudComputeTests.macOS27Text),
        (.unavailable(.deviceNotEligible), false, false, PrivateCloudComputeTests.deviceText),
        (.available, true, false, nil),
        (.unavailable(.systemNotReady), true, false, PrivateCloudComputePresentation.unavailableText(for: .systemNotReady)),
    ])
    func `switch reason text and footer split entitlement notice from permanent reasons`(state: PrivateCloudComputeAvailabilityState, isEntitled: Bool, isMacCatalyst: Bool, expected: String?) {
        let footer = AppleIntelligenceModelDescriptions.sectionFooter
        #expect(AppleIntelligenceModelDescriptions.sectionFooter(isEntitled: true) == footer && AppleIntelligenceModelDescriptions.sectionFooter(isEntitled: false) == footer + "\n" + Self.appStoreText)
        #expect(PCC.switchReasonText(for: state, isEntitled: isEntitled, isMacCatalyst: isMacCatalyst) == expected)
    }

    @Test(arguments: [
        (PrivateCloudComputeUnavailableReason.operatingSystemTooOld, false, false, PrivateCloudComputeTests.iOS27Text),
        (.operatingSystemTooOld, true, false, PrivateCloudComputeTests.macOS27Text),
        (.deviceNotEligible, false, false, PrivateCloudComputeTests.deviceText),
        (.systemNotReady, false, true, String(localized: "Apple Intelligence is not enabled. Check your device settings.")),
        (.other("someNewReason"), false, false, String(localized: "Not available right now: \("someNewReason")")),
    ])
    func `unavailable reasons read as plain sentences`(reason: PrivateCloudComputeUnavailableReason, isMacCatalyst: Bool, disabled: Bool, expected: String) {
        #expect(PCC.unavailableText(for: reason, isMacCatalyst: isMacCatalyst, appleIntelligenceDisabled: disabled) == expected)
    }

    @Test
    func `entitlement error, iOS default entitlement, failure texts, and reset time locale`() throws {
        let center = PrivateCloudComputeCenter.shared
        #expect(center.failureText(from: PrivateCloudComputeCenter.NotEntitledError()) == Self.appStoreText && center.failure(from: PrivateCloudComputeCenter.NotEntitledError()) == nil)
        #if !targetEnvironment(macCatalyst)
            #expect(PrivateCloudComputeEntitlement.isGranted && center.isEntitled)
        #endif

        let time = "3:00 PM"
        let reset = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(PCC.failureText(for: .quotaLimitReached(resetDate: reset), formatTime: { _ in time }) == String(localized: "Today's limit reached. Resets at \(time)."))
        #expect(PCC.failureText(for: .quotaLimitReached(resetDate: nil)) == String(localized: "Today's limit reached. Try again tomorrow."))
        #expect(PCC.failureText(for: .networkFailure) == String(localized: "You're offline. This model needs an internet connection."))
        #expect(PCC.failureText(for: .serviceUnavailable) == String(localized: "Private Cloud Compute isn't responding. Try again in a moment."))

        let utc = try #require(TimeZone(identifier: "UTC"))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utc
        let date = try #require(calendar.date(from: .init(year: 2026, month: 11, day: 22, hour: 15)))
        var zh24 = Locale.Components(identifier: "zh-Hans_CN")
        zh24.hourCycle = .zeroToTwentyThree
        #expect(PCC.formatResetTime(date, locale: Locale(components: zh24), timeZone: utc) == "15:00")
        var zh12 = Locale.Components(identifier: "zh-Hans_CN")
        zh12.hourCycle = .oneToTwelve
        let zh12Text = PCC.formatResetTime(date, locale: Locale(components: zh12), timeZone: utc)
        #expect(zh12Text.contains("下午") && zh12Text.contains("3:00"))
        let en = PCC.formatResetTime(date, locale: Locale(identifier: "en_US"), timeZone: utc)
        #expect(en.contains("3:00") && en.contains("PM"))
    }

    @Test @MainActor
    func `copy formatting, English model names, retired settings, and menu toggle`() throws {
        for text in [
            AppleIntelligenceModelNames.localModel, AppleIntelligenceModelNames.privateCloudComputeModel,
            AppleIntelligenceModelNames.local, AppleIntelligenceModelNames.privateCloudCompute,
            AppleIntelligenceModelDescriptions.local, AppleIntelligenceModelDescriptions.privateCloudCompute,
            AppleIntelligenceModelDescriptions.sectionFooter,
        ] {
            #expect(!text.isEmpty && !text.contains("·") && !text.contains("•") && !text.contains("・"))
        }
        #expect(AppleIntelligenceModelNames.localModel == "Apple Intelligence Local" && AppleIntelligenceModelNames.privateCloudComputeModel == "Private Cloud Compute")
        #expect(AppleIntelligenceModelNames.privateCloudCompute == "Private Cloud Compute" && AppleIntelligenceModelNames.local != "Local (Apple Intelligence Model)")
        #expect(ModelManager.shared.modelName(identifier: PrivateCloudComputeCenter.modelIdentifier) == AppleIntelligenceModelNames.privateCloudComputeModel)

        let description = AppleIntelligenceModelDescriptions.privateCloudCompute
        let reason = PCC.unavailableText(for: .systemNotReady)
        #expect(AppleIntelligenceModelDescriptions.text(description: description, unavailableReason: nil) == description)
        #expect(AppleIntelligenceModelDescriptions.text(description: description, unavailableReason: "") == description)
        #expect(AppleIntelligenceModelDescriptions.text(description: description, unavailableReason: reason) == description + "\n" + reason)

        try ModelTest.withTempDefaults("pcc.retired") { storage in
            let key = ModelManager.retiredCloudReasoningEffortKey
            storage.setValue(Data("deep".utf8), forKey: key)
            storage.setValue(Data("1".utf8), forKey: ModelManager.privateCloudComputeEnabledKey)
            ModelManager.removeRetiredSettings(storage: storage)
            #expect(storage.value(forKey: key) == nil && storage.value(forKey: ModelManager.privateCloudComputeEnabledKey) != nil)
        }

        let manager = ModelManager.shared
        let (savedCloud, savedLocal) = (manager.privateCloudComputeEnabled, manager.appleIntelligenceEnabled)
        defer {
            manager.privateCloudComputeEnabled = savedCloud
            manager.appleIntelligenceEnabled = savedLocal
        }
        let center = PrivateCloudComputeCenter.shared
        let listable = PCC.isListedInModelMenu(center.availabilityState)
        manager.privateCloudComputeEnabled = false
        manager.appleIntelligenceEnabled = true
        #expect(!center.isListedInModelMenu)
        manager.privateCloudComputeEnabled = true
        manager.appleIntelligenceEnabled = false
        #expect(center.isListedInModelMenu == listable)
    }

    private struct SampleError: LocalizedError {
        var errorDescription: String? { "sample failure" }
    }

    private func makeLoggedService(_ stream: @escaping @Sendable (ChatRequestBody) async throws -> AnyAsyncSequence<ChatResponseChunk>) -> (PrivateCloudComputeLoggingChatService, LogLines) {
        let lines = LogLines([])
        let log = PrivateCloudComputeRequestLog(id: "test") { level, line in lines.withLock { $0.append((level, line)) } }
        return (PrivateCloudComputeLoggingChatService(inner: ChatServiceSpy(streamHandler: stream), log: log), lines)
    }

    private func collect(_ service: any ChatService) async throws -> [ChatResponseChunk] {
        var chunks: [ChatResponseChunk] = []
        for try await chunk in try await service.streamingChat(body: ChatRequestBody(messages: [.user(content: .text("你好"))])) { chunks.append(chunk) }
        return chunks
    }

    @Test
    func `request log records normal stream, empty reply, stream error, pre-stream error, and framework events`() async throws {
        let (normalService, normalLines) = makeLoggedService { _ in AnyAsyncSequence(makeResponseStream([.reasoning("hm"), .text("你好"), .text("！")])) }
        let normalChunks = try await collect(normalService)
        #expect(normalChunks == [.reasoning("hm"), .text("你好"), .text("！")])
        for needle in ["[PCC test] request start", "entitlement=", "availability=", "first chunk (reasoning)", "request finished after", "textChunks=2 (3 chars)"] {
            #expect(normalLines.value.contains { $0.1.contains(needle) })
        }
        #expect(normalLines.value.filter { $0.0 == .error }.isEmpty)

        let (emptyService, emptyLines) = makeLoggedService { _ in AnyAsyncSequence(makeResponseStream([])) }
        let emptyChunks = try await collect(emptyService)
        #expect(emptyChunks.isEmpty && emptyLines.value.contains { $0.0 == .error && $0.1.contains("finished without any output") })

        let (streamErrService, streamErrLines) = makeLoggedService { _ in
            AnyAsyncSequence(AsyncThrowingStream<ChatResponseChunk, Error> { cont in
                cont.yield(.text("partial"))
                cont.finish(throwing: SampleError())
            })
        }
        await #expect(throws: SampleError.self) { _ = try await collect(streamErrService) }
        #expect(streamErrLines.value.contains { $0.0 == .error && $0.1.contains("request failed after") && $0.1.contains("SampleError") })
        #expect(!streamErrLines.value.contains { $0.1.contains("sample failure") }, "what an error says of itself is not in the log")

        let (preErrService, preErrLines) = makeLoggedService { _ in throw SampleError() }
        await #expect(throws: SampleError.self) { _ = try await collect(preErrService) }
        #expect(preErrLines.value.contains { $0.0 == .error && $0.1.contains("request failed before streaming") })

        let description = PrivateCloudComputeRequestLog.describe(PrivateCloudComputeUnavailableError(reason: .systemNotReady))
        #expect(description.contains("PrivateCloudComputeUnavailableError") && description.contains("mapped=unavailable"))

        let eventLines = LogLines([])
        let log = PrivateCloudComputeRequestLog(id: "ev") { level, line in eventLines.withLock { $0.append((level, line)) } }
        log.record(.sessionCreated(historyEntries: 0, tools: 0, instructionsLength: 12, promptLength: 2, reasoningDepth: .deep))
        log.record(.requestSent)
        log.record(.snapshot(index: 1, contentLength: 2, reasoningLength: 0, transcriptEntries: 3))
        log.record(.snapshot(index: 2, contentLength: 3, reasoningLength: 0, transcriptEntries: 3))
        log.record(.finished(snapshots: 2, contentLength: 3, reasoningLength: 0))
        log.record(.failed(snapshots: 0, error: SampleError()))
        for needle in ["[PCC ev] session created: history=0 tools=0 instructionsChars=12 promptChars=2 reasoning=deep", "streamResponse called", "snapshot #1", "framework stream finished: snapshots=2"] {
            #expect(eventLines.value.contains { $0.1.contains(needle) })
        }
        #expect(!eventLines.value.contains { $0.1.contains("snapshot #2") })
        #expect(eventLines.value.contains { $0.0 == .error && $0.1.contains("framework stream threw after 0 snapshots: SampleError") })
    }
}
