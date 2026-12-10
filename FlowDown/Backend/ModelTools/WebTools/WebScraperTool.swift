//
//  WebScraperTool.swift
//  FlowDown
//
//  Created on 2/28/25.
//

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

    var interfaceName: String {
        String(localized: "Web Reader")
    }

    var argumentOrder: [String] {
        ["url", "offset", "max_length"]
    }

    var definition: ChatRequestBody.Tool {
        .function(
            name: "scrape_web_page",
            description: """
            Fetch a web page and return its text content, for reading articles or extracting data.
            Long pages can be paginated using offset and max_length.
            """,
            parameters: [
                "type": "object",
                "properties": [
                    "url": [
                        "type": "string",
                        "description": "Page URL, HTTP or HTTPS.",
                    ],
                    "offset": [
                        "type": "integer",
                        "description": "Character offset to start reading from (default: 0, must be >= 0).",
                    ],
                    "max_length": [
                        "type": "integer",
                        "description": "Maximum characters to return (default: 24000, range: 1000 to 32768).",
                    ],
                ],
                "required": ["url"],
                "additionalProperties": false,
            ],
            strict: false,
        )
    }

    static var controlObject: ConfigurableObject {
        .init(
            icon: "globe",
            title: "Web Reader",
            explain: "Allows LLM to fetch and read content from web pages.",
            key: "wiki.qaq.ModelTools.WebScraperTool.enabled",
            defaultValue: true,
            annotation: .toggle,
        )
    }

    func execute(_ arguments: ModelToolArguments, context _: ModelToolContext) async throws -> ModelToolOutput {
        let request = try Self.parse(arguments)

        guard let doc = await scrape(url: request.url) else {
            throw ModelToolError.failure(String(localized: "Failed to fetch the web content."))
        }

        let slice = Self.sliceContent(
            doc.textDocument,
            offset: request.offset,
            maxLength: request.maxLength,
        )

        var output = String(localized: """
        Web Content from: \(request.url.absoluteString)
        Title: \(doc.title)

        \(slice.text)
        """)
        if let footer = slice.footer, !footer.isEmpty {
            output += "\n\n" + footer
        }
        return ModelToolOutput(text: output)
    }

    static func parse(_ arguments: ModelToolArguments) throws -> Request {
        guard let urlString = arguments.nonEmptyString("url"),
              let url = URL(string: urlString),
              let scheme = url.scheme,
              ["http", "https"].contains(scheme.lowercased()),
              url.host != nil
        else {
            throw ModelToolError.invalidArguments(String(localized: "Invalid URL provided"))
        }

        let offset: Int
        if arguments.hasKey("offset") {
            guard let parsed = arguments.optionalInt("offset"), parsed >= 0 else {
                throw ModelToolError.invalidArguments(String(localized: "offset must be an integer 0 or greater."))
            }
            offset = parsed
        } else {
            offset = 0
        }

        let maxLength: Int
        if arguments.hasKey("max_length") {
            guard let parsed = arguments.optionalInt("max_length") else {
                throw ModelToolError.invalidArguments(String(localized: "max_length must be an integer."))
            }
            maxLength = min(max(parsed, minMaxLength), maxMaxLength)
        } else {
            maxLength = defaultMaxLength
        }

        return Request(url: url, offset: offset, maxLength: maxLength)
    }

    static func sliceContent(_ text: String, offset: Int, maxLength: Int) -> ContentSlice {
        let safeOffset = max(0, offset)
        let clampedMax = min(max(maxLength, minMaxLength), maxMaxLength)
        let totalLength = text.count

        if totalLength == 0 {
            return ContentSlice(
                text: "",
                startOffset: 0,
                endOffset: 0,
                totalLength: 0,
                isTruncated: false,
                nextOffset: nil,
                footer: nil,
            )
        }

        if safeOffset >= totalLength {
            return ContentSlice(
                text: "",
                startOffset: totalLength,
                endOffset: totalLength,
                totalLength: totalLength,
                isTruncated: false,
                nextOffset: nil,
                footer: "Offset \(safeOffset) is past the end of the page (\(totalLength) characters total).",
            )
        }

        let startIndex = text.index(text.startIndex, offsetBy: safeOffset)
        let endOffset = min(safeOffset + clampedMax, totalLength)
        let endIndex = text.index(startIndex, offsetBy: endOffset - safeOffset)
        let chunk = String(text[startIndex ..< endIndex])

        let hasMore = endOffset < totalLength
        let isTruncated = hasMore || safeOffset > 0
        let nextOffset = hasMore ? endOffset : nil

        let footer: String? = if hasMore {
            "Showing characters \(safeOffset)-\(endOffset) of \(totalLength). Call scrape_web_page again with offset=\(endOffset) to continue."
        } else if safeOffset > 0 {
            "Showing characters \(safeOffset)-\(endOffset) of \(totalLength) (end of page)."
        } else {
            nil
        }

        return ContentSlice(
            text: chunk,
            startOffset: safeOffset,
            endOffset: endOffset,
            totalLength: totalLength,
            isTruncated: isTruncated,
            nextOffset: nextOffset,
            footer: footer,
        )
    }

    @MainActor
    private func scrape(url: URL) async -> Scrubber.Document? {
        await withCheckedContinuation { continuation in
            Scrubber.document(for: url) { continuation.resume(returning: $0) }
        }
    }
}
