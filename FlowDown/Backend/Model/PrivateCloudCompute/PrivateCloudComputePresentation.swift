import ChatClientKit
import Foundation

enum PrivateCloudComputePresentation {
    static var isMacCatalyst: Bool {
        #if targetEnvironment(macCatalyst)
            true
        #else
            false
        #endif
    }

    static var notEntitledText: String {
        String(localized: "Due to Apple's restrictions, Private Cloud Compute is only available in the App Store version of FlowDown.")
    }

    static func unavailableText(for reason: PrivateCloudComputeUnavailableReason, isMacCatalyst: Bool = Self.isMacCatalyst, appleIntelligenceDisabled: Bool = false) -> String {
        switch reason {
        case .operatingSystemTooOld:
            isMacCatalyst ? String(localized: "Requires macOS 27 or later.") : String(localized: "Requires iOS 27 or later.")
        case .deviceNotEligible:
            String(localized: "Not available on this device.")
        case .systemNotReady:
            appleIntelligenceDisabled ? String(localized: "Apple Intelligence is not enabled. Check your device settings.") : String(localized: "Apple Intelligence model is not ready. Try again later.")
        case let .other(description):
            notAvailableRightNow(description)
        }
    }

    static func switchReasonText(for availability: PrivateCloudComputeAvailabilityState, isEntitled: Bool, isMacCatalyst: Bool = Self.isMacCatalyst, appleIntelligenceDisabled: Bool = false) -> String? {
        if !isPermanentlyUnsupported(availability), !isEntitled { return nil }
        return unavailableText(for: availability, isEntitled: isEntitled, isMacCatalyst: isMacCatalyst, appleIntelligenceDisabled: appleIntelligenceDisabled)
    }

    static func unavailableText(for availability: PrivateCloudComputeAvailabilityState, isEntitled: Bool, isMacCatalyst: Bool = Self.isMacCatalyst, appleIntelligenceDisabled: Bool = false) -> String? {
        if !isPermanentlyUnsupported(availability), !isEntitled { return notEntitledText }
        guard case let .unavailable(reason) = availability else { return nil }
        return unavailableText(for: reason, isMacCatalyst: isMacCatalyst, appleIntelligenceDisabled: appleIntelligenceDisabled)
    }

    static var timeLocale: Locale {
        let current = Locale.autoupdatingCurrent
        var components = Locale.Components(locale: current)
        if let language = Bundle.main.preferredLocalizations.first { components.languageComponents = .init(identifier: language) }
        components.hourCycle = current.hourCycle
        return Locale(components: components)
    }

    static func formatResetTime(_ date: Date, locale: Locale = timeLocale, timeZone: TimeZone = .current) -> String {
        var style = Date.FormatStyle(date: .omitted, time: .shortened)
        style.locale = locale
        style.timeZone = timeZone
        return date.formatted(style)
    }

    static func limitReachedText(resetDate: Date?, formatTime: (Date) -> String = { formatResetTime($0) }) -> String {
        if let resetDate {
            let time = formatTime(resetDate)
            return String(localized: "Today's limit reached. Resets at \(time).")
        }
        return String(localized: "Today's limit reached. Try again tomorrow.")
    }

    static func failureText(for failure: PrivateCloudComputeFailure, appleIntelligenceDisabled: Bool = false, formatTime: (Date) -> String = { formatResetTime($0) }) -> String {
        switch failure {
        case .networkFailure: String(localized: "You're offline. This model needs an internet connection.")
        case let .quotaLimitReached(resetDate): limitReachedText(resetDate: resetDate, formatTime: formatTime)
        case .serviceUnavailable: String(localized: "Private Cloud Compute isn't responding. Try again in a moment.")
        case let .unavailable(reason): unavailableText(for: reason, appleIntelligenceDisabled: appleIntelligenceDisabled)
        }
    }

    static func isListedInModelMenu(_ availability: PrivateCloudComputeAvailabilityState, isEntitled: Bool = true) -> Bool {
        isEntitled && !isPermanentlyUnsupported(availability)
    }

    private static func isPermanentlyUnsupported(_ availability: PrivateCloudComputeAvailabilityState) -> Bool {
        switch availability {
        case .unavailable(.operatingSystemTooOld), .unavailable(.deviceNotEligible): true
        default: false
        }
    }

    private static func notAvailableRightNow(_ reason: String) -> String {
        String(localized: "Not available right now: \(reason)")
    }
}
