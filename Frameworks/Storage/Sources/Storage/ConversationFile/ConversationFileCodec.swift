import Foundation

/// ISO 8601 UTC timestamps with milliseconds (`2026-12-15T08:04:27.123Z`), computed without calendars or formatters so
/// every device writes the same text for the same millisecond.
public enum ConversationTimestamp {
    /// Whether `seconds` can be a date or a duration. `Int64` traps on their milliseconds when they do not fit, and what comes
    /// from a damaged file can be any number.
    static func isPossible(_ seconds: Double) -> Bool { seconds.isFinite && abs(seconds) < limit }
    private static let limit = 1e15

    /// One that is not possible counts as the limit: a date in JSON was not looked at before.
    public static func milliseconds(of date: Date) -> Int64 {
        Int64((max(-limit, min(limit, date.timeIntervalSince1970)) * 1000).rounded())
    }

    public static func string(milliseconds ms: Int64) -> String {
        let parts = components(milliseconds: ms)
        return pad(parts.year, 4) + "-" + pad(parts.month, 2) + "-" + pad(parts.day, 2) + "T" + pad(parts.hour, 2) + ":"
            + pad(parts.minute, 2) + ":" + pad(parts.second, 2) + "." + pad(parts.millisecond, 3) + "Z"
    }

    public static func string(_ date: Date) -> String { string(milliseconds: milliseconds(of: date)) }

    /// Parses `YYYY-MM-DDTHH:MM:SS[.fff…]Z` (what `Date.prototype.toISOString` and this writer produce).
    public static func milliseconds(of text: String) -> Int64? {
        let bytes = Array(text.utf8)
        guard bytes.count >= 20, bytes.last == 0x5A else { return nil }
        func number(_ start: Int, _ length: Int) -> Int64? {
            guard start + length <= bytes.count else { return nil }
            var value: Int64 = 0
            for byte in bytes[start ..< start + length] {
                guard (0x30 ... 0x39).contains(byte) else { return nil }
                value = value * 10 + Int64(byte - 0x30)
            }
            return value
        }
        guard bytes[4] == 0x2D, bytes[7] == 0x2D, bytes[10] == 0x54, bytes[13] == 0x3A, bytes[16] == 0x3A,
              let year = number(0, 4), let month = number(5, 2), let day = number(8, 2),
              let hour = number(11, 2), let minute = number(14, 2), let second = number(17, 2),
              (1 ... 12).contains(month), (1 ... 31).contains(day), hour < 24, minute < 60, second < 61
        else { return nil }
        var millisecond: Int64 = 0
        if bytes.count > 20 {
            guard bytes[19] == 0x2E else { return nil }
            let fraction = bytes[20 ..< bytes.count - 1]
            guard !fraction.isEmpty, fraction.allSatisfy({ (0x30 ... 0x39).contains($0) }) else { return nil }
            let digits = Array(fraction.prefix(3)) + Array(repeating: UInt8(0x30), count: max(0, 3 - fraction.count))
            millisecond = digits.reduce(0) { $0 * 10 + Int64($1 - 0x30) }
        } else if bytes.count != 20 {
            return nil
        }
        let days = daysFromCivil(year: year, month: month, day: day)
        return ((days * 24 + hour) * 60 + minute) * 60_000 + second * 1000 + millisecond
    }

    struct Components { var year, month, day, hour, minute, second, millisecond: Int64 }

    static func components(milliseconds ms: Int64) -> Components {
        let dayMs: Int64 = 86_400_000
        var days = ms / dayMs
        var rest = ms % dayMs
        if rest < 0 {
            rest += dayMs
            days -= 1
        }
        let civil = civilFromDays(days)
        return Components(
            year: civil.year, month: civil.month, day: civil.day,
            hour: rest / 3_600_000, minute: rest / 60000 % 60, second: rest / 1000 % 60, millisecond: rest % 1000,
        )
    }

    /// Howard Hinnant's days-from-civil and civil-from-days (proleptic Gregorian, 1970-01-01 = day 0).
    static func daysFromCivil(year: Int64, month: Int64, day: Int64) -> Int64 {
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let doy = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }

    static func civilFromDays(_ z: Int64) -> (year: Int64, month: Int64, day: Int64) {
        let shifted = z + 719_468
        let era = (shifted >= 0 ? shifted : shifted - 146_096) / 146_097
        let doe = shifted - era * 146_097
        let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let day = doy - (153 * mp + 2) / 5 + 1
        let month = mp < 10 ? mp + 3 : mp - 9
        return (yoe + era * 400 + (month <= 2 ? 1 : 0), month, day)
    }

