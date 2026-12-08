//
//  PullToNewConversation.swift
//  FlowDown
//

import CoreGraphics

/// Decides when pulling the message list down past its top starts a new
/// conversation (#257). Pure state, fed by the list's scroll callbacks, so it
/// can be tested without a scroll view.
///
/// Only a drag that begins with the list resting at its top counts. A drag
/// that starts further down, or the momentum of a fling that carries the list
/// into its top bounce, never shows the hint and never triggers.
///
/// `overscroll` is how far the list is pulled past its top, in points of the
/// list's own (already rubber-banded) offset: 0 at rest, positive when pulled.
struct PullToNewConversation: Equatable {
    enum Hint: Equatable {
        /// Below the threshold: "Pull down for new conversation".
        case pull
        /// Past the threshold: "Release for new conversation".
        case release
    }

    struct Update: Equatable {
        /// The hint to show, or nil to hide it.
        var hint: Hint?
        /// How far the list is pulled, for placing the hint; 0 when hidden.
        var overscroll: CGFloat
        /// True once each time the pull crosses the threshold.
        var crossedThreshold: Bool
    }

    /// Overscroll at which a release starts a new conversation. Measured on
    /// the list's rubber-banded offset; on an iPhone that is about twice as
    /// far for the finger.
    static let defaultThreshold: CGFloat = 80
    /// How far back under the threshold a pull has to go before it disarms,
    /// so a finger resting on the line does not flip the hint and repeat the
    /// haptic.
    static let defaultHysteresis: CGFloat = 8
    /// How close to its top the list must be when a drag begins.
    static let restingTolerance: CGFloat = 1

    let threshold: CGFloat
    let hysteresis: CGFloat

    /// The drag in progress began with the list at its top.
    private(set) var isEligible = false
    /// The pull is past the threshold; releasing now triggers.
    private(set) var isArmed = false

    init(threshold: CGFloat = defaultThreshold, hysteresis: CGFloat = defaultHysteresis) {
        precondition(threshold > 0 && hysteresis >= 0 && hysteresis < threshold)
        self.threshold = threshold
        self.hysteresis = hysteresis
    }

    /// A drag begins. It counts only when the list is resting at its top
    /// (or already being pulled past it).
    mutating func beginDragging(overscroll: CGFloat) {
        isEligible = overscroll >= -Self.restingTolerance
        isArmed = false
    }

    /// The list moved. `isTracking` is whether a finger is on it: movement
    /// without one (momentum, the spring back) only hides the hint.
    mutating func update(overscroll: CGFloat, isTracking: Bool) -> Update {
        guard isEligible, isTracking else {
            isArmed = false
            return .init(hint: nil, overscroll: 0, crossedThreshold: false)
        }
        let pulled = max(overscroll, 0)
        var crossed = false
        if isArmed {
            if pulled < threshold - hysteresis { isArmed = false }
        } else if pulled >= threshold {
            isArmed = true
            crossed = true
        }
        guard pulled > 0 else {
            return .init(hint: nil, overscroll: 0, crossedThreshold: false)
        }
        return .init(hint: isArmed ? .release : .pull, overscroll: pulled, crossedThreshold: crossed)
    }

    /// The finger lifts. Returns whether to start a new conversation.
    mutating func endDragging(overscroll: CGFloat) -> Bool {
        defer {
            isEligible = false
            isArmed = false
        }
        guard isEligible else { return false }
        // Read the offset once more: the last move may not have been reported.
        let pulled = max(overscroll, 0)
        return isArmed ? pulled >= threshold - hysteresis : pulled >= threshold
    }

    /// The drag was taken away (another conversation opened mid-pull).
    mutating func cancel() {
        isEligible = false
        isArmed = false
    }
}
