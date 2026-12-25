import Combine
import Foundation

extension NSObjectProtocol {
    @inlinable
    @discardableResult
    func with(_ block: (Self) throws -> Void) rethrows -> Self {
        try block(self)
        return self
    }
}

private let promptTimestampFormatter = DateFormatter().with {
    $0.locale = Locale(identifier: "en_US_POSIX")
    $0.dateFormat = "yyyy-MM-dd HH:mm EEEE 'GMT'xxx"
}

extension Date {
    var promptTimestamp: String { promptTimestampFormatter.string(from: self) }

    func promptDateTime(in timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm EEEE"
        let dateTime = formatter.string(from: self)
        formatter.dateFormat = "'GMT'xxx"
        return "\(dateTime) (\(timeZone.identifier), \(formatter.string(from: self)))"
    }
}

extension Sequence<String> {
    /// The details of a row on one line, with the comma of the app's language.
    func joinedWithLocalizedComma() -> String { joined(separator: String(localized: ", ")) }
}

extension NSNumber {
    var isBool: Bool { CFBooleanGetTypeID() == CFGetTypeID(self) }
    var isInteger: Bool { !isBool && floor(doubleValue) == doubleValue }
}

extension Publisher {
    func ensureMainThread() -> AnyPublisher<Output, Failure> {
        flatMap { value -> AnyPublisher<Output, Failure> in
            let just = Just(value).setFailureType(to: Failure.self)
            return (Thread.isMainThread ? just.eraseToAnyPublisher() : just.delay(for: .zero, scheduler: DispatchQueue.main).eraseToAnyPublisher())
        }
        .eraseToAnyPublisher()
    }
}
