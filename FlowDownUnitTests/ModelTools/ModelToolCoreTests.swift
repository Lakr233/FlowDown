@testable import ChatClientKit
import Combine
import CoreLocation
import EventKit
@testable import FlowDown
import Foundation
import Testing

struct ModelToolDateParserTests {
    @Test(arguments: [
        ("America/Los_Angeles", "2026-12-15", "2026-12-15T08:00:00Z"),
        ("Asia/Shanghai", "  2026-12-15  ", "2026-12-14T16:00:00Z"),
    ])
    func `bare date parses in calendar time zone with isDateOnly true`(row: (tz: String, input: String, expected: String)) throws {
        let parsed = try #require(ModelToolDateParser.parse(row.input, calendar: MTTest.calendar(row.tz)))
        #expect(parsed.isDateOnly && parsed.date == MTTest.instant(row.expected))
    }

    @Test
    func `local date-time ISO 8601 DST boundaries dueDateComponents and invalid dates`() throws {
        let expected = MTTest.instant("2026-12-15T06:30:00Z")
        for input in ["2026-12-15 14:30", "2026-12-15 14:30:00", "2026-12-15T14:30", "2026-12-15T14:30:00"] {
            let parsed = try #require(ModelToolDateParser.parse(input, calendar: MTTest.shanghai))
            #expect(!parsed.isDateOnly && parsed.date == expected)
        }
        #expect(try #require(ModelToolDateParser.parse("2026-12-15 14:30:45", calendar: MTTest.shanghai)).date == MTTest.instant("2026-12-15T06:30:45Z"))

        for input in ["2026-12-15T06:30:00Z", "2026-12-15T14:30:00+08:00", "2026-12-15T01:30:00-05:00", "2026-12-15T14:30+08:00"] {
            let parsed = try #require(ModelToolDateParser.parse(input))
            #expect(!parsed.isDateOnly && parsed.date == expected)
        }
        #expect(abs((try #require(ModelToolDateParser.parse("2026-12-15T06:30:00.500Z"))).date.timeIntervalSince(expected) - 0.5) < 0.001)

        let start = try #require(ModelToolDateParser.localDayStart(from: "2026-11-01", calendar: MTTest.la))
        let end = try #require(ModelToolDateParser.localDayInclusiveEnd(from: "2026-11-01", calendar: MTTest.la))
        #expect(start == MTTest.instant("2026-11-01T07:00:00Z") && end < MTTest.instant("2026-11-02T08:00:00Z") && abs(end.timeIntervalSince(start) - 25 * 3600) < 1)

        let exact = MTTest.instant("2026-11-01T18:15:00Z")
        #expect(ModelToolDateParser.localDayStart(from: "2026-11-01T18:15:00Z", calendar: MTTest.la) == exact)
        #expect(ModelToolDateParser.localDayInclusiveEnd(from: "2026-11-01T18:15:00Z", calendar: MTTest.la) == exact)

        let bare = try #require(ModelToolDateParser.dueDateComponents(from: "2026-12-15", calendar: MTTest.ny))
        #expect(bare.year == 2026 && bare.month == 12 && bare.day == 15 && bare.hour == nil && bare.minute == nil)
        let timed = try #require(ModelToolDateParser.dueDateComponents(from: "2026-12-15 09:45", calendar: MTTest.ny))
        #expect(timed.year == 2026 && timed.month == 12 && timed.day == 15 && timed.hour == 9 && timed.minute == 45)

        for bad in ["", "   ", "2026-02-30", "2026-13-01", "2026-12-15 25:00", "next tuesday", "15/12/2026", "2026-02-30T10:00:00Z"] {
            #expect(ModelToolDateParser.parse(bad, calendar: MTTest.la) == nil)
        }
        let desc = ModelToolDateParser.invalidDateError(field: "start_date").localizedDescription
        #expect(desc.contains("start_date") && desc.contains("2026-12-15") && desc.contains("2026-12-15 14:30"))
    }
}

