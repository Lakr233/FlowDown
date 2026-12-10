@testable import ChatClientKit
import CoreLocation
@testable import FlowDown
import Foundation
import Testing

struct WebAndLocationToolsTests {
    // MARK: - 10-Tool Registry & Unified Harness Contract

    @Test
    func `registry exposes exact built-in tools with strict false, minimal required, full argumentOrder, and labels`() {
        let tools = ModelToolsManager.shared.tools
        #if targetEnvironment(macCatalyst)
            #expect(tools.count == 9)
        #else
            #expect(tools.count == 10)
        #endif

        #expect(ModelToolsManager.shared.calendarTools.count == 4)
        #expect(ModelToolsManager.shared.reminderTools.count == 4)

        let expectedRequired: [String: [String]] = [
            "query_calendar_events": [],
            "add_calendar_event": ["title", "start_date"],
            "update_calendar_event": ["event_id"],
            "delete_calendar_event": ["event_id"],
            "query_reminders": [],
            "add_reminder": ["title"],
            "update_reminder": ["reminder_id"],
            "delete_reminder": ["reminder_id"],
            "scrape_web_page": ["url"],
            "get_current_location": [],
        ]

        let names = Set(tools.map(\.functionName))
        #expect(!names.contains("complete_reminder"))
        #expect(!names.contains("list_calendars"))
        #expect(!names.contains("list_reminder_lists"))

        for tool in tools {
            guard case let .function(name, _, parameters, strict) = tool.definition,
                  case let .object(properties)? = parameters?["properties"],
                  case let .array(requiredValues)? = parameters?["required"]
            else {
                Issue.record("Malformed schema for \(tool.functionName)")
                continue
            }

            #expect(strict == false, "Expected strict: false for \(name)")

            let required = requiredValues.compactMap { value -> String? in
                if case let .string(key) = value { return key }
                return nil
            }
            #expect(required == expectedRequired[name], "Unexpected required list for \(name)")

            // Every built-in tool explicitly declares argumentOrder covering every property.
            #expect(Set(tool.argumentOrder) == Set(properties.keys), "argumentOrder mismatch for \(name)")
            #expect(tool.argumentOrder.count == properties.count, "argumentOrder duplicate/missing for \(name)")

            // No clear_* flags anywhere.
            for key in properties.keys {
                #expect(!key.hasPrefix("clear_"), "Unexpected clear_* flag \(key) on \(name)")
                #expect(ToolArgumentLabel.known(key) != nil, "Missing ToolArgumentLabel.known for \(name).\(key)")
            }
        }
    }

    // MARK: - ModelToolArguments typed helpers

    @Test
    func `ModelToolArguments distinguishes omitted, null, empty string, ints, and booleans`() {
        let args = ModelToolArguments(json: #"{"empty":"","nullVal":null,"num":42,"flag":true,"str":"hi"}"#)

        #expect(args.hasKey("empty"))
        #expect(args.optionalString("empty") == "")
        #expect(args.nonEmptyString("empty") == nil)

        #expect(!args.hasKey("nullVal"))
        #expect(!args.hasKey("missing"))
        #expect(args.optionalString("nullVal") == nil)

        #expect(args.optionalInt("num") == 42)
        #expect(args.optionalBool("num") == nil)

        #expect(args.optionalBool("flag") == true)
        #expect(args.optionalInt("flag") == nil)

        #expect(args.optionalString("str") == "hi")
    }

    // MARK: - MTWebScraperTool pagination

    @Test
    func `web scraper parse defaults offset 0 and max_length 24000 and clamps bounds`() throws {
        let defaults = try MTWebScraperTool.parse(ModelToolArguments(object: ["url": "https://example.com"]))
        #expect(defaults.offset == 0)
        #expect(defaults.maxLength == 24000)

        let lowClamp = try MTWebScraperTool.parse(ModelToolArguments(object: [
            "url": "https://example.com",
            "max_length": 100,
        ]))
        #expect(lowClamp.maxLength == 1000)

        let highClamp = try MTWebScraperTool.parse(ModelToolArguments(object: [
            "url": "https://example.com",
            "max_length": 999_999,
        ]))
        #expect(highClamp.maxLength == 32768)

        #expect(throws: NSError.self) {
            try MTWebScraperTool.parse(ModelToolArguments(object: [
                "url": "https://example.com",
                "offset": -1,
            ]))
        }
        #expect(throws: NSError.self) {
            try MTWebScraperTool.parse(ModelToolArguments(object: [
                "url": "ftp://example.com",
            ]))
        }
    }

    @Test
    func `web scraper sliceContent returns exact chunk and continuation hint`() {
        let text = String(repeating: "a", count: 1500) + String(repeating: "b", count: 1500)

        let full = MTWebScraperTool.sliceContent(text, offset: 0, maxLength: 24000)
        #expect(full.text == text)
        #expect(!full.isTruncated)
        #expect(full.nextOffset == nil)
        #expect(full.footer == nil)

        let page1 = MTWebScraperTool.sliceContent(text, offset: 0, maxLength: 1000)
        #expect(page1.text.count == 1000)
        #expect(page1.startOffset == 0)
        #expect(page1.endOffset == 1000)
        #expect(page1.totalLength == 3000)
        #expect(page1.isTruncated)
        #expect(page1.nextOffset == 1000)
        #expect(page1.footer == "Showing characters 0-1000 of 3000. Call scrape_web_page again with offset=1000 to continue.")

        let page3 = MTWebScraperTool.sliceContent(text, offset: 2000, maxLength: 1000)
        #expect(page3.text.count == 1000)
        #expect(page3.startOffset == 2000)
        #expect(page3.endOffset == 3000)
        #expect(page3.nextOffset == nil)
        #expect(page3.footer?.contains("2000-3000") == true)

        let pastEnd = MTWebScraperTool.sliceContent(text, offset: 5000, maxLength: 1000)
        #expect(pastEnd.text.isEmpty)
        #expect(pastEnd.nextOffset == nil)
        #expect(pastEnd.footer?.contains("3000") == true)
    }

    // MARK: - MTLocationTool freshness check

    @Test
    func `location isFreshEnough validates horizontalAccuracy and age thresholds`() {
        let now = Date(timeIntervalSince1970: 1_765_000_000)

        func makeLocation(accuracy: CLLocationAccuracy, ageSeconds: TimeInterval) -> CLLocation {
            CLLocation(
                coordinate: CLLocationCoordinate2D(latitude: 37.3346, longitude: -122.0090),
                altitude: 0,
                horizontalAccuracy: accuracy,
                verticalAccuracy: 10,
                timestamp: now.addingTimeInterval(-ageSeconds),
            )
        }

        // Fresh and accurate
        #expect(MTLocationTool.isFreshEnough(makeLocation(accuracy: 10, ageSeconds: 5), now: now))
        // Exact boundary: 500m and 60s
        #expect(MTLocationTool.isFreshEnough(makeLocation(accuracy: 500, ageSeconds: 60), now: now))
        // Stale (> 60s)
        #expect(!MTLocationTool.isFreshEnough(makeLocation(accuracy: 10, ageSeconds: 61), now: now))
        // Too inaccurate (> 500m)
        #expect(!MTLocationTool.isFreshEnough(makeLocation(accuracy: 501, ageSeconds: 5), now: now))
        // Invalid horizontalAccuracy (< 0)
        #expect(!MTLocationTool.isFreshEnough(makeLocation(accuracy: -1, ageSeconds: 0), now: now))
    }
}
