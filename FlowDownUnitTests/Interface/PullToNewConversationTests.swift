@testable import FlowDown
import CoreGraphics
import Testing

/// The decision behind pulling the message list down for a new
/// conversation (#257), driven the way the list's scroll callbacks drive it.
struct PullToNewConversationTests {
    private let threshold = PullToNewConversation.defaultThreshold

    /// A drag that begins at rest and pulls through `offsets`.
    private func pull(
        _ tracker: inout PullToNewConversation,
        through offsets: [CGFloat],
    ) -> [PullToNewConversation.Update] {
        tracker.beginDragging(overscroll: 0)
        return offsets.map { tracker.update(overscroll: $0, isTracking: true) }
    }

    @Test
    func pullBelowThreshold_showsPullHintWithoutHaptic() {
        var tracker = PullToNewConversation()
        let updates = pull(&tracker, through: [5, 20, 40, threshold - 1])

        #expect(updates.allSatisfy { $0.hint == .pull })
        #expect(updates.allSatisfy { !$0.crossedThreshold })
        #expect(updates.last?.overscroll == threshold - 1)
    }

    @Test
    func pullAtRest_showsNothing() {
        var tracker = PullToNewConversation()
        let updates = pull(&tracker, through: [0])

        #expect(updates == [.init(hint: nil, overscroll: 0, crossedThreshold: false)])
    }

    @Test
    func crossingThreshold_firesOneHaptic() {
        var tracker = PullToNewConversation()
        let updates = pull(&tracker, through: [40, threshold - 1, threshold, threshold + 10, threshold + 40, threshold + 20])

        #expect(updates.count(where: \.crossedThreshold) == 1)
        #expect(updates[2].crossedThreshold)
        #expect(updates[2].hint == .release)
        #expect(updates[2...].allSatisfy { $0.hint == .release })
    }

    @Test
    func jitterAtThreshold_doesNotRepeatHaptic() {
        var tracker = PullToNewConversation()
        let updates = pull(&tracker, through: [threshold, threshold - 2, threshold + 1, threshold - 3, threshold])

        #expect(updates.count(where: \.crossedThreshold) == 1)
        #expect(updates.allSatisfy { $0.hint == .release })
    }

    @Test
    func crossingBackAndAgain_firesOncePerCrossing() {
        var tracker = PullToNewConversation()
        let updates = pull(&tracker, through: [threshold + 5, threshold - 30, threshold + 5])

        #expect(updates.map(\.hint) == [.release, .pull, .release])
        #expect(updates.map(\.crossedThreshold) == [true, false, true])
    }

    @Test
    func releaseBelowThreshold_cancels() {
        var tracker = PullToNewConversation()
        _ = pull(&tracker, through: [20, 50, threshold - 1])

        let result1 = tracker.endDragging(overscroll: threshold - 1)
        #expect(!result1)
        // Nothing carries over into the spring back.
        let result2 = tracker.update(overscroll: 30, isTracking: false)
        #expect(result2.hint == nil)
    }

    @Test
    func releaseAfterBackingUnderThreshold_cancels() {
        var tracker = PullToNewConversation()
        _ = pull(&tracker, through: [threshold + 20, 30])

        let result3 = tracker.endDragging(overscroll: 30)
        #expect(!result3)
    }

    @Test
    func releaseAboveThreshold_triggers() {
        var tracker = PullToNewConversation()
        _ = pull(&tracker, through: [40, threshold + 12])

        let result4 = tracker.endDragging(overscroll: threshold + 12)
        #expect(result4)
        // Once only: the next release needs a new drag.
        let result5 = tracker.endDragging(overscroll: threshold + 12)
        #expect(!result5)
    }

    @Test
    func flingMomentumIntoTop_neverShowsHintOrTriggers() {
        var tracker = PullToNewConversation()
        // A fling begins far down a long conversation and ends with the finger
        // lifted; the momentum then carries the list into its top bounce.
        tracker.beginDragging(overscroll: -2400)
        _ = tracker.update(overscroll: -2300, isTracking: true)
        let result6 = tracker.endDragging(overscroll: -2200)
        #expect(!result6)

        let momentum = [-800, -100, 0, 40, threshold + 30, 20, 0].map {
            tracker.update(overscroll: $0, isTracking: false)
        }
        #expect(momentum.allSatisfy { $0.hint == nil && !$0.crossedThreshold })
    }

    @Test
    func dragStartedBelowTop_neverCounts() {
        var tracker = PullToNewConversation()
        // Scrolling up through history in one drag and on past the top.
        tracker.beginDragging(overscroll: -600)
        let updates = [-300, -10, 0, 50, threshold + 30].map {
            tracker.update(overscroll: $0, isTracking: true)
        }

        #expect(updates.allSatisfy { $0.hint == nil && !$0.crossedThreshold })
        let result7 = tracker.endDragging(overscroll: threshold + 30)
        #expect(!result7)
    }

    @Test
    func grabbingTheListMidBounce_counts() {
        var tracker = PullToNewConversation()
        // Already pulled past the top by a bounce when the finger lands.
        tracker.beginDragging(overscroll: 25)
        let update = tracker.update(overscroll: threshold + 5, isTracking: true)

        #expect(update.hint == .release)
        let result8 = tracker.endDragging(overscroll: threshold + 5)
        #expect(result8)
    }

    @Test
    func cancel_dropsTheDrag() {
        var tracker = PullToNewConversation()
        _ = pull(&tracker, through: [threshold + 10])
        tracker.cancel()

        let result9 = tracker.endDragging(overscroll: threshold + 10)
        #expect(!result9)
    }
}