private final class StubTool: ModelTool, @unchecked Sendable {
    let name: String
    let parameters: [String: AnyCodingValue]
    let access: ModelToolAccess
    init(name: String = "stub_tool", parameters: [String: AnyCodingValue] = ["type": "object", "properties": ["query": ["type": "string"]], "required": ["query"], "additionalProperties": false], access: ModelToolAccess = .general) {
        self.name = name
        self.parameters = parameters
        self.access = access
    }
    var definition: ChatRequestBody.Tool { .function(name: name, description: "Stub", parameters: parameters, strict: true) }
    var interfaceName: String { name }
    var interfaceIcon: String { "hammer" }
    func execute(_ arguments: ModelToolArguments, context _: ModelToolContext) async throws -> ModelToolOutput { .init(text: arguments.json) }
}

@Suite(.serialized, .globalAppState)
struct ModelToolExecutionTests {
    @Test
    func `toolSet injects strips preserves reason and resolves offered tools`() throws {
        let toolSet = ModelToolSet(tools: [StubTool()])
        guard case let .function(_, _, parameters, strict) = try #require(toolSet.definitions?.first),
              case let .object(properties)? = parameters?["properties"],
              case let .array(required)? = parameters?["required"]
        else {
            Issue.record("expected an object schema")
            return
        }
        #expect(strict == true && properties[ModelToolReason.key] != nil && properties["query"] != nil && required == [.string("query"), .string(ModelToolReason.key)])

        let stripped = try #require(toolSet.resolve(ToolRequest(name: "stub_tool", args: #"{"query":"weather","reason":"  Check the forecast  "}"#)))
        #expect(stripped.reason == "Check the forecast" && stripped.arguments.string("reason") == nil && stripped.arguments.string("query") == "weather")

        let ownReason = StubTool(parameters: ["type": "object", "properties": ["reason": ["type": "string"]], "required": ["reason"], "additionalProperties": false])
        let kept = try #require(ModelToolSet(tools: [ownReason]).resolve(ToolRequest(name: "stub_tool", args: #"{"reason":"cleanup"}"#)))
        #expect(kept.reason == nil && kept.arguments.string("reason") == "cleanup")

        let caseSet = ModelToolSet(tools: [StubTool(name: "Lookup"), StubTool(name: "lookup")])
        #expect(caseSet.resolve(ToolRequest(name: "lookup", args: "{}"))?.tool.functionName == "lookup")
        #expect(caseSet.resolve(ToolRequest(name: "LOOKUP", args: "{}")) != nil && caseSet.resolve(ToolRequest(name: "missing", args: "{}")) == nil && ModelToolSet.empty.definitions == nil)

        let passthrough = ModelToolReason.split("not json")
        #expect(passthrough.arguments == "not json" && passthrough.reason == nil)
    }

