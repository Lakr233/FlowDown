@testable import ChatClientKit
import Combine
@testable import FlowDown
import Foundation
import MCP
import Storage
import class Storage.Message
import Testing
import UIKit

@MainActor
private final class EditorHost {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
    let editor = RichEditorView()

    init() {
        let vc = UIViewController()
        window.rootViewController = vc
        window.isHidden = false
        vc.view.backgroundColor = .systemBackground
        vc.view.addSubview(editor)
        NSLayoutConstraint.activate([editor.leadingAnchor.constraint(equalTo: vc.view.leadingAnchor), editor.trailingAnchor.constraint(equalTo: vc.view.trailingAnchor), editor.bottomAnchor.constraint(equalTo: vc.view.bottomAnchor, constant: -34)])
        layout()
    }

    func layout() {
        for _ in 0 ..< 3 {
            window.setNeedsLayout()
            window.layoutIfNeeded()
            editor.setNeedsLayout()
            editor.layoutIfNeeded()
        }
    }
}

@Suite(.serialized)
struct ToolArgumentLabelTests {
    static let gatedTools: [any ModelTool] = [
        MTQueryCalendarTool(), MTAddCalendarTool(), MTUpdateCalendarTool(), MTDeleteCalendarTool(),
        MTQueryReminderTool(), MTAddReminderTool(), MTUpdateReminderTool(), MTDeleteReminderTool(), MTLocationTool(),
    ]

    @Test(arguments: [
        ("end_date", "End date"), ("include_all_day_events", "Include all day events"), ("startDate", "Start date"),
        ("repoName", "Repo name"), ("start-date", "Start date"), ("max-results", "Max results"), ("repoURL", "Repo URL"),
        ("URLString", "URL string"), ("MAX_RESULTS", "Max results"), ("__leading_trailing__", "Leading trailing"),
        ("question", "Question"), ("page2Size", "Page2 size"), ("", ""), ("__", "__"),
    ])
    func `a key reads as words with the first letter capitalised`(row: (key: String, label: String)) {
        #expect(ToolArgumentLabel.words(of: row.key) == row.label)
    }

    @Test(arguments: ["repoName", "question", "max-results", "user_id"])
    func `a key without a label falls back to words`(key: String) {
        #expect(ToolArgumentLabel.known(key) == nil && ToolArgumentLabel.text(for: key) == ToolArgumentLabel.words(of: key) && ToolArgumentLabel.text(for: key) != key)
    }

