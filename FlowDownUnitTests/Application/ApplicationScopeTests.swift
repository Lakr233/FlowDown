@testable import FlowDown
import MarkdownView
import Testing
import UIKit

struct ApplicationScopeTests {
    @Test
    func `application settings expose stable titles icons and option ordering`() {
        #expect(UIUserInterfaceStyle.cases == [.light, .dark, .unspecified])
        #expect(UIUserInterfaceStyle.light.icon == "sun.max")
        #expect(UIUserInterfaceStyle.dark.icon == "moon")
        #expect(!String(localized: UIUserInterfaceStyle.unspecified.title).isEmpty)

        #expect(!String(localized: MarkdownTheme.FontScale.tiny.title).isEmpty)
        #expect(!String(localized: MarkdownTheme.FontScale.middle.title).isEmpty)
        #expect(!String(localized: MarkdownTheme.FontScale.huge.title).isEmpty)
    }
}
