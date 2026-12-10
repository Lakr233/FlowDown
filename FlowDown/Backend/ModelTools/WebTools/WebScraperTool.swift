import ChatClientKit
import ConfigurableKit
import Foundation
import ScrubberKit

final class MTWebScraperTool: ConfigurableModelTool, @unchecked Sendable {
    static let defaultMaxLength = 24000
    static let minMaxLength = 1000
    static let maxMaxLength = 32768

    struct Request: Equatable {
        let url: URL
        let offset: Int
        let maxLength: Int
    }

    struct ContentSlice: Equatable, Sendable {
        let text: String
        let startOffset: Int
        let endOffset: Int
        let totalLength: Int
        let isTruncated: Bool
        let nextOffset: Int?
        let footer: String?
    }

    var toolName: String { "scrape_web_page" }
    var toolDescription: String {
        "Fetch a web page and return its text content, for reading articles or extracting data.\nLong pages can be paginated using offset and max_length."
    }
    var parameters: [ModelToolParameter] {
        [
            .str("url", "Page URL, HTTP or HTTPS.", required: true),
            .int("offset", "Character offset to start reading from (default: 0, must be >= 0)."),
            .int("max_length", "Maximum characters to return (default: 24000, range: 1000 to 32768)."),
        ]
    }
    static var controlObject: ConfigurableObject {
        toggleObject("globe", "Web Reader", "Allows LLM to fetch and read content from web pages.", "wiki.qaq.ModelTools.WebScraperTool.enabled")
    }

    func execute(_ arguments: ModelToolArguments, context _: ModelToolContext) async throws -> ModelToolOutput {
        let request = try Self.parse(arguments)
        guard let doc = await scrape(url: request.url) else {
            throw ModelToolError.failure(String(localized: "Failed to fetch the web content."))
        }
        let slice = Self.sliceContent(doc.textDocument, offset: request.offset, maxLength: request.maxLength)
        var output = String(localized: """
        Web Content from: \(request.url.absoluteString)
        Title: \(doc.title)

        \(slice.text)
        """)
        if let footer = slice.footer, !footer.isEmpty { output += "\n\n" + footer }
        return ModelToolOutput(text: output)
    }

    static func parse(_ arguments: ModelToolArguments) throws -> Request {
        guard let urlString = arguments.nonEmptyString("url"), let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https", url.host != nil
        else { throw ModelToolError.invalidArguments(String(localized: "Invalid URL provided")) }
        let offset = try arguments.presentInt("offset", min: 0, error: String(localized: "offset must be an integer 0 or greater.")) ?? 0
        let maxLength = try arguments.presentInt("max_length", error: String(localized: "max_length must be an integer."))
            .map { min(max($0, minMaxLength), maxMaxLength) } ?? defaultMaxLength
        return Request(url: url, offset: offset, maxLength: maxLength)
    }

    static func sliceContent(_ text: String, offset: Int, maxLength: Int) -> ContentSlice {
        let safeOffset = max(0, offset)
        let clampedMax = min(max(maxLength, minMaxLength), maxMaxLength)
        let total = text.count
        if total == 0 {
            return ContentSlice(text: "", startOffset: 0, endOffset: 0, totalLength: 0, isTruncated: false, nextOffset: nil, footer: nil)
        }
        if safeOffset >= total {
            return ContentSlice(
                text: "", startOffset: total, endOffset: total, totalLength: total, isTruncated: false, nextOffset: nil,
                footer: "Offset \(safeOffset) is past the end of the page (\(total) characters total).",
            )
        }
        let startIdx = text.index(text.startIndex, offsetBy: safeOffset)
        let endOffset = min(safeOffset + clampedMax, total)
        let chunk = String(text[startIdx ..< text.index(startIdx, offsetBy: endOffset - safeOffset)])
        let hasMore = endOffset < total
        let footer: String? = hasMore
            ? "Showing characters \(safeOffset)-\(endOffset) of \(total). Call scrape_web_page again with offset=\(endOffset) to continue."
            : (safeOffset > 0 ? "Showing characters \(safeOffset)-\(endOffset) of \(total) (end of page)." : nil)
        return ContentSlice(
            text: chunk, startOffset: safeOffset, endOffset: endOffset, totalLength: total,
            isTruncated: hasMore || safeOffset > 0, nextOffset: hasMore ? endOffset : nil, footer: footer,
        )
    }

    @MainActor
    private func scrape(url: URL) async -> Scrubber.Document? {
        await withCheckedContinuation { continuation in Scrubber.document(for: url) { continuation.resume(returning: $0) } }
    }
}
