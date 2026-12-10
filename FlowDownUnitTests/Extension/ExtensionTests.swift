@testable import FlowDown
import Foundation
import MarkdownParser
import MCP
import Testing
import UIKit

struct DateBackDeployedComparisonTests {
    @Test
    func `MCP token expiry keeps greater-or-equal semantics`() {
        let expiry = Date(timeIntervalSinceReferenceDate: 1_000_000)
        let token = OAuthAccessToken(value: "token", tokenType: "Bearer", expiresAt: expiry, scopes: [], authorizationServer: nil, refreshToken: nil)
        #expect(token.isExpired(now: expiry, skewSeconds: 0) && token.isExpired(now: expiry.addingTimeInterval(1), skewSeconds: 0))
        #expect(!token.isExpired(now: expiry.addingTimeInterval(-1), skewSeconds: 0))
        #expect(token.isExpired(now: expiry.addingTimeInterval(-30), skewSeconds: 30) && !token.isExpired(now: expiry.addingTimeInterval(-31), skewSeconds: 30))
    }
}

struct MarkdownMathPlaceholderRepairTests {
    @Test(arguments: [
        "**Conclusion: for points outside a uniform thin spherical shell, gravity is equivalent to placing total shell mass \\\\(M_s\\\\) at the center.**",
        "_See **\\(a^2+b^2=c^2\\)** for the proof._",
    ])
    func `repair removes leaked math placeholders inside inline containers`(markdown: String) {
        let result = MarkdownParser().parse(markdown)
        let isPlaceholder: (MarkdownInlineNode) -> Bool = {
            guard case let .code(content) = $0 else { return false }
            return MarkdownParser.typeForReplacementText(content) == .math
        }
        let isMath: (MarkdownInlineNode) -> Bool = {
            guard case .math = $0 else { return false }
            return true
        }
        #expect(containsInline(in: result.document, matching: isPlaceholder) || containsInline(in: result.document, matching: isMath))
        let repaired = result.documentByRepairingInlineMathPlaceholders()
        #expect(!containsInline(in: repaired, matching: isPlaceholder) && containsInline(in: repaired, matching: isMath))
    }

    private func containsInline(in blocks: [MarkdownBlockNode], matching predicate: (MarkdownInlineNode) -> Bool) -> Bool {
        blocks.contains { block in
            switch block {
            case let .blockquote(children): containsInline(in: children, matching: predicate)
            case let .bulletedList(_, items): items.contains { containsInline(in: $0.children, matching: predicate) }
            case let .numberedList(_, _, items): items.contains { containsInline(in: $0.children, matching: predicate) }
            case let .taskList(_, items): items.contains { containsInline(in: $0.children, matching: predicate) }
            case let .paragraph(content), let .heading(_, content): containsInline(in: content, matching: predicate)
            case let .table(_, rows): rows.contains { $0.cells.contains { containsInline(in: $0.content, matching: predicate) } }
            case .codeBlock, .thematicBreak: false
            }
        }
    }

    private func containsInline(in nodes: [MarkdownInlineNode], matching predicate: (MarkdownInlineNode) -> Bool) -> Bool {
        nodes.contains { node in
            if predicate(node) { return true }
            switch node {
            case let .emphasis(c), let .strong(c), let .strikethrough(c), let .link(_, c), let .image(_, c):
                return containsInline(in: c, matching: predicate)
            default: return false
            }
        }
    }
}

struct NSAttributedStringSearchTests {
    private static let cases: [(text: String, term: String, expected: [(Int, Int)])] = [
        ("İstanbul trip", "trip", [(9, 4)]), ("İstanbul trip", "TRIP", [(9, 4)]),
        ("İstanbul trip notes", "trip", [(9, 4)]), ("Trip trip", "trip", [(0, 4), (5, 4)]),
    ]

    @Test(arguments: Self.cases)
    func highlightedString_highlightsExpectedRanges(sample: (text: String, term: String, expected: [(Int, Int)])) {
        let key = NSAttributedString.Key("test.highlight")
        let string = NSAttributedString.highlightedString(text: sample.text, searchTerm: sample.term, highlightAttributes: [key: true])
        var ranges: [NSRange] = []
        string.enumerateAttribute(key, in: NSRange(location: 0, length: string.length), options: []) { value, range, _ in
            if value != nil { ranges.append(range) }
        }
        #expect(ranges == sample.expected.map { NSRange(location: $0.0, length: $0.1) })
    }
}
