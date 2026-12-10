@testable import FlowDown
import Testing
import UIKit

#if !targetEnvironment(macCatalyst)
    @MainActor
    struct SettingControllerVerticalBarTests {
        @Test
        func settingController_usesSystemNavigationControllerAndPageSheet() {
            let controller = SettingController()

            #expect(!(controller is FadeBarNavigationController))
            #expect(controller.modalPresentationStyle == .pageSheet)
            #if compiler(>=6.4.2)
                if #available(iOS 27.1, *) {
                    #expect(controller.preferredVerticalBarBehavior == .automatic)
                }
            #endif
        }

        @Test
        func settingContent_usesSystemCloseBarButtonItem() throws {
            let controller = SettingController()
            let root = try #require(controller.viewControllers.first as? SettingController.SettingContent)
            root.loadViewIfNeeded()

            let closeItem = try #require(root.navigationItem.rightBarButtonItem)
            #expect(closeItem.customView == nil)
        }

        @Test
        func stackScrollController_usesAutomaticInsetsInSystemNavigationController() {
            let page = SettingController.SettingContent.GeneralController()
            let nav = SettingController()
            nav.pushViewController(page, animated: false)
            page.loadViewIfNeeded()

            #expect(page.scrollView.contentInsetAdjustmentBehavior == .automatic)
        }

        @Test
        func stackScrollController_keepsManualInsetsInFadeBarNavigationController() {
            let page = StackScrollController()
            let nav = FadeBarNavigationController(rootViewController: page)
            _ = nav.view
            page.loadViewIfNeeded()

            #expect(page.scrollView.contentInsetAdjustmentBehavior == .never)
        }
    }
#endif
