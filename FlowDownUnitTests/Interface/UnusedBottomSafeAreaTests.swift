@preconcurrency @testable import FlowDown
import Foundation
import Testing
import UIKit

/// The bottom safe area the chat input and the sidebar skip: only an open
/// iPhone Duo in a window wider than tall, with no safe area at the top.
struct UnusedBottomSafeAreaTests {
    #if !targetEnvironment(macCatalyst)
        @Test
        func duoOpenWide_skipsTheWholeBottomSafeArea() {
            let unused = FloatingChrome.unusedBottomSafeArea(
                safeArea: .init(top: 0, left: 0, bottom: 34, right: 62),
                windowSize: .init(width: 951, height: 669),
                idiom: .phone,
            )
            #expect(unused == 34)
        }

        @Test
        func portraitPhone_keepsTheSafeArea() {
            let unused = FloatingChrome.unusedBottomSafeArea(
                safeArea: .init(top: 62, left: 0, bottom: 34, right: 0),
                windowSize: .init(width: 402, height: 874),
                idiom: .phone,
            )
            #expect(unused == 0)
        }

        @Test
        func duoClosed_keepsTheSafeArea() {
            // The status bar is a column at the side here too, but the window
            // is taller than wide.
            let unused = FloatingChrome.unusedBottomSafeArea(
                safeArea: .init(top: 0, left: 0, bottom: 34, right: 48),
                windowSize: .init(width: 466, height: 678),
                idiom: .phone,
            )
            #expect(unused == 0)
        }

        @Test
        func pad_keepsTheSafeArea() {
            for top in [CGFloat(0), 24] {
                let unused = FloatingChrome.unusedBottomSafeArea(
                    safeArea: .init(top: top, left: 0, bottom: 20, right: 0),
                    windowSize: .init(width: 1194, height: 834),
                    idiom: .pad,
                )
                #expect(unused == 0)
            }
        }

        @Test
        func bottomRow_standsAboveTheHomeIndicator() {
            // 13 pt Home indicator zone + 8 pt above its top.
            #expect(FloatingChrome.homeIndicatorZone + FloatingChrome.homeIndicatorClearance == 21)
            #expect(FloatingChrome.bottomRowInset(safeAreaBottom: 34, unused: 0, margin: 10) == 21)
            // The sidebar's 20 pt margin is below that, so 21 there too.
            #expect(FloatingChrome.bottomRowInset(safeAreaBottom: 34, unused: 0, margin: 20) == 21)
            // An iPad's 20 pt bottom safe area holds the indicator too.
            #expect(FloatingChrome.bottomRowInset(safeAreaBottom: 20, unused: 0, margin: 10) == 21)
        }

        @Test
        func bottomRow_keepsTheSideMarginWithoutAHomeIndicator() {
            #expect(FloatingChrome.bottomRowInset(safeAreaBottom: 0, unused: 0, margin: 10) == 10)
            #expect(FloatingChrome.bottomRowInset(safeAreaBottom: 0, unused: 0, margin: 20) == 20)
            #expect(FloatingChrome.bottomRowInset(safeAreaBottom: 34, unused: 34, margin: 10) == 10)
            #expect(FloatingChrome.bottomRowInset(safeAreaBottom: 34, unused: 34, margin: 20) == 20)
        }

        @Test
        func bottomRow_neverFallsBelowTheMargin() {
            #expect(FloatingChrome.bottomRowInset(safeAreaBottom: 34, unused: 0, margin: 30) == 30)
            // The chat card beside the open sidebar ends 21 pt above the
            // bottom edge, over 13 pt of the safe area: already clear.
            #expect(FloatingChrome.bottomRowInset(safeAreaBottom: 13, unused: 0, margin: 10, raisedBy: 21) == 10)
            #expect(FloatingChrome.bottomRowInset(safeAreaBottom: 30, unused: 0, margin: 10, raisedBy: 4) == 17)
        }
    #endif
}
