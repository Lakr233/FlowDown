import ChatClientKit
import Foundation
import FoundationModels
#if targetEnvironment(macCatalyst)
    import Security
#endif

enum PrivateCloudComputeEntitlement {
    static let key = "com.apple.developer.private-cloud-compute"
    #if DEBUG
        static let debugEnvironmentKey = "FLOWDOWN_PCC_ENTITLEMENT"
    #endif

    static let isGranted: Bool = resolve().granted
    static var diagnosticDescription: String { resolve().description }

    private static func resolve() -> (granted: Bool, description: String) {
        #if DEBUG
            if ProcessInfo.processInfo.environment[debugEnvironmentKey] == "missing" {
                return (false, "missing (\(debugEnvironmentKey)=missing)")
            }
        #endif
        #if targetEnvironment(macCatalyst)
            switch signedValue() {
            case true?: return (true, "granted (code signature)")
            case false?: return (false, "missing (code signature)")
            case nil: return (true, "assumed granted (code signature unreadable)")
            }
        #else
            return (true, "assumed granted (iOS)")
        #endif
    }

    #if targetEnvironment(macCatalyst)
        private static func signedValue() -> Bool? {
            guard let task = SecTaskCreateFromSelf(nil) else { return nil }
            var error: Unmanaged<CFError>?
            let value = SecTaskCopyValueForEntitlement(task, key as CFString, &error)
            if let error {
                error.release()
                return nil
            }
            return (value as? Bool) ?? false
        }
    #endif
}

final class PrivateCloudComputeCenter: @unchecked Sendable {
    static let shared = PrivateCloudComputeCenter()
    static var modelIdentifier: String { PrivateCloudComputeIdentity.modelIdentifier }
    private init() {}

    var availabilityState: PrivateCloudComputeAvailabilityState {
        #if DEBUG
            if let fixture = PrivateCloudComputeFixture.current { return fixture.availability }
        #endif
        #if compiler(>=6.4)
            if #available(iOS 27.0, macCatalyst 27.0, *) { return PrivateCloudComputeModel.shared.availabilityState }
        #endif
        return .unavailable(.operatingSystemTooOld)
    }

    var isEntitled: Bool { PrivateCloudComputeEntitlement.isGranted }
    var isAvailable: Bool { isEntitled && availabilityState.isAvailable }

    var appleIntelligenceDisabled: Bool {
        if #available(iOS 26.0, macCatalyst 26.0, *) { return SystemLanguageModel.default.availability == .unavailable(.appleIntelligenceNotEnabled) }
        return false
    }

    var isListedInModelMenu: Bool {
        ModelManager.shared.privateCloudComputeEnabled && PrivateCloudComputePresentation.isListedInModelMenu(availabilityState, isEntitled: isEntitled)
    }

    var unavailableText: String? {
        PrivateCloudComputePresentation.unavailableText(for: availabilityState, isEntitled: isEntitled, appleIntelligenceDisabled: appleIntelligenceDisabled)
    }

    var switchReasonText: String? {
        PrivateCloudComputePresentation.switchReasonText(for: availabilityState, isEntitled: isEntitled, appleIntelligenceDisabled: appleIntelligenceDisabled)
    }

    var isOnDeviceModelAvailable: Bool {
        #if DEBUG
            if PrivateCloudComputeFixture.treatsOnDeviceModelAsAvailable { return true }
        #endif
        if #available(iOS 26.0, macCatalyst 26.0, *) { return AppleIntelligenceModel.shared.isAvailable }
        return false
    }

    func failure(from error: any Error) -> PrivateCloudComputeFailure? {
        #if DEBUG
            if let error = error as? PrivateCloudComputeFixture.FixtureError { return error.failure }
        #endif
        if let error = error as? PrivateCloudComputeUnavailableError { return .unavailable(error.reason) }
        #if compiler(>=6.4)
            if #available(iOS 27.0, macCatalyst 27.0, *) { return PrivateCloudComputeModel.failure(from: error) }
        #endif
        return nil
    }

    func failureText(from error: any Error) -> String? {
        if error is NotEntitledError { return PrivateCloudComputePresentation.notEntitledText }
        return failure(from: error).map { PrivateCloudComputePresentation.failureText(for: $0, appleIntelligenceDisabled: appleIntelligenceDisabled) }
    }

    struct NotEntitledError: LocalizedError {
        var errorDescription: String? { PrivateCloudComputePresentation.notEntitledText }
    }

