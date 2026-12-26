import SwiftUI

/// The clock and the pointer's traces of the start screen's background (`NumericGround`, drawn by `StartGround.metal`):
/// a slow drift at most 30 times a second, a soft lens under the pointer, and one ring per click on the bare ground.
/// Still under Reduce Motion, paused while the window isn't active.
public enum NumericField {
    /// A click's ring: where, and when it left.
    public struct Ripple: Equatable, Sendable {
        public let point: CGPoint
        public let birth: TimeInterval
    }

    /// What one frame draws from: the clock, and the pointer's lens and rings.
    public struct Moment: Equatable, Sendable {
        public let time: TimeInterval
        public let hover: CGPoint?
        public let ripples: [Ripple]
    }

    /// No ring starts within 28pt of what stands on the ground.
    static let clearIn: CGFloat = 28
    /// A ring has faded after 2.2 s, as `StartGround.metal` draws it; the newest four stay.
    static let rippleLife = 2.2, maxRipples = 4
    /// The drift redraws at most 30 times a second.
    static let frameInterval: TimeInterval = 1.0 / 30
    /// The still frame Reduce Motion shows: a fixed moment of the drift, so the ground looks the same every launch.
    public static let stillTime: TimeInterval = 12

    /// The drift's clock: at most 30 frames a second, none under Reduce Motion or while the ground isn't `active` (its
    /// window isn't active, or something covers it).
    public static func schedule(still: Bool, active: Bool) -> AnimationTimelineSchedule {
        .animation(minimumInterval: frameInterval, paused: still || !active)
    }

    /// Under Reduce Motion the ground is one fixed frame with no lens and no rings.
    public static func moment(at date: Date, still: Bool, hover: CGPoint?, ripples: [Ripple]) -> Moment {
        still
            ? Moment(time: stillTime, hover: nil, ripples: [])
            : Moment(time: date.timeIntervalSinceReferenceDate, hover: hover, ripples: ripples)
    }

    /// A click at `point`: one more ring, unless it is within 28pt of what stands on the ground or under Reduce
    /// Motion. Rings that have faded are dropped, and only the newest four stay.
    public static func ring(
        at point: CGPoint, time: TimeInterval, adding ripples: [Ripple], clear: CGRect, still: Bool
    ) -> [Ripple] {
        guard !still, distance(point, to: clear) >= clearIn else { return ripples }
        let live = ripples.filter { time - $0.birth <= rippleLife } + [Ripple(point: point, birth: time)]
        return Array(live.suffix(maxRipples))
    }

    /// From a point to a rect with the box's 16pt corners: negative inside.
    private static func distance(_ p: CGPoint, to r: CGRect) -> CGFloat {
        let qx = abs(p.x - r.midX) - (r.width / 2 - 16), qy = abs(p.y - r.midY) - (r.height / 2 - 16)
        return hypot(max(qx, 0), max(qy, 0)) + min(max(qx, qy), 0) - 16
    }
}
