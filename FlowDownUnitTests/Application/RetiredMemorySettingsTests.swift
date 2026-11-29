import ConfigurableKit
@testable import FlowDown
import Foundation
import Testing

struct RetiredMemorySettingsTests {
    @Test
    func `launch deletes the Memory switches and keeps other settings`() throws {
        let suiteName = "retired.memory.\(UUID().uuidString)"
        let suite = try #require(UserDefaults(suiteName: suiteName))
        defer { suite.removePersistentDomain(forName: suiteName) }
        let storage = UserDefaultKeyValueStorage(suite: suite)
        for key in RetiredMemorySettings.keys {
            storage.setValue(Data("false".utf8), forKey: key)
        }
        storage.setValue(Data("1".utf8), forKey: InlineActivityStepsSetting.storageKey)

        RetiredMemorySettings.remove(storage: storage)

        for key in RetiredMemorySettings.keys {
            #expect(storage.value(forKey: key) == nil, "\(key) is still stored")
        }
        #expect(storage.value(forKey: InlineActivityStepsSetting.storageKey) != nil)

        // Later launches find nothing and change nothing.
        RetiredMemorySettings.remove(storage: storage)
        #expect(storage.value(forKey: InlineActivityStepsSetting.storageKey) != nil)
    }

    @Test
    func `the keys are the ones the Memory feature saved`() {
        #expect(RetiredMemorySettings.memoryEnabledKey == "app.memory.enabled")
        #expect(RetiredMemorySettings.proactiveScopeKey == "app.memory.proactive.provision.scope")
        #expect(RetiredMemorySettings.legacyToolKeys.count == 5)
    }
}
