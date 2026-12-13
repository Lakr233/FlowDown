import ChatClientKit
import ConfigurableKit
import Foundation
import UIKit

final class ModelToolsManager {
    static let shared = ModelToolsManager()
    let tools: [any ConfigurableModelTool]

    private init() {
        var registry: [any ConfigurableModelTool] = [
            MTQueryCalendarTool(), MTAddCalendarTool(), MTUpdateCalendarTool(), MTDeleteCalendarTool(),
            MTQueryReminderTool(), MTAddReminderTool(), MTUpdateReminderTool(), MTDeleteReminderTool(),
            MTWebScraperTool(),
            MTListConversationsTool(), MTSearchConversationsTool(), MTReadConversationTool(),
        ]
        #if !targetEnvironment(macCatalyst)
            registry.append(MTLocationTool())
        #endif
        registry.append(MTScriptTool())
        tools = registry
        assert(Set(tools.map { $0.functionName }).count == tools.count)
        ModelToolAuthorization.migrateLegacySetting()
    }

    var enabledTools: [any ConfigurableModelTool] { tools.filter { $0.isEnabled } }
    var calendarTools: [any ConfigurableModelTool] { tools.filter { $0.group == .calendar } }
    var reminderTools: [any ConfigurableModelTool] { tools.filter { $0.group == .reminders } }
    var conversationTools: [any ConfigurableModelTool] { tools.filter { $0.group == .conversations } }
    var configurableTools: [any ConfigurableModelTool] { tools.filter { $0.group == nil } }

    func makeToolSet() async -> ModelToolSet {
        var result: [any ModelTool] = enabledTools.map { $0 as any ModelTool }
        await result.append(contentsOf: MCPService.shared.listServerTools().map { $0 as any ModelTool })
        return ModelToolSet(tools: result)
    }

    static var calendarToggle: ConfigurableToggleActionView {
        groupToggle(shared.calendarTools, "calendar", "Calendar", "Allows LLM to view, create, update, and delete events in your calendar.")
    }

    static var remindersToggle: ConfigurableToggleActionView {
        groupToggle(shared.reminderTools, "checklist", "Reminders", "Allows LLM to view, create, update, and delete your reminders.")
    }

    static var conversationsToggle: ConfigurableToggleActionView {
        groupToggle(
            shared.conversationTools, "bubble.left.and.bubble.right", "Conversations",
            "Allows LLM to find and read your other conversations. What it reads is sent to your model provider.",
        )
    }

    private static func groupToggle(
        _ tools: [any ConfigurableModelTool],
        _ icon: String,
        _ title: String.LocalizationValue,
        _ description: String.LocalizationValue,
    ) -> ConfigurableToggleActionView {
        .init().with {
            $0.actionBlock = { enabled in for tool in tools { tool.isEnabled = enabled } }
            $0.configure(icon: UIImage(systemName: icon))
            $0.configure(title: title)
            $0.configure(description: description)
            $0.boolValue = tools.contains { $0.isEnabled }
        }
    }
}