    static func pad(_ value: Int64, _ width: Int) -> String {
        let text = String(value)
        return text.count >= width ? text : String(repeating: "0", count: width - text.count) + text
    }

    /// Just after `ms`. A damaged file, or one made to do harm, can say the largest number there is.
    public static func after(_ ms: Int64) -> Int64 { ms == .max ? .max : ms + 1 }

    /// Time for a new entry: never earlier than its parent (`max(now, parent + 1 ms)`).
    public static func nextMilliseconds(now: Date = .now, parentTimestamp: String?) -> Int64 {
        let current = milliseconds(of: now)
        guard let parent = parentTimestamp.flatMap(milliseconds(of:)) else { return current }
        return max(current, parent + 1)
    }
}

/// One line of a conversation file: the bytes as read (without the newline) and the JSON they hold.
public struct ConversationLine: Hashable, Sendable {
    public let raw: Data
    public let json: ConversationJSON

    public init(raw: Data, json: ConversationJSON) {
        self.raw = raw
        self.json = json
    }

    /// Canonical bytes for a new line (no newline).
    public init(encoding value: some Encodable) throws {
        let json = try ConversationJSONCoding.encode(value)
        self.init(raw: json.canonicalData(), json: json)
    }

    public init(json: ConversationJSON) { self.init(raw: json.canonicalData(), json: json) }

    public var id: String? { json["id"]?.stringValue }
    public var type: String? { json["type"]?.stringValue }
    public var parentId: String? { json["parentId"]?.stringValue }
    public var timestamp: String? { json["timestamp"]?.stringValue }
    public var timestampMilliseconds: Int64? { timestamp.flatMap(ConversationTimestamp.milliseconds(of:)) }
    public var entryFD: [String: ConversationJSON] { json["fd"]?.objectValue ?? [:] }
    public var rev: Int64? { entryFD["rev"]?.int64Value }
    public var pts: Int64? { entryFD["pts"]?.int64Value }
    public var erasedBy: String? { entryFD["erasedBy"]?.stringValue }
    /// Erased by a user deletion or a migrated removed row; not the merge closure of `fd.versionOf`.
    public var isErasedDirectly: Bool { isErased && erasedBy == nil }
    /// A compaction never counts as erased, whatever its `fd` says (see `ConversationErasure`).
    public var isErased: Bool { entryFD["erased"]?.boolValue == true && type != ConversationFileFormat.EntryType.compaction }
    public var versionOf: String? { json["message"]?["fd"]?["versionOf"]?.stringValue }

    public func entry() throws -> ConversationEntry { try ConversationEntry(json: json) }
}

/// A parsed `conversation.jsonl`: pi's reading rules (split on `\n`, skip blank and malformed lines) with each line's
/// original bytes kept, so lines are never re-encoded.
public struct ConversationFileContents: Sendable {
    public var header: ConversationLine?
    public var lines: [ConversationLine]
    /// 1-based line numbers that were not valid JSON objects, or entries without a string id.
    public var skippedLineNumbers: [Int]

    public init(header: ConversationLine?, lines: [ConversationLine], skippedLineNumbers: [Int] = []) {
        self.header = header
        self.lines = lines
        self.skippedLineNumbers = skippedLineNumbers
    }

    public var sessionId: String? { header?.id }

