//
//  ModelToolsManager.swift
//  FlowDown
//
//  Created by 秋星桥 on 2/27/25.
//

import ChatClientKit
import ConfigurableKit
import Foundation
import UIKit

/// The built-in tools, and the set a conversation offers the model.
final class ModelToolsManager {
    static let shared = ModelToolsManager()

    let tools: [any BuiltInModelTool]

    private init() {
        var registry: [any BuiltInModelTool] = [
            MTQueryCalendarTool(),
            MTAddCalendarTool(),
            MTUpdateCalendarTool(),
            MTDeleteCalendarTool(),

            MTQueryReminderTool(),
            MTAddReminderTool(),
            MTUpdateReminderTool(),
            MTDeleteReminderTool(),

            MTWebScraperTool(),
        ]

        // location services are not available on macOS
        #if !targetEnvironment(macCatalyst)
            registry.append(MTLocationTool())
        #endif

        tools = registry

        assert(Set(tools.map { $0.functionName }).count == tools.count)

        ModelToolAuthorization.migrateLegacySetting()
    }

    /// The built-in tools a conversation offers.
    var enabledTools: [any BuiltInModelTool] {
        tools.filter { $0.isEnabled }
    }

    var calendarTools: [any BuiltInModelTool] {
        tools.filter { $0.group == .calendar }
    }

    var reminderTools: [any BuiltInModelTool] {
        tools.filter { $0.group == .reminders }
    }

    /// The tools settings and the tools menu list one by one.
    var configurableTools: [any ConfigurableModelTool] {
        tools.compactMap { $0.group == nil ? $0 as? any ConfigurableModelTool : nil }
    }

    /// The enabled built-in tools, then the tools of every connected MCP
    /// server, as one inference offers them.
    func makeToolSet() async -> ModelToolSet {
        var result: [any ModelTool] = enabledTools.map { $0 as any ModelTool }
        await result.append(contentsOf: MCPService.shared.listServerTools().map { $0 as any ModelTool })
        return ModelToolSet(tools: result)
    }
}

// MARK: - Settings

extension ModelToolsManager {
    private static var calendarValue: Bool {
        get { shared.calendarTools.contains { $0.isEnabled } }
        set { for tool in shared.calendarTools { tool.isEnabled = newValue } }
    }

    static var calendarToggle: ConfigurableToggleActionView {
        .init().with {
            $0.actionBlock = { calendarValue = $0 }
            $0.configure(icon: UIImage(systemName: "calendar"))
            $0.configure(title: "Calendar")
            $0.configure(description: "Allows LLM to view, create, update, and delete events in your calendar.")
            $0.boolValue = calendarValue
        }
    }

    private static var remindersValue: Bool {
        get { shared.reminderTools.contains { $0.isEnabled } }
        set { for tool in shared.reminderTools { tool.isEnabled = newValue } }
    }

    static var remindersToggle: ConfigurableToggleActionView {
        .init().with {
            $0.actionBlock = { remindersValue = $0 }
            $0.configure(icon: UIImage(systemName: "checklist"))
            $0.configure(title: "Reminders")
            $0.configure(description: "Allows LLM to view, create, update, and delete your reminders.")
            $0.boolValue = remindersValue
        }
    }
}
