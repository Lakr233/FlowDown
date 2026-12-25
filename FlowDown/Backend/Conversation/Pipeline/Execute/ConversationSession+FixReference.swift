import Foundation
import MarkdownParser

private let linkRegex = #/\[(\s*\^\d+\s*(?:,\s*\^?\d+\s*)*)\](?!\((?s:.*)\))\b/#
private let markerRegex = #/\[\^([^\[\]\n\r]{1,64})\](?!\()/#
private let prevent: [MarkdownNodeType] = [
    .blockquote, .codeBlock, .htmlBlock, .customBlock, .thematicBreak,
    .code, .html, .customInline, .emphasis, .strong, .link, .image, .strikethrough,
]

extension ConversationSession {
    static func resolveReferences(in input: String, with contentLink: [Int: String]) -> String {
        guard !input.isEmpty else { return input }
        var content = input
        var cachedMap = contentLink.isEmpty ? nil : MarkdownParser().parseBlockRange(content)

        if let linkMap = cachedMap {
            var didModify = false
            for match in content.matches(of: linkRegex).reversed() {
                let source = match.output.1.replacingOccurrences(of: "^", with: "").replacingOccurrences(of: " ", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
                let replacedLinks = source.components(separatedBy: ",").compactMap(Int.init).compactMap { n in contentLink[n].map { "[^\(n)](\($0))" } }
                guard !replacedLinks.isEmpty else { continue }
                let range = match.range
                if let type = linkMap.first(where: { $0.startIndex <= range.lowerBound && $0.endIndex >= range.upperBound })?.type, prevent.contains(type) {
                    Logger.model.debugFile("ignoring content inside block type: \(type)")
                    continue
                }
                let replacement = replacedLinks.joined(separator: " ")
                Logger.model.debugFile("replacing references: \(replacedLinks.count)")
                content.replaceSubrange(range, with: replacement)
                didModify = true
            }
            if didModify { cachedMap = nil }
        }

        let matches = content.matches(of: markerRegex)
        guard !matches.isEmpty else { return content }
        let map = cachedMap ?? MarkdownParser().parseBlockRange(content)
        let definedLabels = Set(matches.compactMap { match -> String? in
            guard content[match.range.upperBound...].first == ":", isBeginningOfLine(match.range.lowerBound, in: content) else { return nil }
            return normalize(label: String(match.output.1))
        })
        func encloses(_ spans: [Range<String.Index>], _ range: Range<String.Index>) -> Bool {
            spans.contains { $0.lowerBound <= range.lowerBound && $0.upperBound >= range.upperBound }
        }

        var codeSpanCache: [String.Index: [Range<String.Index>]] = [:]
        var mathSpans: [Range<String.Index>]?
        var removals: [Range<String.Index>] = []
        for match in matches {
            let range = match.range
            let label = String(match.output.1)
            guard !label.contains(where: \.isNewline), isCitationShaped(label: label) else { continue }
            if content[range.upperBound...].first == ":", isBeginningOfLine(range.lowerBound, in: content) { continue }

            let normalized = normalize(label: label)
            let parts = normalized.components(separatedBy: ",").map { normalize(label: $0) }
            if definedLabels.contains(normalized) || parts.contains(where: { definedLabels.contains($0) }) { continue }
            if parts.compactMap({ Int($0.replacingOccurrences(of: "^", with: "")) }).contains(where: { contentLink[$0] != nil }) { continue }

            let block = map.first { $0.startIndex <= range.lowerBound && $0.endIndex >= range.upperBound }
            if let block, prevent.contains(block.type) { continue }

            let scope = block.flatMap { $0.startIndex < $0.endIndex ? ($0.startIndex ..< $0.endIndex) : nil } ?? (content.startIndex ..< content.endIndex)
            let codeSpans = codeSpanCache[scope.lowerBound] ?? {
                let spans = codeSpanRanges(in: content[scope])
                codeSpanCache[scope.lowerBound] = spans
                return spans
            }()
            if encloses(codeSpans, range) { continue }

            let math = mathSpans ?? {
                let spans = mathRanges(in: content)
                mathSpans = spans
                return spans
            }()
            if encloses(math, range) { continue }

            var lowerBound = range.lowerBound
            if lowerBound > content.startIndex {
                let before = content.index(before: lowerBound)
                let closesClause = content[range.upperBound...].first.map { $0.isWhitespace || $0.isPunctuation } ?? true
                if content[before] == " ", closesClause { lowerBound = before }
            }
            Logger.model.debugFile("removing unresolved reference: \(label.count) characters")
            removals.append(lowerBound ..< range.upperBound)
        }
        guard !removals.isEmpty else { return content }

        var result = ""
        var cursor = content.startIndex
        for removal in removals {
            result += content[cursor ..< removal.lowerBound]
            cursor = removal.upperBound
        }
        return result + content[cursor...]
    }

    private static func normalize(label: String) -> String { label.trimmingCharacters(in: .whitespaces).lowercased() }

    private static func isCitationShaped(label: String) -> Bool {
        if label.last?.isNumber == true, label.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) { return true }
        return label.components(separatedBy: ",").enumerated().allSatisfy { offset, part in
            var digits = Substring(part.trimmingCharacters(in: .whitespaces))
            if offset > 0, digits.first == "^" { digits = digits.dropFirst() }
            return !digits.isEmpty && digits.allSatisfy { $0.isASCII && $0.isNumber }
        }
    }

