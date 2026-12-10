@testable import ChatClientKit
@testable import FlowDown
import Foundation
@testable import Storage
import Testing

@Suite(.serialized)
struct OnlineReminderToolsE2ETests {
    static let responseFormats = OnlineE2ETestSupport.responseFormats

    private func invokeTool(format: CloudModel.ResponseFormat, tool: ChatRequestBody.Tool, name: String, prompt: String, maxTokens: Int = 256) async throws -> [String: Any] {
        try #require(OnlineE2ETestSupport.isEnabled(for: format))
        let body = ChatRequestBody(messages: [.user(content: .text(prompt))], maxCompletionTokens: maxTokens, temperature: 0, tools: [tool])
        let response = try await OnlineE2ETestSupport.collect(try OnlineE2ETestSupport.makeClient(for: format), body: body)
        let call = try #require(response.tools.first, "Expected a tool call from the model.")
        #expect(call.name == name)
        return OnlineE2ETestSupport.parsedArgs(call.args)
    }

    @Test(.enabled(if: OnlineE2ETestSupport.isEnabled), arguments: OnlineReminderToolsE2ETests.responseFormats)
    func `add_reminder schema yields a well-formed tool call`(responseFormat: CloudModel.ResponseFormat) async throws {
        let prompt = #"Use the add_reminder tool exactly once to schedule a reminder titled "Buy oat milk" with notes "2 liters from the corner store", due_date "2026-05-12 09:00", and priority "medium". Omit list_name so it uses the default list. Then stop."#
        let args = try await invokeTool(format: responseFormat, tool: MTAddReminderTool().definition, name: "add_reminder", prompt: prompt)
        let title = try #require(args["title"] as? String, "title field missing or not a string")
        #expect(title.localizedCaseInsensitiveContains("oat milk"))
        #expect(args["notes"] as? String != nil && args["due_date"] as? String != nil && args["priority"] as? String == "medium")
    }

    @Test(.enabled(if: OnlineE2ETestSupport.isEnabled), arguments: OnlineReminderToolsE2ETests.responseFormats)
    func `query_reminders schema yields a well-formed tool call`(responseFormat: CloudModel.ResponseFormat) async throws {
        let prompt = #"Use the query_reminders tool exactly once to list every incomplete reminder in the user's "Inbox" list. Omit unused date filters. Then stop."#
        let args = try await invokeTool(format: responseFormat, tool: MTQueryReminderTool().definition, name: "query_reminders", prompt: prompt)
        if let status = args["status"] as? String { #expect(["incomplete", "completed", "all"].contains(status)) }
        #expect((args["list_name"] as? String)?.localizedCaseInsensitiveContains("Inbox") == true)
    }

    @Test(.enabled(if: OnlineE2ETestSupport.isEnabled), arguments: OnlineReminderToolsE2ETests.responseFormats)
    func `update_reminder schema round-trips partial clear and completion request`(responseFormat: CloudModel.ResponseFormat) async throws {
        let prompt = """
        You must use the update_reminder tool exactly once now.
        Update reminder_id "test-reminder-id-1234": clear notes (set notes to ""), clear priority (set priority to "none"), and mark completed as true. Omit all unchanged fields. Then stop.
        """
        let args = try await invokeTool(format: responseFormat, tool: MTUpdateReminderTool().definition, name: "update_reminder", prompt: prompt)
        let reminderId = try #require(args["reminder_id"] as? String)
        #expect(reminderId.contains("1234"))
        #expect(args["notes"] as? String == "" && args["priority"] as? String == "none" && args["completed"] as? Bool == true)
    }

    @Test(.enabled(if: OnlineE2ETestSupport.isEnabled), arguments: OnlineReminderToolsE2ETests.responseFormats)
    func `delete_reminder schema yields a well-formed tool call`(responseFormat: CloudModel.ResponseFormat) async throws {
        let prompt = #"The user already ran query_reminders. Use the delete_reminder tool exactly once to delete the reminder whose id is "test-reminder-id-DELETE". Then stop."#
        let args = try await invokeTool(format: responseFormat, tool: MTDeleteReminderTool().definition, name: "delete_reminder", prompt: prompt, maxTokens: 128)
        let id = try #require(args["reminder_id"] as? String)
        #expect(id.contains("DELETE"))
    }
}
