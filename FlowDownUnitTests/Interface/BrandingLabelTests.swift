@testable import FlowDown
import Foundation
import Testing

struct BrandingLabelTests {
    /// The compiled strings table the app ships for one language.
    private func strings(table: String, localization: String) throws -> [String: Any] {
        let path = try #require(Bundle(for: BrandingLabel.self).path(
            forResource: table,
            ofType: "strings",
            inDirectory: nil,
            forLocalization: localization,
        ))
        return try #require(NSDictionary(contentsOfFile: path) as? [String: Any])
    }

    @Test(arguments: [("zh-Hans", "浮望"), ("zh-Hant", "浮望"), ("en", "FlowDown"), ("ja", "FlowDown"), ("de", "FlowDown")])
    func `the app name is Chinese in Chinese and FlowDown elsewhere`(localization: String, expected: String) throws {
        let table = try strings(table: "Localizable", localization: localization)
        #expect(table["FlowDown"] as? String == expected)
    }

    @Test(arguments: [("zh-Hans", "浮望"), ("zh-Hant", "浮望"), ("en", "FlowDown")])
    func `the home screen name follows the same rule`(localization: String, expected: String) throws {
        let table = try strings(table: "InfoPlist", localization: localization)
        #expect(table["CFBundleDisplayName"] as? String == expected)
        #expect(table["CFBundleName"] as? String == expected)
    }

    @Test
    func `launch deletes a custom branding name`() throws {
        let suiteName = "retired.branding.\(UUID().uuidString)"
        let suite = try #require(UserDefaults(suiteName: suiteName))
        defer { suite.removePersistentDomain(forName: suiteName) }
        suite.set("My Assistant", forKey: BrandingLabel.retiredBrandingTextKey)

        BrandingLabel.removeRetiredBrandingText(defaults: suite)

        #expect(suite.object(forKey: BrandingLabel.retiredBrandingTextKey) == nil)
    }
}
