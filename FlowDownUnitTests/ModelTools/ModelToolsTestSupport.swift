import Foundation

enum MTTest {
    static let enUS = Locale(identifier: "en_US")
    static let shanghai = calendar("Asia/Shanghai")
    static let la = calendar("America/Los_Angeles")
    static let ny = calendar("America/New_York")

    static func calendar(_ identifier: String) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: identifier)!
        return calendar
    }

    static func instant(_ string: String) -> Date {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: string)!
    }
}
