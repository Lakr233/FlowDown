import Foundation

enum ModelToolDateParser {
    struct ParsedDate: Equatable, Sendable {
        let date: Date
        let isDateOnly: Bool
    }

    private static let localFormats: [(pattern: String, format: String, isDateOnly: Bool)] = [
        (#"^\d{4}-\d{2}-\d{2}$"#, "yyyy-MM-dd", true),
        (#"^\d{4}-\d{2}-\d{2}[ T]\d{2}:\d{2}$"#, "yyyy-MM-dd HH:mm", false),
        (#"^\d{4}-\d{2}-\d{2}[ T]\d{2}:\d{2}:\d{2}$"#, "yyyy-MM-dd HH:mm:ss", false),
    ]

    static func parse(_ string: String, calendar: Calendar = .current) -> ParsedDate? {
        guard let trimmed = string.nilIfEmpty else { return nil }
        for entry in localFormats where matches(trimmed, pattern: entry.pattern) {
            let input = entry.isDateOnly ? trimmed : trimmed.replacingOccurrences(of: "T", with: " ")
            return parseLocal(input, format: entry.format, calendar: calendar).map { ParsedDate(date: $0, isDateOnly: entry.isDateOnly) }
        }
        return parseISO8601WithTimeZone(trimmed).map { ParsedDate(date: $0, isDateOnly: false) }
    }

    static func require(_ string: String, field: String, calendar: Calendar = .current) throws -> ParsedDate {
        guard let parsed = parse(string, calendar: calendar) else { throw invalidDateError(field: field) }
        return parsed
    }

    static func localDayStart(from string: String, calendar: Calendar = .current) -> Date? {
        parse(string, calendar: calendar).map { $0.isDateOnly ? calendar.startOfDay(for: $0.date) : $0.date }
    }

    static func localDayInclusiveEnd(from string: String, calendar: Calendar = .current) -> Date? {
        guard let parsed = parse(string, calendar: calendar) else { return nil }
        guard parsed.isDateOnly else { return parsed.date }
        let dayStart = calendar.startOfDay(for: parsed.date)
        guard let nextDay = calendar.date(byAdding: .day, value: 1, to: dayStart) else { return dayStart }
        return Date(timeIntervalSinceReferenceDate: nextDay.timeIntervalSinceReferenceDate.nextDown)
    }

    static func dueDateComponents(from string: String, calendar: Calendar = .current) -> DateComponents? {
        parse(string, calendar: calendar).map { dueDateComponents(from: $0, calendar: calendar) }
    }

    static func dueDateComponents(from parsed: ParsedDate, calendar: Calendar = .current) -> DateComponents {
        calendar.dateComponents(parsed.isDateOnly ? [.year, .month, .day] : [.year, .month, .day, .hour, .minute], from: parsed.date)
    }

    static func invalidDateError(field: String? = nil) -> NSError {
        let message = if let field, !field.isEmpty {
            String(localized: "Invalid \(field) format. Use YYYY-MM-DD (e.g. 2026-12-15), YYYY-MM-DD HH:mm (e.g. 2026-12-15 14:30), or ISO 8601.")
        } else {
            String(localized: "Invalid date format. Use YYYY-MM-DD (e.g. 2026-12-15), YYYY-MM-DD HH:mm (e.g. 2026-12-15 14:30), or ISO 8601.")
        }
        return ModelToolError.invalidArguments(message)
    }

    static func formatter(dateStyle: DateFormatter.Style, timeStyle: DateFormatter.Style, locale: Locale = .current, timeZone: TimeZone = .current) -> DateFormatter {
        DateFormatter().with {
            $0.locale = locale
            $0.timeZone = timeZone
            $0.dateStyle = dateStyle
            $0.timeStyle = timeStyle
        }
    }

    static func formatDisplayDate(_ date: Date, isDateOnly: Bool, locale: Locale = .current, timeZone: TimeZone = .current) -> String {
        formatter(dateStyle: .medium, timeStyle: isDateOnly ? .none : .short, locale: locale, timeZone: timeZone).string(from: date)
    }

    private static func matches(_ text: String, pattern: String) -> Bool {
        text.range(of: pattern, options: .regularExpression) != nil
    }

    private static func parseLocal(_ text: String, format: String, calendar: Calendar) -> Date? {
        DateFormatter().with {
            $0.locale = Locale(identifier: "en_US_POSIX")
            $0.calendar = calendar
            $0.timeZone = calendar.timeZone
            $0.isLenient = false
            $0.dateFormat = format
        }.date(from: text)
    }

    private static func parseISO8601WithTimeZone(_ trimmed: String) -> Date? {
        var candidate = trimmed
        if matches(candidate, pattern: #"^\d{4}-\d{2}-\d{2} \d{2}:\d{2}"#) {
            let idx = candidate.index(candidate.startIndex, offsetBy: 10)
            candidate.replaceSubrange(idx ... idx, with: "T")
        }
        if matches(candidate, pattern: #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}(?:[Zz]|[+-]\d{2}:?\d{2})$"#) {
            candidate.insert(contentsOf: ":00", at: candidate.index(candidate.startIndex, offsetBy: 16))
        }
        // Reject invalid dates like 2026-02-30 before ISO8601DateFormatter wraps them.
        guard candidate.count >= 10 else { return nil }
        let prefix = String(candidate.prefix(10))
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        guard matches(prefix, pattern: #"^\d{4}-\d{2}-\d{2}$"#), parseLocal(prefix, format: "yyyy-MM-dd", calendar: utc) != nil else { return nil }
        let iso = ISO8601DateFormatter()
        for options: ISO8601DateFormatter.Options in [[.withInternetDateTime, .withFractionalSeconds], [.withInternetDateTime]] {
            iso.formatOptions = options
            if let date = iso.date(from: candidate) { return date }
        }
        return nil
    }
}
