//
//  Date.swift
//  FlowDown
//
//  Created by 秋星桥 on 8/19/26.
//

import Foundation

private let promptTimestampFormatter = DateFormatter().with {
    // Locale-independent so the year and timezone survive every localization,
    // minute precision keeps the prompt stable across a session.
    $0.locale = Locale(identifier: "en_US_POSIX")
    $0.dateFormat = "yyyy-MM-dd HH:mm EEEE 'GMT'xxx"
}

extension Date {
    /// Timestamp for model prompts, eg: `2026-08-19 12:35 Wednesday GMT+08:00`.
    var promptTimestamp: String {
        promptTimestampFormatter.string(from: self)
    }

    /// Minute-precision timestamp for per-message model context, eg:
    /// `2026-12-09 22:52 Wednesday (Asia/Shanghai, GMT+08:00)`.
    /// Frozen on each user message when sent so replaying history stays
    /// byte-identical across turns and tool rounds.
    func promptDateTime(in timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm EEEE"
        let dateTime = formatter.string(from: self)
        formatter.dateFormat = "'GMT'xxx"
        let offset = formatter.string(from: self)
        return "\(dateTime) (\(timeZone.identifier), \(offset))"
    }
}
