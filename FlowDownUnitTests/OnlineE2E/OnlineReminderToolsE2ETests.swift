@testable import ChatClientKit
@testable import FlowDown
import Foundation
@testable import Storage
import Testing

/// Live, network-touching coverage that proves each Reminders tool's JSON
/// schema is concrete enough that the backing model produces a syntactically
/// valid tool call against it.
///
/// The model only sees the tool definitions; we never let it execute against
/// real EventKit. Tool outputs are stubbed with placeholder strings.
@Suite(.serialized)
struct OnlineReminderToolsE2ETests {
    static let responseFormats = OnlineE2ETestSupport.responseFormats

    // MARK: Client factory

    private func makeClient(for responseFormat: CloudModel.ResponseFormat) throws -> any ChatService {
        switch responseFormat {
        case .chatCompletions:
            return try OnlineE2ETestSupport.makeCompletionsClient()
        case .responses:
            return try OnlineE2ETestSupport.makeResponsesClient()
        }
    }

    private func collect(
        _ client: any ChatService,
        body: ChatRequestBody,
    ) async throws -> ChatResponse {
        try await retryingTransientErrors {
            let stream = try await client.streamingChat(body: body)
            var chunks: [ChatResponseChunk] = []
            for try await chunk in stream {
                chunks.append(chunk)
            }
            return ChatResponse(chunks: chunks)
        }
    }

    private func retryingTransientErrors<T>(
        maxAttempts: Int = 3,
        operation: @escaping () async throws -> T,
    ) async throws -> T {
        precondition(maxAttempts > 0)
        var lastError: Error?
        for attempt in 1 ... maxAttempts {
            do {
                return try await operation()
            } catch {
                lastError = error
                guard attempt < maxAttempts, isTransientNetworkError(error) else { throw error }
                try await Task.sleep(for: .seconds(Double(attempt)))
            }
        }
        throw lastError ?? CancellationError()
    }