    public static func parse(_ data: Data) -> ConversationFileContents {
        var header: ConversationLine?
        var lines: [ConversationLine] = []
        var skipped: [Int] = []
        var sawFirstEntry = false
        var lineNumber = 0
        data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            var start = 0
            func handle(_ end: Int) {
                lineNumber += 1
                var lineEnd = end
                if lineEnd > start, bytes[lineEnd - 1] == 0x0D { lineEnd -= 1 }
                let slice = UnsafeBufferPointer(rebasing: bytes[start ..< lineEnd])
                guard slice.contains(where: { $0 != 0x20 && $0 != 0x09 && $0 != 0x0D && $0 != 0x0A }) else { return }
                let lineData = Data(slice)
                guard let json = try? ConversationJSON.parse(lineData), json.objectValue != nil else {
                    skipped.append(lineNumber)
                    return
                }
                let line = ConversationLine(raw: lineData, json: json)
                if !sawFirstEntry {
                    sawFirstEntry = true
                    if line.type == ConversationFileFormat.EntryType.session, line.id != nil {
                        header = line
                        return
                    }
                }
                guard line.type != ConversationFileFormat.EntryType.session, line.id != nil else {
                    skipped.append(lineNumber)
                    return
                }
                lines.append(line)
            }
            for index in 0 ..< bytes.count where bytes[index] == 0x0A {
                handle(index)
                start = index + 1
            }
            if start < bytes.count { handle(bytes.count) }
        }
        return ConversationFileContents(header: header, lines: lines, skippedLineNumbers: skipped)
    }

    /// Reads the file at `url` in parts of whole lines, as `parse` reads it at once, for a process with little memory. Only the first
    /// line of a file can be its header.
    public static func readParts(ofFileAt url: URL, size: Int = 1 << 18, _ body: (ConversationFileContents) throws -> Void) throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var rest = Data(), isStart = true, isAtEnd = false
        while !isAtEnd {
            try autoreleasepool {
                let read = try handle.read(upToCount: size) ?? Data()
                isAtEnd = read.isEmpty
                let end = isAtEnd ? nil : read.lastIndex(of: 0x0A)
                guard isAtEnd || end != nil else { return rest.append(read) }
                var part = parse(rest + read[..<(end.map { $0 + 1 } ?? read.endIndex)])
                rest = end.map { Data(read[($0 + 1)...]) } ?? Data()
                if !isStart { part.header = nil }
                if part.header != nil || !part.lines.isEmpty { isStart = false }
                try body(part)
            }
        }
    }

    /// The file bytes: header, then every line, each followed by `\n`.
    public func serialized() -> Data {
        var data = Data()
        data.reserveCapacity(lines.reduce(header?.raw.count ?? 0) { $0 + $1.raw.count + 1 } + 1)
        if let header {
            data.append(header.raw)
            data.append(0x0A)
        }
        for line in lines {
            data.append(line.raw)
            data.append(0x0A)
        }
        return data
    }

    /// Decoded entries in file order; lines whose base fields do not decode are left out.
    public func entries() -> [ConversationEntry] { lines.compactMap { try? $0.entry() } }

    public func headerValue() -> PISessionHeader? {
        header.flatMap { try? ConversationJSONCoding.decode(PISessionHeader.self, from: $0.json) }
    }
}

public enum ConversationFileWriter {
    /// A compaction that breaks a format rule is never written (`ConversationTree.compactionProblem`): checked against
    /// the path the entry hangs on.
    static func validate(_ entry: ConversationEntry, in file: Data) throws {
        guard case let .compaction(compaction) = entry.body else { return }
        let tree = ConversationTree(data: file)
        if let problem = ConversationTree.compactionProblem(compaction, before: tree.path(to: entry.parentId)[...]) { throw problem }
    }

    /// Appends one entry to a file's bytes. A file that does not end with a newline gets one first, as pi repairs a
    /// trailing partial line. Throws for a compaction that breaks a format rule.
    public static func appending(_ entry: ConversationEntry, to file: Data) throws -> Data {
        try validate(entry, in: file)
        var data = file
        if let last = data.last, last != 0x0A { data.append(0x0A) }
        data.append(try ConversationLine(encoding: entry).raw)
        data.append(0x0A)
        return data
    }

    public static func append(_ entry: ConversationEntry, toFileAt url: URL) throws {
        if case .compaction = entry.body { try validate(entry, in: Data(contentsOf: url)) }
        try append(ConversationLine(encoding: entry), toFileAt: url)
    }

    /// `write` puts the bytes there; tests let it fail.
    static func append(
        _ line: ConversationLine, toFileAt url: URL, write: (FileHandle, Data) throws -> Void = { try $0.write(contentsOf: $1) },
    ) throws {
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        let end = try handle.seekToEnd()
        var bytes = Data()
        if end > 0 {
            try handle.seek(toOffset: end - 1)
            if handle.readData(ofLength: 1) != Data([0x0A]) { bytes.append(0x0A) }
            try handle.seek(toOffset: end)
        }
        bytes.append(line.raw)
        bytes.append(0x0A)
        do { try write(handle, bytes) } catch {
            // The next record would go on the line this one broke off in.
            try? handle.truncate(atOffset: end)
            throw error
        }
    }

    /// A new file holding only its header.
    public static func newFile(header: PISessionHeader) throws -> Data {
        var data = try ConversationLine(encoding: header).raw
        data.append(0x0A)
        return data
    }
}
