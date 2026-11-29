//
//  MemorySettingsTests.swift
//  FlowDownUnitTests
//
//  Created by GPT-5 Codex on 4/11/26.
//

import Combine
import ConfigurableKit
import Foundation
import Testing

@testable import FlowDown

@Suite(.serialized)
struct MemorySettingsTests {
  @MainActor
  @Test
  func `memory context is hidden when request tools are disabled`() {
    let memoryTools: [any ModelTool] = [MTRecallMemoryTool()]

    #expect(
      !ModelToolsManager.shouldExposeMemory(
        modelWillExecuteTools: false,
        enabledTools: memoryTools,
      ))
  }

  @MainActor
  @Test
  func `memory context is available only with enabled memory tools`() {
    let nonMemoryTools: [any ModelTool] = [MTWebScraperTool()]
    let memoryTools: [any ModelTool] = [MTRecallMemoryTool()]

    #expect(
      !ModelToolsManager.shouldExposeMemory(
        modelWillExecuteTools: true,
        enabledTools: nonMemoryTools,
      ))
    #expect(
      ModelToolsManager.shouldExposeMemory(
        modelWillExecuteTools: true,
        enabledTools: memoryTools,
      ))
  }

  @MainActor
  @Test
  func `proactive memory off produces no context`() async {
    let context = await MemoryStore.shared.formattedProactiveMemoryContext(for: .off)

    #expect(context == nil)
  }

  @Test
  func `recent conversation context is disabled when proactive memory is off`() {
    #expect(!MemoryProactiveProvisionSetting.shouldInjectRecentConversationContext(for: .off))
    #expect(MemoryProactiveProvisionSetting.shouldInjectRecentConversationContext(for: .recent15))
    #expect(MemoryProactiveProvisionSetting.shouldInjectRecentConversationContext(for: .recent30))
  }

  // MARK: - The Memory switch

  private static let memoryFunctionNames: Set<String> = [
    "store_memory", "recall_memory", "list_memories", "update_memory", "delete_memory",
  ]

  @MainActor
  @Test
  func `memory switch off offers no memory tools and no proactive memories`() {
    let saved = MemorySetting.isEnabled
    defer { MemorySetting.isEnabled = saved }

    MemorySetting.isEnabled = false
    let manager = ModelToolsManager.shared
    let offered = Set(manager.enabledTools.map(\.functionName))

    #expect(offered.isDisjoint(with: Self.memoryFunctionNames))
    #expect(!manager.canStoreMemory)
    #expect(manager.enabledMemoryWritingTools.isEmpty)
    #expect(manager.memoryTools.allSatisfy { !$0.isEnabled })
    #expect(MemoryProactiveProvisionSetting.currentScope == .off)
    #expect(
      !ModelToolsManager.shouldExposeMemory(
        modelWillExecuteTools: true,
        enabledTools: manager.enabledTools.map { $0 as any ModelTool },
      ))
  }

  @MainActor
  @Test
  func `memory switch on offers all five memory tools and proactive memories`() {
    let saved = MemorySetting.isEnabled
    defer { MemorySetting.isEnabled = saved }

    MemorySetting.isEnabled = true
    let manager = ModelToolsManager.shared
    let offered = Set(manager.enabledTools.map(\.functionName))

    #expect(Set(manager.memoryTools.map(\.functionName)) == Self.memoryFunctionNames)
    #expect(Self.memoryFunctionNames.isSubset(of: offered))
    #expect(manager.canStoreMemory)
    #expect(
      Set(manager.enabledMemoryWritingTools.map(\.functionName))
        == ["store_memory", "update_memory", "delete_memory"])
    #expect(
      MemoryProactiveProvisionSetting.currentScope
        == MemoryProactiveProvisionSetting.scope(
          memoryEnabled: true,
          storedScope: MemoryProactiveProvisionSetting.storedScope(storage: ConfigurableKit.storage),
        ))
    #expect(
      ModelToolsManager.shouldExposeMemory(
        modelWillExecuteTools: true,
        enabledTools: manager.enabledTools.map { $0 as any ModelTool },
      ))
  }

  @Test
  func `proactive scope follows the memory switch and keeps a stored choice`() {
    #expect(MemoryProactiveProvisionSetting.scope(memoryEnabled: false, storedScope: nil) == .off)
    #expect(MemoryProactiveProvisionSetting.scope(memoryEnabled: false, storedScope: .all) == .off)
    #expect(MemoryProactiveProvisionSetting.defaultScope == .recent30)
    #expect(MemoryProactiveProvisionSetting.scope(memoryEnabled: true, storedScope: nil) == .recent30)
    #expect(MemoryProactiveProvisionSetting.scope(memoryEnabled: true, storedScope: .pastWeek) == .pastWeek)
    #expect(MemoryProactiveProvisionSetting.scope(memoryEnabled: true, storedScope: .all) == .all)
    // Off in the Proactive Memory menu stays off while Memory is on.
    #expect(MemoryProactiveProvisionSetting.scope(memoryEnabled: true, storedScope: .off) == .off)
  }

  @Test
  func `proactive scope reads the stored choice including off`() throws {
    try withScratchStorage { storage in
      #expect(MemoryProactiveProvisionSetting.storedScope(storage: storage)?.rawValue == nil)
      for scope in MemoryProactiveProvisionScope.allCases {
        ConfigurableKit.set(
          value: scope.rawValue,
          forKey: MemoryProactiveProvisionSetting.storageKey,
          storage: storage,
        )
        let stored = MemoryProactiveProvisionSetting.storedScope(storage: storage)
        #expect(stored?.rawValue == scope.rawValue)
        #expect(MemoryProactiveProvisionSetting.scope(memoryEnabled: true, storedScope: stored) == scope)
        #expect(MemoryProactiveProvisionSetting.scope(memoryEnabled: false, storedScope: stored) == .off)
      }
    }
  }

  @Test
  func `memory switch publisher starts with the stored value and keeps the scope`() throws {
    try withScratchStorage { storage in
      func firstValue() -> Bool? {
        var value: Bool?
        let cancellable = MemorySetting.publisher(storage: storage).first().sink { value = $0 }
        cancellable.cancel()
        return value
      }

      // Unset reads as the default, which is on.
      #expect(firstValue() == true)

      ConfigurableKit.set(
        value: MemoryProactiveProvisionScope.pastWeek.rawValue,
        forKey: MemoryProactiveProvisionSetting.storageKey,
        storage: storage,
      )
      ConfigurableKit.set(value: false, forKey: MemorySetting.storageKey, storage: storage)
      #expect(firstValue() == false)
      // Turning Memory off leaves the chosen scope stored.
      #expect(MemoryProactiveProvisionSetting.storedScope(storage: storage)?.rawValue == "pastWeek")

      ConfigurableKit.set(value: true, forKey: MemorySetting.storageKey, storage: storage)
      #expect(firstValue() == true)
      #expect(MemoryProactiveProvisionSetting.storedScope(storage: storage)?.rawValue == "pastWeek")
    }
  }

  // MARK: - Migration

  @Test
  func `initial value is on when any of the six memory settings was on`() {
    let allOff: [Bool?] = Array(repeating: false, count: 5)
    let unset: [Bool?] = Array(repeating: nil, count: 5)

    // A fresh install: nothing stored, every default was on.
    #expect(MemorySetting.initialValue(toolSwitches: unset, proactiveScope: nil))
    // Off only when all five tools and proactive sharing were off.
    #expect(!MemorySetting.initialValue(toolSwitches: allOff, proactiveScope: .off))
    // Proactive sharing alone keeps it on, whatever its scope.
    for scope in MemoryProactiveProvisionScope.allCases where scope != .off {
      #expect(MemorySetting.initialValue(toolSwitches: allOff, proactiveScope: scope))
    }
    // An unset proactive scope meant the default, which shares memories.
    #expect(MemorySetting.initialValue(toolSwitches: allOff, proactiveScope: nil))
    // Any one tool alone keeps it on.
    for index in 0 ..< 5 {
      var switches = allOff
      switches[index] = true
      #expect(MemorySetting.initialValue(toolSwitches: switches, proactiveScope: .off))
      var unsetOne = allOff
      unsetOne[index] = nil
      #expect(MemorySetting.initialValue(toolSwitches: unsetOne, proactiveScope: .off))
    }
  }

  @Test
  func `migration turns memory off only when all tools and proactive sharing were off`() throws {
    try withScratchStorage { storage in
      for key in MemorySetting.legacyToolKeys {
        ConfigurableKit.set(value: false, forKey: key, storage: storage)
      }
      ConfigurableKit.set(
        value: MemoryProactiveProvisionScope.off.rawValue,
        forKey: MemoryProactiveProvisionSetting.storageKey,
        storage: storage,
      )

      MemorySetting.migrateLegacySettings(storage: storage)

      #expect(!MemorySetting.isEnabled(storage: storage))
      #expect(MemoryProactiveProvisionSetting.storedScope(storage: storage)?.rawValue == "off")
      for key in MemorySetting.legacyToolKeys {
        #expect(storage.value(forKey: key) == nil)
      }
    }
  }

  @Test
  func `migration turns memory on when one tool was on`() throws {
    try withScratchStorage { storage in
      for (index, key) in MemorySetting.legacyToolKeys.enumerated() {
        ConfigurableKit.set(value: index == 3, forKey: key, storage: storage)
      }
      ConfigurableKit.set(
        value: MemoryProactiveProvisionScope.off.rawValue,
        forKey: MemoryProactiveProvisionSetting.storageKey,
        storage: storage,
      )

      MemorySetting.migrateLegacySettings(storage: storage)

      #expect(MemorySetting.isEnabled(storage: storage))
      for key in MemorySetting.legacyToolKeys {
        #expect(storage.value(forKey: key) == nil)
      }
    }
  }

  @Test
  func `migration turns memory on when only proactive sharing was on and keeps its scope`() throws {
    try withScratchStorage { storage in
      for key in MemorySetting.legacyToolKeys {
        ConfigurableKit.set(value: false, forKey: key, storage: storage)
      }
      ConfigurableKit.set(
        value: MemoryProactiveProvisionScope.pastWeek.rawValue,
        forKey: MemoryProactiveProvisionSetting.storageKey,
        storage: storage,
      )

      MemorySetting.migrateLegacySettings(storage: storage)

      #expect(MemorySetting.isEnabled(storage: storage))
      #expect(MemoryProactiveProvisionSetting.storedScope(storage: storage)?.rawValue == "pastWeek")
    }
  }

  @Test
  func `migration on a fresh install turns memory on`() throws {
    try withScratchStorage { storage in
      MemorySetting.migrateLegacySettings(storage: storage)

      #expect(MemorySetting.isEnabled(storage: storage))
      #expect(MemoryProactiveProvisionSetting.storedScope(storage: storage)?.rawValue == nil)
    }
  }

  @Test
  func `migration keeps a memory switch that is already set`() throws {
    try withScratchStorage { storage in
      ConfigurableKit.set(value: false, forKey: MemorySetting.storageKey, storage: storage)
      for key in MemorySetting.legacyToolKeys {
        ConfigurableKit.set(value: true, forKey: key, storage: storage)
      }

      MemorySetting.migrateLegacySettings(storage: storage)
      #expect(!MemorySetting.isEnabled(storage: storage))

      // Running again changes nothing.
      MemorySetting.migrateLegacySettings(storage: storage)
      #expect(!MemorySetting.isEnabled(storage: storage))
      for key in MemorySetting.legacyToolKeys {
        #expect(storage.value(forKey: key) == nil)
      }
    }
  }

  private func withScratchStorage(_ body: (UserDefaultKeyValueStorage) throws -> Void) throws {
    let suiteName = "FlowDownUnitTests.MemorySettings.\(UUID().uuidString)"
    let suite = try #require(UserDefaults(suiteName: suiteName))
    suite.removePersistentDomain(forName: suiteName)
    defer { suite.removePersistentDomain(forName: suiteName) }
    try body(UserDefaultKeyValueStorage(suite: suite))
  }
}