    func makeChatService(log: PrivateCloudComputeRequestLog? = nil) throws -> any ChatService {
        guard isEntitled else { throw NotEntitledError() }
        #if DEBUG
            if let fixture = PrivateCloudComputeFixture.current { return PrivateCloudComputeFixture.ChatClient(fixture: fixture) }
        #endif
        #if compiler(>=6.4)
            if #available(iOS 27.0, macCatalyst 27.0, *) {
                var eventHandler: (@Sendable (PrivateCloudComputeStreamEvent) -> Void)?
                if let log { eventHandler = { log.record($0) } }
                return PrivateCloudComputeChatClient(configuration: .init(reasoningDepth: .deep, eventHandler: eventHandler))
            }
        #endif
        throw PrivateCloudComputeUnavailableError(reason: .operatingSystemTooOld)
    }
}

#if DEBUG
    enum PrivateCloudComputeFixture: String, CaseIterable {
        case available, deviceNotEligible, systemNotReady
        case limitReached, limitReachedWithoutResetDate, networkFailure, serviceUnavailable

        static let environmentKey = "FLOWDOWN_PCC_FIXTURE"
        static let onDeviceEnvironmentKey = "FLOWDOWN_PCC_FIXTURE_ON_DEVICE"

        static var current: PrivateCloudComputeFixture? {
            guard PrivateCloudComputeIdentity.isSupportedOperatingSystem else { return nil }
            return ProcessInfo.processInfo.environment[environmentKey].flatMap(Self.init(rawValue:))
        }

        static var treatsOnDeviceModelAsAvailable: Bool {
            current != nil && ProcessInfo.processInfo.environment[onDeviceEnvironmentKey] == "available"
        }

        static var fixtureResetDate: Date {
            Calendar.current.date(bySettingHour: 15, minute: 0, second: 0, of: Date()) ?? Date()
        }

        var availability: PrivateCloudComputeAvailabilityState {
            switch self {
            case .deviceNotEligible: .unavailable(.deviceNotEligible)
            case .systemNotReady: .unavailable(.systemNotReady)
            default: .available
            }
        }

        struct FixtureError: LocalizedError {
            let failure: PrivateCloudComputeFailure
            var errorDescription: String? { "Fixture failure: \(failure)" }
        }

        final class ChatClient: ChatService, @unchecked Sendable {
            let errorCollector = ErrorCollector.new()
            let fixture: PrivateCloudComputeFixture
            static let sampleReasoning = "[Fixture] Scripted reasoning from the DEBUG fixture."
            static let sampleReply = "[Fixture] This reply is sample output from the DEBUG Private Cloud Compute fixture. No model was called."

            init(fixture: PrivateCloudComputeFixture) { self.fixture = fixture }

            func streamingChat(body _: ChatRequestBody) async throws -> AnyAsyncSequence<ChatResponseChunk> {
                if let error = simulatedError() { throw error }
                let chunks: [ChatResponseChunk] = [.reasoning(Self.sampleReasoning)]
                    + Self.sampleReply.split(separator: " ", omittingEmptySubsequences: false).enumerated().map { .text($0 == 0 ? String($1) : " " + $1) }
                return AnyAsyncSequence(AsyncThrowingStream { cont in
                    let task = Task {
                        for chunk in chunks {
                            try? await Task.sleep(for: .milliseconds(40))
                            if Task.isCancelled { break }
                            cont.yield(chunk)
                        }
                        cont.finish()
                    }
                    cont.onTermination = { _ in task.cancel() }
                })
            }

            private func simulatedError() -> (any Error)? {
                switch fixture {
                case .available: return nil
                case .deviceNotEligible, .systemNotReady:
                    if case let .unavailable(reason) = fixture.availability { return PrivateCloudComputeUnavailableError(reason: reason) }
                    return nil
                case .limitReached, .limitReachedWithoutResetDate, .networkFailure, .serviceUnavailable:
                    #if compiler(>=6.4)
                        if #available(iOS 27.0, macCatalyst 27.0, *) {
                            return switch fixture {
                            case .limitReached: PrivateCloudComputeLanguageModel.Error.quotaLimitReached(.init(resetDate: PrivateCloudComputeFixture.fixtureResetDate, debugDescription: "Fixture: daily limit reached"))
                            case .limitReachedWithoutResetDate: PrivateCloudComputeLanguageModel.Error.quotaLimitReached(.init(debugDescription: "Fixture: daily limit reached"))
                            case .networkFailure: PrivateCloudComputeLanguageModel.Error.networkFailure(.init(debugDescription: "Fixture: offline"))
                            default: PrivateCloudComputeLanguageModel.Error.serviceUnavailable(.init(debugDescription: "Fixture: busy"))
                            }
                        }
                    #endif
                    let failure: PrivateCloudComputeFailure = switch fixture {
                    case .limitReached: .quotaLimitReached(resetDate: PrivateCloudComputeFixture.fixtureResetDate)
                    case .limitReachedWithoutResetDate: .quotaLimitReached(resetDate: nil)
                    case .networkFailure: .networkFailure
                    default: .serviceUnavailable
                    }
                    return FixtureError(failure: failure)
                }
            }
        }
    }
#endif