    @Test
    func `built-in tools strip optional nulls in ModelToolSet resolve and parse strict-mode null payloads cleanly`() async throws {
        let allTools = ModelToolsManager.shared.tools
        let toolSet = ModelToolSet(tools: allTools.map { $0 as any ModelTool })

        // query_calendar_events: every optional parameter arrives as null under strict schemas.
        let queryCalRaw = #"{"reason":"Check schedule","start_date":null,"end_date":null,"calendar_name":null,"query":null,"include_all_day":null}"#
        let queryCalCall = try #require(toolSet.resolve(ToolRequest(name: "query_calendar_events", args: queryCalRaw)))
        #expect(queryCalCall.reason == "Check schedule" && queryCalCall.arguments.object?.isEmpty == true)
        let parsedQueryCal = try MTQueryCalendarTool.parse(queryCalCall.arguments)
        #expect(parsedQueryCal.calendarName == nil && parsedQueryCal.query == nil && parsedQueryCal.includeAllDay == true)
        #expect(await MTQueryCalendarTool().approvalSummary(for: queryCalCall.arguments) != nil)
        // Direct raw ModelToolArguments with NSNulls also parses cleanly without relying on resolve stripping.
        #expect(try MTQueryCalendarTool.parse(ModelToolArguments(json: queryCalRaw)).includeAllDay == true)

        // add_calendar_event
        let addCalRaw = #"{"reason":"Add meeting","title":"Standup","start_date":"2026-12-28","end_date":null,"all_day":null,"calendar_name":null,"location":null,"notes":null,"url":null,"alert_minutes":null}"#
        let addCalCall = try #require(toolSet.resolve(ToolRequest(name: "add_calendar_event", args: addCalRaw)))
        #expect(Set(addCalCall.arguments.object?.keys.map { $0 } ?? []) == ["title", "start_date"])
        let parsedAddCal = try MTAddCalendarTool.parse(addCalCall.arguments)
        #expect(parsedAddCal.title == "Standup" && parsedAddCal.allDay == true && parsedAddCal.alertMinutes == nil)
        #expect(try MTAddCalendarTool.parse(ModelToolArguments(json: addCalRaw)).title == "Standup")
        #expect(await MTAddCalendarTool().approvalSummary(for: addCalCall.arguments)?.contains("null") == false)

        // update_calendar_event (with optional enum `span: null`)
        let updateCalRaw = #"{"reason":"Rename","event_id":"ev-1","title":"New Title","start_date":null,"end_date":null,"all_day":null,"calendar_name":null,"location":null,"notes":null,"url":null,"alert_minutes":null,"span":null}"#
        let updateCalCall = try #require(toolSet.resolve(ToolRequest(name: "update_calendar_event", args: updateCalRaw)))
        #expect(Set(updateCalCall.arguments.object?.keys.map { $0 } ?? []) == ["event_id", "title"])
        let parsedUpdateCal = try MTUpdateCalendarTool.parse(updateCalCall.arguments)
        #expect(parsedUpdateCal.eventId == "ev-1" && parsedUpdateCal.changes.title == "New Title" && parsedUpdateCal.changes.span == .thisEvent)
        #expect(try MTUpdateCalendarTool.parse(ModelToolArguments(json: updateCalRaw)) == parsedUpdateCal)

        // delete_calendar_event (with optional enum `span: null`)
        let deleteCalRaw = #"{"reason":"Remove","event_id":"ev-1","span":null}"#
        let deleteCalCall = try #require(toolSet.resolve(ToolRequest(name: "delete_calendar_event", args: deleteCalRaw)))
        #expect(Set(deleteCalCall.arguments.object?.keys.map { $0 } ?? []) == ["event_id"])
        #expect(try MTDeleteCalendarTool.parse(deleteCalCall.arguments) == MTDeleteCalendarTool.Request(eventId: "ev-1", span: .thisEvent))
        #expect(try MTDeleteCalendarTool.parse(ModelToolArguments(json: deleteCalRaw)).span == .thisEvent)

        // add_reminder (with optional enum `priority: null`)
        let addRemRaw = #"{"reason":"Remember milk","title":"Buy milk","notes":null,"due_date":null,"alert_date":null,"priority":null,"list_name":null}"#
        let addRemCall = try #require(toolSet.resolve(ToolRequest(name: "add_reminder", args: addRemRaw)))
        #expect(Set(addRemCall.arguments.object?.keys.map { $0 } ?? []) == ["title"])
        let parsedAddRem = try MTAddReminderTool.parse(addRemCall.arguments)
        #expect(parsedAddRem.title == "Buy milk" && parsedAddRem.priority == 0 && parsedAddRem.notes == nil)
        #expect(try MTAddReminderTool.parse(ModelToolArguments(json: addRemRaw)) == parsedAddRem)
        #expect(await MTAddReminderTool().approvalSummary(for: addRemCall.arguments)?.contains("null") == false)

        // update_reminder (with optional enum `priority: null`, optional bool `completed: null`)
        let updateRemRaw = #"{"reason":"Check off","reminder_id":"rem-1","title":null,"notes":null,"due_date":null,"alert_date":null,"priority":null,"list_name":null,"completed":true}"#
        let updateRemCall = try #require(toolSet.resolve(ToolRequest(name: "update_reminder", args: updateRemRaw)))
        #expect(Set(updateRemCall.arguments.object?.keys.map { $0 } ?? []) == ["reminder_id", "completed"])
        let parsedUpdateRem = try MTUpdateReminderTool.parse(updateRemCall.arguments)
        #expect(parsedUpdateRem.reminderId == "rem-1" && parsedUpdateRem.changes.completed == true && parsedUpdateRem.changes.priority == .unchanged)
        #expect(try MTUpdateReminderTool.parse(ModelToolArguments(json: updateRemRaw)) == parsedUpdateRem)

        // query_reminders (with optional enum `status: null` and all optional dates null)
        let queryRemRaw = #"{"reason":"List tasks","status":null,"list_name":null,"query":null,"due_start_date":null,"due_end_date":null,"alert_start_date":null,"alert_end_date":null,"completed_start_date":null,"completed_end_date":null}"#
        let queryRemCall = try #require(toolSet.resolve(ToolRequest(name: "query_reminders", args: queryRemRaw)))
        #expect(queryRemCall.arguments.object?.isEmpty == true)
        #expect(ToolArgumentLabel.rows(of: queryRemCall.arguments.json, order: queryRemCall.argumentOrder, title: queryRemCall.tool.interfaceName).isEmpty)

        // scrape_web_page
        let webRaw = #"{"reason":"Read docs","url":"https://example.com","offset":null,"max_length":null}"#
        let webCall = try #require(toolSet.resolve(ToolRequest(name: "scrape_web_page", args: webRaw)))
        #expect(Set(webCall.arguments.object?.keys.map { $0 } ?? []) == ["url"])
        let parsedWeb = try MTWebScraperTool.parse(webCall.arguments)
        #expect(parsedWeb.url.absoluteString == "https://example.com" && parsedWeb.offset == 0 && parsedWeb.maxLength == MTWebScraperTool.defaultMaxLength)
        #expect(try MTWebScraperTool.parse(ModelToolArguments(json: webRaw)) == parsedWeb)

        // flowdown_script
        let scriptRaw = #"{"reason":"Count chats","script":"return 42;","timeout":null}"#
        let scriptCall = try #require(toolSet.resolve(ToolRequest(name: "flowdown_script", args: scriptRaw)))
        #expect(Set(scriptCall.arguments.object?.keys.map { $0 } ?? []) == ["script"])
        let parsedScript = try MTFlowDownScriptTool.parse(scriptCall.arguments)
        #expect(parsedScript.script == "return 42;" && parsedScript.timeout == MTFlowDownScriptTool.defaultTimeout)
        #expect(try MTFlowDownScriptTool.parse(ModelToolArguments(json: scriptRaw)) == parsedScript)
        #expect(await MTFlowDownScriptTool().approvalSummary(for: scriptCall.arguments)?.contains("null") == false)
    }