    private static func isBeginningOfLine(_ index: String.Index, in content: String) -> Bool {
        let lineStart = content[..<index].lastIndex(where: \.isNewline).map { content.index(after: $0) } ?? content.startIndex
        let prefix = content[lineStart ..< index]
        return prefix.count <= 3 && prefix.allSatisfy { $0 == " " }
    }

    private static func mathRanges(in content: String) -> [Range<String.Index>] {
        var spans: [Range<String.Index>] = []
        let end = content.endIndex
        var index = content.startIndex
        while index < end {
            let ch = content[index]
            let next = content.index(after: index)
            guard ch == "\\" || ch == "$", next < end else {
                index = next
                continue
            }
            let after = content.index(after: next)
            let closingToken: String? = switch (ch, content[next]) {
            case ("\\", "("): "\\)"
            case ("\\", "["): "\\]"
            case ("$", "$"): "$$"
            default: nil
            }
            if let closingToken {
                if let closing = content.range(of: closingToken, options: .literal, range: after ..< end) {
                    spans.append(index ..< closing.upperBound)
                    index = closing.upperBound
                } else { index = after }
                continue
            }
            guard ch == "$", !content[next].isWhitespace else {
                index = ch == "\\" ? after : next
                continue
            }
            var closing: String.Index?
            var previous = content[next]
            var cursor = after
            while cursor < end, !content[cursor].isNewline {
                let current = content[cursor]
                if current == "$", !previous.isWhitespace, previous != "\\" {
                    let following = content.index(after: cursor)
                    if following == end || !content[following].isNumber {
                        closing = cursor
                        break
                    }
                }
                previous = current
                cursor = content.index(after: cursor)
            }
            if let closing {
                let upper = content.index(after: closing)
                spans.append(index ..< upper)
                index = upper
            } else { index = next }
        }
        return spans
    }

    private static func codeSpanRanges(in text: Substring) -> [Range<String.Index>] {
        var runs: [(range: Range<String.Index>, length: Int)] = []
        var index = text.startIndex
        while index < text.endIndex {
            guard text[index] == "`" else {
                index = text.index(after: index)
                continue
            }
            let start = index
            var length = 0
            while index < text.endIndex, text[index] == "`" {
                length += 1
                index = text.index(after: index)
            }
            runs.append((start ..< index, length))
        }
        var spans: [Range<String.Index>] = []
        var opening = 0
        while opening < runs.count {
            if let closing = runs[(opening + 1)...].firstIndex(where: { $0.length == runs[opening].length }) {
                spans.append(runs[opening].range.lowerBound ..< runs[closing].range.upperBound)
                opening = closing + 1
            } else { opening += 1 }
        }
        return spans
    }
}