    private func isTransientNetworkError(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            return [
                NSURLErrorTimedOut,
                NSURLErrorNetworkConnectionLost,
                NSURLErrorCannotConnectToHost,
                NSURLErrorCannotFindHost,
                NSURLErrorDNSLookupFailed,
                NSURLErrorResourceUnavailable,
                NSURLErrorSecureConnectionFailed,
            ].contains(ns.code)
        }
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? Error {
            return isTransientNetworkError(underlying)
        }
        return false
    }

    private func parsedArgs(_ raw: String) -> [String: Any] {
        guard let data = raw.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }
        return object
    }

    // MARK: - add_reminder

    @Test(.enabled(if: OnlineE2ETestSupport.isEnabled), arguments: OnlineReminderToolsE2ETests.responseFormats)
    func `add_reminder schema yields a well-formed tool call`(
        responseFormat: CloudModel.ResponseFormat,
    ) async throws {
        try #require(OnlineE2ETestSupport.isEnabled(for: responseFormat))

        let client = try makeClient(for: responseFormat)
        let tool = MTAddReminderTool().definition
        let prompt = """
        Use the add_reminder tool exactly once to schedule a reminder titled "Buy oat milk" with notes "2 liters from the corner store", due_date "2026-05-12 09:00", and priority "medium". Omit list_name so it uses the default list. Then stop.
        """

        let response = try await collect(
            client,
            body: ChatRequestBody(
                messages: [.user(content: .text(prompt))],
                maxCompletionTokens: 256,
                temperature: 0,
                tools: [tool],
            ),
        )

        let call = try #require(response.tools.first, "Expected the model to issue a tool call.")
        #expect(call.name == "add_reminder")

        let args = parsedArgs(call.args)
        let title = try #require(args["title"] as? String, "title field missing or not a string")
        #expect(title.localizedCaseInsensitiveContains("oat milk"))
        #expect(args["notes"] as? String != nil)
        #expect(args["due_date"] as? String != nil)
        #expect(args["priority"] as? String == "medium")
    }

    // MARK: - query_reminders

    @Test(.enabled(if: OnlineE2ETestSupport.isEnabled), arguments: OnlineReminderToolsE2ETests.responseFormats)
    func `query_reminders schema yields a well-formed tool call`(
        responseFormat: CloudModel.ResponseFormat,
    ) async throws {
        try #require(OnlineE2ETestSupport.isEnabled(for: responseFormat))

        let client = try makeClient(for: responseFormat)
        let tool = MTQueryReminderTool().definition
        let prompt = """
        Use the query_reminders tool exactly once to list every incomplete reminder in the user's "Inbox" list. Omit unused date filters. Then stop.
        """

        let response = try await collect(
            client,
            body: ChatRequestBody(
                messages: [.user(content: .text(prompt))],
                maxCompletionTokens: 256,
                temperature: 0,
                tools: [tool],
            ),
        )

        let call = try #require(response.tools.first, "Expected the model to issue a tool call.")
        #expect(call.name == "query_reminders")

        let args = parsedArgs(call.args)
        if let status = args["status"] as? String {
            #expect(["incomplete", "completed", "all"].contains(status))
        }
        #expect((args["list_name"] as? String)?.localizedCaseInsensitiveContains("Inbox") == true)
    }

    // MARK: - update_reminder (partial updates & completion)

    @Test(.enabled(if: OnlineE2ETestSupport.isEnabled), arguments: OnlineReminderToolsE2ETests.responseFormats)
    func `update_reminder schema round-trips partial clear and completion request`(
        responseFormat: CloudModel.ResponseFormat,
    ) async throws {
        try #require(OnlineE2ETestSupport.isEnabled(for: responseFormat))

        let client = try makeClient(for: responseFormat)
        let tool = MTUpdateReminderTool().definition
        let prompt = """
        You must use the update_reminder tool exactly once now.
        Update reminder_id "test-reminder-id-1234": clear notes (set notes to ""), clear priority (set priority to "none"), and mark completed as true. Omit all unchanged fields. Then stop.
        """

        let response = try await collect(
            client,
            body: ChatRequestBody(
                messages: [.user(content: .text(prompt))],
                maxCompletionTokens: 256,
                temperature: 0,
                tools: [tool],
            ),
        )

        let call = try #require(response.tools.first, "Expected a tool call from the model.")
        #expect(call.name == "update_reminder")

        let args = parsedArgs(call.args)
        let reminderId = try #require(args["reminder_id"] as? String)
        #expect(reminderId.contains("1234"))
        #expect(args["notes"] as? String == "")
        #expect(args["priority"] as? String == "none")
        #expect(args["completed"] as? Bool == true)
    }

    // MARK: - delete_reminder

    @Test(.enabled(if: OnlineE2ETestSupport.isEnabled), arguments: OnlineReminderToolsE2ETests.responseFormats)
    func `delete_reminder schema yields a well-formed tool call`(
        responseFormat: CloudModel.ResponseFormat,
    ) async throws {
        try #require(OnlineE2ETestSupport.isEnabled(for: responseFormat))

        let client = try makeClient(for: responseFormat)
        let tool = MTDeleteReminderTool().definition
        let prompt = """
        The user already ran query_reminders. Use the delete_reminder tool exactly once to delete the reminder whose id is "test-reminder-id-DELETE". Then stop.
        """

        let response = try await collect(
            client,
            body: ChatRequestBody(
                messages: [.user(content: .text(prompt))],
                maxCompletionTokens: 128,
                temperature: 0,
                tools: [tool],
            ),
        )

        let call = try #require(response.tools.first, "Expected a tool call from the model.")
        #expect(call.name == "delete_reminder")
        let args = parsedArgs(call.args)
        let id = try #require(args["reminder_id"] as? String)
        #expect(id.contains("DELETE"))
    }
}