    @Test
    func `built-in registry schemas have object root strict false and injected reason`() throws {
        let tools = ModelToolsManager.shared.tools
        let offeredSet = ModelToolSet(tools: tools.map { $0 as any ModelTool })

        for tool in tools {
            guard case let .function(_, _, rawParameters, rawStrict) = tool.definition else {
                Issue.record("Expected function definition for \(tool.functionName)")
                continue
            }
            #expect(rawParameters?["type"] == .string("object") && rawStrict == false)

            let offered = try #require(offeredSet.definition(named: tool.functionName))
            guard case let .function(_, _, offeredParameters, offeredStrict) = offered,
                  case let .object(properties)? = offeredParameters?["properties"],
                  case let .array(required)? = offeredParameters?["required"]
            else {
                Issue.record("Expected offered object schema for \(tool.functionName)")
                continue
            }
            #expect(offeredParameters?["type"] == .string("object") && offeredStrict == false)
            #expect(properties[ModelToolReason.key] != nil && required.contains(.string(ModelToolReason.key)))
        }

        let customReasonTool = StubTool(parameters: [
            "type": "object",
            "properties": ["reason": ["type": "string", "description": "Custom reason"]],
            "required": ["reason"],
            "additionalProperties": false,
        ])
        let customOffered = try #require(ModelToolSet(tools: [customReasonTool]).definition(named: customReasonTool.functionName))
        guard case let .function(_, _, customParameters, _) = customOffered,
              case let .object(customProperties)? = customParameters?["properties"],
              case let .object(reasonSchema)? = customProperties[ModelToolReason.key],
              case let .array(customRequired)? = customParameters?["required"]
        else {
            Issue.record("Expected preserved custom reason schema")
            return
        }
        #expect(reasonSchema["description"] == .string("Custom reason") && customRequired == [.string(ModelToolReason.key)])
    }

