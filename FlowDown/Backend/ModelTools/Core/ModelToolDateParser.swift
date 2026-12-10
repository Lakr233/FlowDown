//
//  ModelToolDateParser.swift
//  FlowDown
//

import Foundation

/// Lenient local-first date and timestamp parser shared by Calendar and Reminders tools.
///
/// Accepted formats:
/// - Bare local date: `YYYY-MM-DD` (interpreted in `calendar.timeZone`, `isDateOnly == true`)
/// - Local date and time without offset: `YYYY-MM-DD HH:mm`, `YYYY-MM-DD HH:mm:ss`,
///   `YYYY-MM-DDTHH:mm`, `YYYY-MM-DDTHH:mm:ss` (interpreted in `calendar.timeZone`, `isDateOnly == false`)
/// - Full ISO 8601 with `Z` or `±HH:MM` / `±HHMM` offset, with or without fractional seconds
///   (interpreted in the specified timezone, `isDateOnly == false`)
enum ModelToolDateParser {
    struct ParsedDate: Equatable, Sendable {
        let date: Date
        let isDateOnly: Bool
    }

    /// Parses a bare date, local date-time, or ISO 8601 timestamp.
    static func parse(_ string: String, calendar: Calendar = .current) -> ParsedDate? {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // 1. Bare local date: YYYY-MM-DD
        if matches(trimmed, pattern: #"^\d{4}-\d{2}-\d{2}$"#) {
            guard let date = parseLocal(trimmed, format: "yyyy-MM-dd", calendar: calendar) else {
                return nil
            }
            return ParsedDate(date: date, isDateOnly: true)
        }

        // 2. Local date and time without timezone suffix:
        //    YYYY-MM-DD HH:mm, YYYY-MM-DD HH:mm:ss, YYYY-MM-DDTHH:mm, YYYY-MM-DDTHH:mm:ss
        if matches(trimmed, pattern: #"^\d{4}-\d{2}-\d{2}[ T]\d{2}:\d{2}$"#) {
            let normalized = trimmed.replacingOccurrences(of: "T", with: " ")
            guard let date = parseLocal(normalized, format: "yyyy-MM-dd HH:mm", calendar: calendar) else {
                return nil
            }
            return ParsedDate(date: date, isDateOnly: false)
        }

        if matches(trimmed, pattern: #"^\d{4}-\d{2}-\d{2}[ T]\d{2}:\d{2}:\d{2}$"#) {
            let normalized = trimmed.replacingOccurrences(of: "T", with: " ")
            guard let date = parseLocal(normalized, format: "yyyy-MM-dd HH:mm:ss", calendar: calendar) else {
                return nil
            }
            return ParsedDate(date: date, isDateOnly: false)
        }

        // 3. Full ISO 8601 with explicit timezone (Z or ±HH:MM / ±HHMM), with or without fractional seconds.
        if let isoDate = parseISO8601WithTimeZone(trimmed) {
            return ParsedDate(date: isoDate, isDateOnly: false)
        }

        return nil
    }

    /// Start bound for a query range: bare dates resolve to local midnight of that day;
    /// timestamps keep their exact instant.
    static func localDayStart(from string: String, calendar: Calendar = .current) -> Date? {
        guard let parsed = parse(string, calendar: calendar) else { return nil }
        if parsed.isDateOnly {
            return calendar.startOfDay(for: parsed.date)
        }
        return parsed.date
    }

    /// Inclusive end bound for a query range: bare dates resolve to the last instant
    /// before the next local midnight; timestamps keep their exact instant.
    static func localDayInclusiveEnd(from string: String, calendar: Calendar = .current) -> Date? {
        guard let parsed = parse(string, calendar: calendar) else { return nil }
        if parsed.isDateOnly {
            let dayStart = calendar.startOfDay(for: parsed.date)
            guard let nextDay = calendar.date(byAdding: .day, value: 1, to: dayStart) else {
                return dayStart
            }
            return Date(timeIntervalSinceReferenceDate: nextDay.timeIntervalSinceReferenceDate.nextDown)
        }
        return parsed.date
    }

    /// Date components for a reminder due date. Bare dates produce date-only components
    /// (all-day reminder); timestamps keep their local hour and minute.
    static func dueDateComponents(from string: String, calendar: Calendar = .current) -> DateComponents? {
        guard let parsed = parse(string, calendar: calendar) else { return nil }
        if parsed.isDateOnly {
            return calendar.dateComponents([.year, .month, .day], from: parsed.date)
        }
        return calendar.dateComponents([.year, .month, .day, .hour, .minute], from: parsed.date)
    }

    /// Clear actionable error message for invalid date arguments.
    static func invalidDateError(field: String? = nil) -> NSError {
        let message: String = if let field, !field.isEmpty {
            String(
                localized: "Invalid \(field) format. Use YYYY-MM-DD (e.g. 2026-12-15), YYYY-MM-DD HH:mm (e.g. 2026-12-15 14:30), or ISO 8601.",
            )
        } else {
            String(
                localized: "Invalid date format. Use YYYY-MM-DD (e.g. 2026-12-15), YYYY-MM-DD HH:mm (e.g. 2026-12-15 14:30), or ISO 8601.",
            )
        }
        return ModelToolError.invalidArguments(message)
    }

    /// User-friendly local display string for approval cards.
    static func formatDisplayDate(
        _ date: Date,
        isDateOnly: Bool,
        locale: Locale = .current,
        timeZone: TimeZone = .current,
    ) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = timeZone
        formatter.dateStyle = .medium
        formatter.timeStyle = isDateOnly ? .none : .short
        return formatter.string(from: date)
    }

    // MARK: - Helpers

    private static func matches(_ text: String, pattern: String) -> Bool {
        text.range(of: pattern, options: .regularExpression) != nil
    }

    private static func parseLocal(_ text: String, format: String, calendar: Calendar) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.isLenient = false
        formatter.dateFormat = format
        return formatter.date(from: text)
    }

    private static func parseISO8601WithTimeZone(_ trimmed: String) -> Date? {
        // Normalize a space separator before time when a timezone suffix is present,
        // and tolerate omitted seconds (e.g. "2026-12-15T14:30Z" or "2026-12-15T14:30+08:00").
        var candidate = trimmed
        if matches(candidate, pattern: #"^\d{4}-\d{2}-\d{2} \d{2}:\d{2}"#) {
            let idx = candidate.index(candidate.startIndex, offsetBy: 10)
            candidate.replaceSubrange(idx ... idx, with: "T")
        }
        if matches(candidate, pattern: #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}(?:[Zz]|[+-]\d{2}:?\d{2})$"#) {
            let idx = candidate.index(candidate.startIndex, offsetBy: 16)
            candidate.insert(contentsOf: ":00", at: idx)
        }

        // Reject invalid calendar dates like 2026-02-30 before ISO8601DateFormatter wraps them.
        guard hasValidCalendarDatePrefix(candidate) else { return nil }

        let isoFractional = ISO8601DateFormatter()
        isoFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = isoFractional.date(from: candidate) {
            return date
        }

        let isoStandard = ISO8601DateFormatter()
        isoStandard.formatOptions = [.withInternetDateTime]
        return isoStandard.date(from: candidate)
    }

    private static func hasValidCalendarDatePrefix(_ candidate: String) -> Bool {
        guard candidate.count >= 10 else { return false }
        let prefix = String(candidate.prefix(10))
        guard matches(prefix, pattern: #"^\d{4}-\d{2}-\d{2}$"#) else { return false }
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        return parseLocal(prefix, format: "yyyy-MM-dd", calendar: utc) != nil
    }
}
