//
//  Value+Memory.swift
//  FlowDown
//
//  Created by GPT-5 Codex on 11/6/25.
//

import Combine
import ConfigurableKit
import Foundation

enum MemoryProactiveProvisionScope: String, CaseIterable, Codable {
    case off
    case pastDay
    case pastWeek
    case pastMonth
    case pastYear
    case recent15
    case recent30
    case all

    var icon: String {
        switch self {
        case .off:
            "nosign"
        case .pastDay:
            "sun.max"
        case .pastWeek:
            "calendar"
        case .pastMonth:
            "calendar"
        case .pastYear:
            "calendar.badge.clock"
        case .recent15:
            "list.number"
        case .recent30:
            "list.number"
        case .all:
            "tray.full"
        }
    }

    var title: String.LocalizationValue {
        switch self {
        case .off:
            "Off"
        case .pastDay:
            "Past Day"
        case .pastWeek:
            "Past Week"
        case .pastMonth:
            "Past Month"
        case .pastYear:
            "Past Year"
        case .recent15:
            "Latest 15 Items"
        case .recent30:
            "Latest 30 Items"
        case .all:
            "All Memories"
        }
    }

    var briefDescription: String.LocalizationValue {
        switch self {
        case .off:
            "Proactive memory sharing is disabled."
        case .pastDay:
            "Memories saved within the past 24 hours."
        case .pastWeek:
            "Memories saved within the past 7 days."
        case .pastMonth:
            "Memories saved within the past 30 days."
        case .pastYear:
            "Memories saved within the past year."
        case .recent15:
            "The most recent 15 memories."
        case .recent30:
            "The most recent 30 memories."
        case .all:
            "All stored memories."
        }
    }

    enum Filter {
        case none
        case timeInterval(TimeInterval)
        case count(Int)
        case all
    }

    var filter: Filter {
        switch self {
        case .off:
            .none
        case .pastDay:
            .timeInterval(24 * 60 * 60)
        case .pastWeek:
            .timeInterval(7 * 24 * 60 * 60)
        case .pastMonth:
            .timeInterval(30 * 24 * 60 * 60)
        case .pastYear:
            .timeInterval(365 * 24 * 60 * 60)
        case .recent15:
            .count(15)
        case .recent30:
            .count(30)
        case .all:
            .all
        }
    }
}

/// The Memory switch. On, conversations and automations offer the model
/// all five memory tools and share stored memories with it at the
/// Proactive Memory scope; off, they do neither.
enum MemorySetting {
    static let storageKey = "app.memory.enabled"
    static let defaultEnabled = true

    /// The switches the Memory switch replaced, one per memory tool. Each
    /// was on unless the user turned it off.
    static let legacyToolKeys: [String] = [
        "wiki.qaq.ModelTools.StoreMemoryTool.enabled",
        "wiki.qaq.ModelTools.RecallMemoryTool.enabled",
        "wiki.qaq.ModelTools.ListMemoriesTool.enabled",
        "wiki.qaq.ModelTools.UpdateMemoryTool.enabled",
        "wiki.qaq.ModelTools.DeleteMemoryTool.enabled",
    ]

    static let configurableObject: ConfigurableObject = .init(
        icon: "memorychip",
        title: "Memory",
        explain: "Let the AI save and recall important information from your chats.",
        key: storageKey,
        defaultValue: defaultEnabled,
        annotation: .toggle,
    )

    static var isEnabled: Bool {
        get { isEnabled(storage: ConfigurableKit.storage) }
        set { ConfigurableKit.set(value: newValue, forKey: storageKey) }
    }

    static func isEnabled(storage: KeyValueStorage) -> Bool {
        ConfigurableKit.value(forKey: storageKey, storage: storage) ?? defaultEnabled
    }

    /// The switch's value now, then each change.
    static func publisher(storage: KeyValueStorage = ConfigurableKit.storage) -> AnyPublisher<Bool, Never> {
        ConfigurableKit.publisher(forKey: storageKey, type: Bool.self, storage: storage)
            .map { $0 ?? defaultEnabled }
            .removeDuplicates()
            .eraseToAnyPublisher()
    }

    /// Sets the Memory switch from the settings it replaced, the first time
    /// the app runs with it, then forgets the per-tool switches. The chosen
    /// proactive scope stays: it is used while Memory is on.
    static func migrateLegacySettings(storage: KeyValueStorage = ConfigurableKit.storage) {
        let toolSwitches: [Bool?] = legacyToolKeys.map {
            ConfigurableKit.value(forKey: $0, storage: storage)
        }
        let storedEnabled: Bool? = ConfigurableKit.value(forKey: storageKey, storage: storage)
        if storedEnabled == nil {
            let enabled = initialValue(
                toolSwitches: toolSwitches,
                proactiveScope: MemoryProactiveProvisionSetting.storedScope(storage: storage),
            )
            ConfigurableKit.set(value: enabled, forKey: storageKey, storage: storage)
        }
        for key in legacyToolKeys {
            storage.setValue(nil, forKey: key)
        }
    }

    /// On if any part of memory was on: a tool switch (unset meant on) or
    /// proactive sharing at any scope but Off (unset meant the default).
    /// Off only when all five tools and proactive sharing were off.
    static func initialValue(
        toolSwitches: [Bool?],
        proactiveScope: MemoryProactiveProvisionScope?,
    ) -> Bool {
        let anyToolOn = toolSwitches.contains { $0 ?? true }
        let proactiveOn = (proactiveScope ?? MemoryProactiveProvisionSetting.defaultScope) != .off
        return anyToolOn || proactiveOn
    }
}

enum MemoryProactiveProvisionSetting {
    /// The scope chosen in the Proactive Memory menu. It applies while
    /// Memory is on; turning Memory off leaves it stored.
    static let storageKey = "app.memory.proactive.provision.scope"
    static let defaultScope: MemoryProactiveProvisionScope = .recent30

    static let configurableObject: ConfigurableObject = .init(
        icon: "brain.head.profile",
        title: "Proactive Memory Context",
        explain: "Choose how we proactively shares stored memories with the model during conversations and automations. This includes system Shortcuts.",
        key: storageKey,
        defaultValue: defaultScope.rawValue,
        annotation: .menu {
            MemoryProactiveProvisionScope.allCases.map { scope in
                .init(
                    icon: scope.icon,
                    title: scope.title,
                    rawValue: scope.rawValue,
                )
            }
        },
    )

    static var currentScope: MemoryProactiveProvisionScope {
        scope(
            memoryEnabled: MemorySetting.isEnabled,
            storedScope: storedScope(storage: ConfigurableKit.storage),
        )
    }

    static func storedScope(storage: KeyValueStorage) -> MemoryProactiveProvisionScope? {
        let raw: String? = ConfigurableKit.value(forKey: storageKey, storage: storage)
        return raw.flatMap(MemoryProactiveProvisionScope.init(rawValue:))
    }

    /// Off while Memory is off. While it is on, the scope chosen in the
    /// Proactive Memory menu, Off included, or the default when none is
    /// stored.
    static func scope(
        memoryEnabled: Bool,
        storedScope: MemoryProactiveProvisionScope?,
    ) -> MemoryProactiveProvisionScope {
        guard memoryEnabled else { return .off }
        return storedScope ?? defaultScope
    }

    static func shouldInjectRecentConversationContext(
        for scope: MemoryProactiveProvisionScope,
    ) -> Bool {
        scope != .off
    }
}