    @Test
    func `authorization checks access level built-in defaults legacy migration and approval gate`() async throws {
        let saved = ModelToolAuthorization.requiresConfirmation
        defer { ModelToolAuthorization.requiresConfirmation = saved }

        ModelToolAuthorization.requiresConfirmation = true
        #expect(!ModelToolAuthorization.needsApproval(StubTool(access: .general)) && ModelToolAuthorization.needsApproval(StubTool(access: .privateData)) && ModelToolAuthorization.needsApproval(StubTool(access: .external)))
        #expect(ModelToolAuthorization.needsApproval(StubTool(access: .code)) && ModelToolAuthorization.needsApproval(MTFlowDownScriptTool()))
        ModelToolAuthorization.requiresConfirmation = false
        #expect(!ModelToolAuthorization.needsApproval(StubTool(access: .privateData)) && !ModelToolAuthorization.needsApproval(StubTool(access: .external)))
        #expect(!ModelToolAuthorization.needsApproval(StubTool(access: .code)) && !ModelToolAuthorization.needsApproval(MTFlowDownScriptTool()))
        #expect(MTWebScraperTool().access == .general && MTAddCalendarTool().access == .privateData && MTQueryReminderTool().access == .privateData)

        let suiteName = "ModelToolExecutionTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        ModelToolAuthorization.requiresConfirmation = true
        defaults.set(true, forKey: ModelToolAuthorization.legacySkipConfirmationKey)
        ModelToolAuthorization.migrateLegacySetting(defaults)
        #expect(!ModelToolAuthorization.requiresConfirmation && defaults.object(forKey: ModelToolAuthorization.legacySkipConfirmationKey) == nil)

        #expect(await runGate { gate, req, _ in gate.resolve(req.id, with: .approve) } == .approve)
        #expect(await runGate { _, _, task in task.cancel() } == .deny)
        #expect(await runGate { gate, req, _ in
            gate.resolve(UUID(), with: .approve)
            gate.resolve(req.id, with: .deny)
        } == .deny)
    }

    private func runGate(_ action: (ModelToolApprovalGate, ModelToolApprovalRequest, Task<ModelToolApprovalDecision, Never>) -> Void) async -> ModelToolApprovalDecision {
        let gate = ModelToolApprovalGate()
        let request = ModelToolApprovalRequest(id: UUID(), toolName: "Stub", icon: "hammer", source: nil, reason: "Testing", summary: nil, arguments: "{}")
        let waiting = Task { await gate.request(request) }
        for _ in 0 ..< 200 {
            if await MainActor.run(body: { gate.pendingRequest.value }) == request {
                action(gate, request, waiting)
                return await waiting.value
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("the request never became pending")
        waiting.cancel()
        return await waiting.value
    }
}

struct ModelToolsScopeTests {
    @Test
    func `attachment data parser and web tool argument repair`() throws {
        let base64 = Data("FlowDown".utf8).base64EncodedString()
        for (input, expected) in [(base64, "FlowDown"), ("data:text/plain;base64,\(base64)", "FlowDown"), ("data:text/plain,hello world!", "hello world!"), ("not-base64", "not-base64")] {
            #expect(String(data: try #require(AttachmentDataParser.decodeData(from: input)), encoding: .utf8) == expected)
        }
        #expect(AttachmentDataParser.decodeData(from: "data:") == nil)
        let repaired = ToolCallArgumentRepair.normalize(request: ToolRequest(id: "tool", name: "scrape_web_page", args: ""), using: [MTWebScraperTool().definition])
        #expect(repaired.args == #"{"url":""}"#)
    }
}

struct WebAndLocationToolsTests {
    @Test
    func `registry contract ModelToolArguments and web scraper pagination`() throws {
        let tools = ModelToolsManager.shared.tools
        #if targetEnvironment(macCatalyst)
            #expect(tools.count == 10)
        #else
            #expect(tools.count == 11)
        #endif
        #expect(ModelToolsManager.shared.calendarTools.count == 4 && ModelToolsManager.shared.reminderTools.count == 4)

        let expectedRequired: [String: [String]] = [
            "query_calendar_events": [], "add_calendar_event": ["title", "start_date"], "update_calendar_event": ["event_id"], "delete_calendar_event": ["event_id"],
            "query_reminders": [], "add_reminder": ["title"], "update_reminder": ["reminder_id"], "delete_reminder": ["reminder_id"], "scrape_web_page": ["url"], "get_current_location": [],
            "flowdown_script": ["script"],
        ]
        let names = Set(tools.map { $0.functionName })
        #expect(!names.contains("complete_reminder") && !names.contains("list_calendars") && !names.contains("list_reminder_lists"))
        // Listing, searching and reading conversations are part of flowdown_script, which replaced use_script.
        #expect(names.isDisjoint(with: ["list_conversations", "search_conversations", "read_conversation", "use_script"]))

        for tool in tools {
            guard case let .function(name, _, parameters, strict) = tool.definition,
                  case let .object(properties)? = parameters?["properties"],
                  case let .array(requiredValues)? = parameters?["required"]
            else {
                Issue.record("Malformed schema for \(tool.functionName)")
                continue
            }
            let required: [String] = requiredValues.compactMap {
                if case let .string(key) = $0 { return key }
                return nil
            }
            #expect(parameters?["type"] == .string("object") && strict == false && required == expectedRequired[name] && Set(tool.argumentOrder) == Set(properties.keys) && tool.argumentOrder.count == properties.count)
            for key in properties.keys { #expect(!key.hasPrefix("clear_") && ToolArgumentLabel.known(key) != nil) }
        }

        let args = ModelToolArguments(json: #"{"empty":"","nullVal":null,"num":42,"flag":true,"str":"hi"}"#)
        #expect(args.hasKey("empty") && args.optionalString("empty") == "" && args.nonEmptyString("empty") == nil)
        #expect(!args.hasKey("nullVal") && !args.hasKey("missing") && args.optionalString("nullVal") == nil)
        #expect(args.optionalInt("num") == 42 && args.optionalBool("num") == nil && args.optionalBool("flag") == true && args.optionalInt("flag") == nil && args.optionalString("str") == "hi")

        let defaults = try MTWebScraperTool.parse(ModelToolArguments(object: ["url": "https://example.com"]))
        #expect(defaults.offset == 0 && defaults.maxLength == 24000)
        #expect(try MTWebScraperTool.parse(ModelToolArguments(object: ["url": "https://example.com", "max_length": 100])).maxLength == 1000)
        #expect(try MTWebScraperTool.parse(ModelToolArguments(object: ["url": "https://example.com", "max_length": 999_999])).maxLength == 32768)
        #expect(throws: NSError.self) { try MTWebScraperTool.parse(ModelToolArguments(object: ["url": "https://example.com", "offset": -1])) }
        #expect(throws: NSError.self) { try MTWebScraperTool.parse(ModelToolArguments(object: ["url": "ftp://example.com"])) }

        let text = String(repeating: "a", count: 1500) + String(repeating: "b", count: 1500)
        let full = MTWebScraperTool.sliceContent(text, offset: 0, maxLength: 24000)
        #expect(full.text == text && !full.isTruncated && full.nextOffset == nil && full.footer == nil)

        let page1 = MTWebScraperTool.sliceContent(text, offset: 0, maxLength: 1000)
        #expect(page1.text.count == 1000 && page1.startOffset == 0 && page1.endOffset == 1000 && page1.totalLength == 3000 && page1.isTruncated && page1.nextOffset == 1000)
        #expect(page1.footer == "Showing characters 0-1000 of 3000. Call scrape_web_page again with offset=1000 to continue.")

        let page3 = MTWebScraperTool.sliceContent(text, offset: 2000, maxLength: 1000)
        #expect(page3.text.count == 1000 && page3.startOffset == 2000 && page3.endOffset == 3000 && page3.nextOffset == nil && page3.footer?.contains("2000-3000") == true)

        let pastEnd = MTWebScraperTool.sliceContent(text, offset: 5000, maxLength: 1000)
        #expect(pastEnd.text.isEmpty && pastEnd.nextOffset == nil && pastEnd.footer?.contains("3000") == true)
    }

    @Test(arguments: [(10.0, 5.0, true), (500.0, 60.0, true), (10.0, 61.0, false), (501.0, 5.0, false), (-1.0, 0.0, false)])
    func `location isFreshEnough validates accuracy and age thresholds`(row: (accuracy: CLLocationAccuracy, age: TimeInterval, expected: Bool)) {
        let now = Date(timeIntervalSince1970: 1_765_000_000)
        let loc = CLLocation(coordinate: .init(latitude: 37.3346, longitude: -122.0090), altitude: 0, horizontalAccuracy: row.accuracy, verticalAccuracy: 10, timestamp: now.addingTimeInterval(-row.age))
        #expect(MTLocationTool.isFreshEnough(loc, now: now) == row.expected)
    }
}