    @Test(arguments: [
        (#"{"start_date":"a","end_date":"b"}"#, ["start_date", "end_date"]),
        (#" { "z" : 1 , "a" : [1, {"q": "}"}], "m": {"x": [true]}, "k\"ey": "\\", "b": null } "#, ["z", "a", "m", #"k"ey"#, "b"]),
        (#"{"\u0061b":false,"c":"x,y"}"#, ["ab", "c"]), (#"{"a":1,"a":2}"#, ["a"]),
        ("{}", []), ("", []), ("[1,2]", []), (#"{"a":1"#, []), (#"{"a" 1}"#, []), ("not json", []),
    ])
    func `the model's key order is read off the JSON it sent`(row: (json: String, keys: [String])) {
        #expect(ModelToolArgumentOrder.keys(in: row.json) == row.keys)
    }

    @Test
    func `built-in labels, localization, ordering, rows, booleans, and MCP resolution`() async throws {
        let zhPath = try #require(Bundle.main.path(forResource: "zh-Hans", ofType: "lproj"))
        let chinese = try #require(Bundle(path: zhPath))
        #expect(ToolArgumentLabel.text(for: "start_date") == String(localized: "Start Date") && ToolArgumentLabel.text(for: "end_date") == String(localized: "End Date"))
        for (key, expected) in [("start_date", "开始日期"), ("end_date", "结束日期"), ("include_all_day", "包括全天事件"), ("include_all_day_events", "包括全天事件"), ("repoName", "Repo name")] {
            #expect(ToolArgumentLabel.text(for: key, bundle: chinese) == expected)
        }

        for tool in Self.gatedTools {
            #expect(tool.access == .privateData)
            guard case let .function(name, _, parameters, _) = tool.definition, case let .object(properties)? = parameters?["properties"] else {
                Issue.record("\(tool.functionName) declares no properties")
                continue
            }
            for key in properties.keys { #expect(ToolArgumentLabel.known(key) != nil, "\(name): \(key)") }
        }

        #expect(ModelToolArgumentOrder.order(schema: ["start_date", "end_date"], arguments: #"{"x":1,"end_date":2,"start_date":3,"b":4}"#) == ["start_date", "end_date", "x", "b"])
        #expect(ModelToolArgumentOrder.order(schema: [], arguments: #"{"zeta":1,"alpha":2}"#) == ["zeta", "alpha"] && ModelToolArgumentOrder.order(schema: ["a"], arguments: "oops") == ["a"])
        #expect(MTQueryCalendarTool().argumentOrder == ["start_date", "end_date", "calendar_name", "query", "include_all_day"])
        #expect(MTAddReminderTool().argumentOrder == ["title", "notes", "due_date", "alert_date", "priority", "list_name"])
        #expect(MTUpdateReminderTool().argumentOrder == ["reminder_id", "title", "notes", "due_date", "alert_date", "priority", "list_name", "completed"])
        for tool in Self.gatedTools + [MTWebScraperTool()] {
            guard case let .function(name, _, parameters, _) = tool.definition, case let .object(properties)? = parameters?["properties"] else { continue }
            #expect(Set(tool.argumentOrder) == Set(properties.keys) && tool.argumentOrder.count == properties.count, "\(name)")
        }

        try await FlowDownTestContext.shared.ensureBootstrappedEnvironment()
        let schema: Value = .object(["type": .string("object"), "properties": .object(["query": .object(["type": .string("string")]), "limit": .object(["type": .string("integer")])]), "required": .array([.string("query")])])
        let mcpTool = MCPTool(toolInfo: MCPToolInfo(name: "search", inputSchema: schema, serverID: "order-server", serverName: "order.example.com"), mcpService: .shared)
        #expect(mcpTool.argumentOrder.isEmpty)
        #expect(try #require(ModelToolSet(tools: [mcpTool]).resolve(ToolRequest(name: "search", args: #"{"query":"swift","limit":null,"reason":"why"}"#))).argumentOrder == ["query", "limit", "reason"])

        let calCall = try #require(ModelToolSet(tools: [MTQueryCalendarTool()]).resolve(ToolRequest(name: "query_calendar_events", args: #"{"reason":"Check","include_all_day":true,"end_date":"2026-11-12","start_date":"2026-11-10"}"#)))
        #expect(calCall.argumentOrder == ["start_date", "end_date", "calendar_name", "query", "include_all_day", "reason"] && calCall.reason == "Check")

        let rows = ToolArgumentLabel.rows(of: #"{"b_extra":"2","a_extra":"1","end_date":"E","start_date":"S","empty":"","null_opt":null}"#, order: ["start_date", "end_date"], title: "Query Calendar")
        #expect(rows.map(\.label) == [String(localized: "Start Date"), String(localized: "End Date"), "A extra", "B extra"] && rows.map(\.value) == ["S", "E", "1", "2"])
        #expect(ToolArgumentLabel.rows(of: #"{"start_date":null,"end_date":null,"query":null}"#, order: MTQueryCalendarTool().argumentOrder, title: "Query Calendar").isEmpty)
        let traceDetail = ToolCallDetail(arguments: #"{"reason":"Check schedule","start_date":"2026-12-27","end_date":null,"calendar_name":null,"query":null,"include_all_day":null}"#, result: "Done", title: "Query Calendar")
        #expect(traceDetail.sections.map(\.key) == ["reason", "start_date", nil] && traceDetail.sections.allSatisfy { $0.value != "null" })
        #expect(ToolArgumentLabel.rows(of: "", order: [], title: "T").isEmpty && ToolArgumentLabel.rows(of: "{}", order: [], title: "T").isEmpty)
        #expect(ToolArgumentLabel.rows(of: "oops", order: [], title: "T") == [.init(label: nil, value: "oops")] && ToolArgumentLabel.rows(of: #"{"reason":"T","q":"x"}"#, order: [], title: "T").map(\.value) == ["x"])

        let boolRows = ToolArgumentLabel.rows(of: #"{"on":true,"off":false,"text":"true","one":1,"zero":0,"nested":{"flag":true},"list":[false]}"#, order: ["on", "off", "text", "one", "zero", "nested", "list"], title: "Tool")
        #expect(boolRows.map(\.value) == [String(localized: "Yes"), String(localized: "No"), "true", "1", "0", #"{"flag":true}"#, "[false]"])
        #expect(String(localized: "Yes") == "Yes" && String(localized: "No") == "No" && ToolArgumentLabel.value(true, bundle: chinese) == "是" && ToolArgumentLabel.value(false, bundle: chinese) == "否" && ToolArgumentLabel.value(1, bundle: chinese) == "1")
    }

    @MainActor @Test
    func `approval card formats labels, schema order, booleans, and empty arguments`() throws {
        let host = EditorHost()
        host.editor.showToolApproval(Self.request(arguments: #"{"end_date":"2026-11-12","filter":{"tag":"work"},"repoName":"FlowDown","start_date":"2026-11-10"}"#))
        host.layout()
        let texts = Self.labelTexts(in: host.editor.toolApproval)
        for expected in [String(localized: "Start Date"), String(localized: "End Date"), "Repo name", "Filter", "2026-11-10", "2026-11-12", #"{"tag":"work"}"#, "FlowDown"] { #expect(texts.contains(expected)) }
        for rawKey in ["start_date", "end_date", "repoName", "filter"] { #expect(!texts.contains(rawKey)) }

        var ordered = Self.request(arguments: #"{"end_date":"2026-11-12","include_all_day":true,"start_date":"2026-11-10"}"#)
        ordered.argumentOrder = MTQueryCalendarTool().argumentOrder
        host.editor.showToolApproval(ordered)
        host.layout()
        let orderedTexts = Self.labelTexts(in: host.editor.toolApproval)
        let start = try #require(orderedTexts.firstIndex(of: String(localized: "Start Date")))
        let end = try #require(orderedTexts.firstIndex(of: String(localized: "End Date")))
        let allDay = try #require(orderedTexts.firstIndex(of: String(localized: "Include All-Day Events")))
        #expect(start < end && end < allDay && orderedTexts[allDay + 1] == String(localized: "Yes") && !orderedTexts.contains("true"))

        host.editor.showToolApproval(Self.request(arguments: "{}"))
        host.layout()
        #expect(host.editor.toolApproval.isPresenting && Self.labelTexts(in: host.editor.toolApproval) == ["Query Calendar"])
    }

    private static func request(arguments: String) -> ModelToolApprovalRequest {
        ModelToolApprovalRequest(id: UUID(), toolName: "Query Calendar", icon: "calendar", source: nil, reason: nil, summary: nil, arguments: arguments)
    }

    @MainActor
    private static func labelTexts(in view: UIView) -> [String] {
        view.subviews.flatMap { subview -> [String] in
            if subview is UIButton { return [] }
            if let label = subview as? UILabel, !label.isHidden, let text = label.text { return [text] }
            return labelTexts(in: subview)
        }
    }
}

@Suite(.serialized)
@MainActor
struct ToolApprovalSectionTests {
    @Test
    func `approval card covers input, reports allow decision, and restores input when cleared`() {
        let req = ModelToolApprovalRequest(id: UUID(), toolName: "Add to Calendar", icon: "calendar", source: nil, reason: "Save the dentist appointment you mentioned", summary: "Event: Dentist\n\nStart: Nov 9, 2026 at 10:00 AM\nEnd: Nov 9, 2026 at 11:00 AM", arguments: "{}")
        let host = EditorHost()
        let inputHeight = host.editor.heightPublisher.value
        var decisions: [(UUID, ModelToolApprovalDecision)] = []
        host.editor.toolApproval.onDecision = { decisions.append(($0.id, $1)) }

        host.editor.showToolApproval(req)
        host.layout()
        #expect(host.editor.toolApproval.isPresenting && host.editor.inputEditor.alpha == 0 && host.editor.quickSettingBar.alpha == 0 && !host.editor.inputEditor.isUserInteractionEnabled)
        #expect(host.editor.toolApproval.frame.height > 0 && host.editor.heightPublisher.value == host.editor.toolApproval.frame.maxY + host.editor.spacing)

        host.editor.toolApproval.subviews.compactMap { $0 as? UIButton }.first { $0.title(for: .normal) == String(localized: "Allow") }?.sendActions(for: .touchUpInside)
        #expect(decisions.count == 1 && decisions.first?.0 == req.id && decisions.first?.1 == .approve)

        host.editor.showToolApproval(nil)
        host.layout()
        #expect(!host.editor.toolApproval.isPresenting && host.editor.inputEditor.alpha == 1 && host.editor.inputEditor.isUserInteractionEnabled && host.editor.heightPublisher.value == inputHeight)
    }
}

struct ToolsSelectionPolicyTests {
    @Test(arguments: [(true, false, true, true), (true, false, false, false), (false, false, true, false), (false, true, true, true)])
    func toolsEnabledAfterSelection_matrix(row: (turnedOn: Bool, enabled: Bool, supported: Bool, expected: Bool)) {
        #expect(ToolsSelectionPolicy.toolsEnabledAfterSelection(selectionTurnedOn: row.turnedOn, toolsEnabled: row.enabled, modelSupportsTools: row.supported) == row.expected)
    }

    @Test(arguments: [(false, true, true, false, false), (false, true, true, true, true), (true, false, false, true, true), (true, true, true, true, true), (false, false, true, true, false)])
    func shouldHintToolsChange_matrix(row: (before: Bool, after: Bool, changed: Bool, hasMessages: Bool, expected: Bool)) {
        #expect(ToolsSelectionPolicy.shouldHintToolsChange(toolsEnabledBefore: row.before, toolsEnabledAfter: row.after, selectionChanged: row.changed, conversationHasMessages: row.hasMessages) == row.expected)
    }

    @MainActor @Test
    func conversationHasMessages_andRichEditorToolsChangeHint() {
        func msg(_ role: Message.Role) -> Message {
            let m = Message(deviceId: "ToolsSelectionPolicyTests")
            m.update(\.role, to: role)
            return m
        }
        let system = msg(.system)
        #expect(!ToolsSelectionPolicy.conversationHasMessages([]) && !ToolsSelectionPolicy.conversationHasMessages([system, msg(.hint)]) && ToolsSelectionPolicy.conversationHasMessages([system, msg(.user)]))

        let editor = RichEditorView()
        editor.frame = CGRect(x: 0, y: 0, width: 390, height: 200)
        editor.layoutIfNeeded()
        let editorHeight = editor.heightPublisher.value
        let cardFrame = editor.shadowContainer.frame
        #expect(!editor.toolsChangeHint.isActive && !editor.toolsChangeHint.isUserInteractionEnabled)

        editor.showToolsChangeHint(ChatView.toolsChangedHintText)
        editor.layoutIfNeeded()
        #expect(editor.toolsChangeHint.isActive && editor.toolsChangeHint.label.text == ChatView.toolsChangedHintText && editor.heightPublisher.value == editorHeight && editor.shadowContainer.frame == cardFrame)
        #expect(editor.toolsChangeHint.frame.maxY == cardFrame.minY - ToolsChangeHintView.gapAboveInput && editor.toolsChangeHint.frame.midX == cardFrame.midX && editor.toolsChangeHint.frame.width <= cardFrame.width)
        #expect(editor.inputEditor.sendButton.isEnabled == !editor.visualInputHint.isActive)

        editor.resetValues()
        #expect(!editor.toolsChangeHint.isActive && editor.heightPublisher.value == editorHeight)
    }
}

@MainActor
struct ToolsMCPSectionTests {
    typealias ToolsController = SettingController.SettingContent.ToolsController

    @Test
    func toolsPage_itemsSwipesAndAddButton() throws {
        #expect(SettingController.EntryPage.tools.controller is ToolsController && ToolsController.mcpListItems(for: []) == [.addServer] && ToolsController.mcpListItems(for: ["b", "a"]) == [.server("b"), .server("a")])
        let controller = ToolsController()
        controller.loadViewIfNeeded()
        let item = controller.navigationItem.rightBarButtonItem
        #expect(item?.menu != nil && item?.accessibilityLabel == String(localized: "Add MCP Server"))

        let tableView = controller.mcpTableView
        controller.applyMCPServers([])
        let row0 = IndexPath(row: 0, section: 0)
        #expect(controller.mcpDataSource.snapshot().itemIdentifiers == [.addServer] && !controller.mcpDataSource.tableView(tableView, canEditRowAt: row0) && controller.tableView(tableView, trailingSwipeActionsConfigurationForRowAt: row0) == nil)

        controller.applyMCPServers(["first", "second"])
        let row1 = IndexPath(row: 1, section: 0)
        #expect(controller.mcpDataSource.snapshot().itemIdentifiers == [.server("first"), .server("second")] && controller.mcpDataSource.tableView(tableView, canEditRowAt: row1))
        let config = try #require(controller.tableView(tableView, trailingSwipeActionsConfigurationForRowAt: row1))
        #expect(!config.performsFirstActionWithFullSwipe && config.actions.count == 1 && config.actions.first?.style == .destructive && controller.tableView(tableView, leadingSwipeActionsConfigurationForRowAt: row1) == nil)
    }

    @Test
    func serverRowDescription_joinsTransportAndStatusOnSingleLine() {
        let formatted = ToolsController.MCPServerCell.formattedDescription(["HTTP", "Connected"])
        #expect(formatted == "HTTP, Connected")
        #expect(!formatted.contains("\n"))
    }
}
