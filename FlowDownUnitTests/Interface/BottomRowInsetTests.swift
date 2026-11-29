@preconcurrency @testable import FlowDown
import Foundation
import Testing
import UIKit

/// Where the chat input's model row and the sidebar's settings and search
/// buttons stand above the bottom edge: 8 pt above the Home indicator
/// wherever there is a bottom safe area, the side margin where there is none.
struct BottomRowInsetTests {
    #if !targetEnvironment(macCatalyst)
        @Test
        func bottomRow_standsAboveTheHomeIndicator() {
            // 13 pt Home indicator zone + 8 pt above its top.
            #expect(FloatingChrome.homeIndicatorZone + FloatingChrome.homeIndicatorClearance == 21)
            #expect(FloatingChrome.bottomRowInset(safeAreaBottom: 34, margin: 10) == 21)
            // The sidebar's 20 pt margin is below that, so 21 there too.
            #expect(FloatingChrome.bottomRowInset(safeAreaBottom: 34, margin: 20) == 21)
            // An iPad's 20 pt bottom safe area holds the indicator too.
            #expect(FloatingChrome.bottomRowInset(safeAreaBottom: 20, margin: 10) == 21)
            // An iPhone in landscape keeps a 21 pt bottom safe area.
            #expect(FloatingChrome.bottomRowInset(safeAreaBottom: 21, margin: 10) == 21)
        }

        @Test
        func duoOpenWide_standsAboveTheHomeIndicator() {
            // The owner's open Duo held wide shows a Home indicator
            // (2026-11-30): 21 pt like everywhere else, for the chat's
            // 10 pt and the sidebar's 20 pt margin alike.
            #expect(FloatingChrome.bottomRowInset(safeAreaBottom: 34, margin: 10) == 21)
            #expect(FloatingChrome.bottomRowInset(safeAreaBottom: 34, margin: 20) == 21)
        }

        @Test
        func bottomRow_keepsTheSideMarginWithoutAHomeIndicator() {
            #expect(FloatingChrome.bottomRowInset(safeAreaBottom: 0, margin: 10) == 10)
            #expect(FloatingChrome.bottomRowInset(safeAreaBottom: 0, margin: 20) == 20)
        }

        @Test
        func bottomRow_neverFallsBelowTheMargin() {
            #expect(FloatingChrome.bottomRowInset(safeAreaBottom: 34, margin: 30) == 30)
            // The chat card beside the open sidebar ends 21 pt above the
            // bottom edge, over 13 pt of the safe area: already clear.
            #expect(FloatingChrome.bottomRowInset(safeAreaBottom: 13, margin: 10, raisedBy: 21) == 10)
            #expect(FloatingChrome.bottomRowInset(safeAreaBottom: 30, margin: 10, raisedBy: 4) == 17)
        }
    #endif
}
