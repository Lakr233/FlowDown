@testable import FlowDown
import Foundation
import Testing

struct BrandingLabelTests {
    @Test
    func `the app calls itself FlowDown in every language`() {
        #expect(BrandingLabel.brandingName == "FlowDown")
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
