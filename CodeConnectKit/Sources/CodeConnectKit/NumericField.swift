import SwiftUI

/// The start pane's ground, as a model: a field of figures that gathers into slow clouds toward the ground's sides and
/// stays calm around what stands on it, so the box always sits on clean black. The pointer lights a soft lens; a click
/// on the bare ground sends one ring outward. Still under Reduce Motion, paused while the window isn't active.
///
/// What each frame draws is a pure function of the ground's size, the calm rect, the clock and the pointer's traces
/// (`marks`); the app's view places a glyph for each mark.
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

    /// One figure drawn: where, which of `glyphs`, which of the `stops` neutrals, how opaque.
    public struct Mark: Equatable, Sendable {
        public let point: CGPoint
        public let glyph: Int
        public let stop: Int
        public let opacity: Double
    }

    /// The cell each figure stands in, Menlo 9.8's.
    static let cellWidth: CGFloat = 8.4, cellHeight: CGFloat = 11.6
    public static let glyphs = [".", ":", "1", "7", "2", "3", "5", "4", "6", "9", "8", "0"]
    /// The neutrals a figure is drawn in, faint to bright: #3A3A3F, #6E6E75, #9C9CA3, #D8D8DC.
    public static let stops: [UInt32] = [0x3A3A3F, 0x6E6E75, 0x9C9CA3, 0xD8D8DC]
    /// None within 28pt of what stands on the ground; the full field from 150pt; clouds gather over the next 200pt.
    static let clearIn: CGFloat = 28, clearOut: CGFloat = 150, gather: CGFloat = 200
    /// The field fades out over its last 28pt at the ground's own edges, so it never ends in a hard line.
    static let edge: CGFloat = 28
    static let lensRadius: CGFloat = 150, lensGain = 0.5
    static let rippleSpeed = 340.0, rippleLife = 2.2, rippleWidth = 40.0, maxRipples = 4
    static let presence = 0.95, maxAlpha = 0.62
    /// The drift redraws at most 30 times a second.
    static let frameInterval: TimeInterval = 1.0 / 30
    /// The still frame Reduce Motion shows: a fixed moment of the drift, so the ground looks the same every launch.
    static let stillTime: TimeInterval = 12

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
        guard !still, signedDistance(point.x, point.y, to: clear) >= clearIn else { return ripples }
        let live = ripples.filter { time - $0.birth <= rippleLife } + [Ripple(point: point, birth: time)]
        return Array(live.suffix(maxRipples))
    }

    /// What a frame draws: per live cell, the cloud's density there plus the lens and rings, as a glyph, a neutral and
    /// an opacity; faint cells thin out, and the faintest draw nothing.
    /// `speed` scales the ambient drift clock without altering interactive click ripple timing.
    /// `compact` tightens calm/edge margins for miniature preview stages (always `false` on `StartPane`).
    public static func marks(
        size: CGSize, clear: CGRect, cache: Cache, moment: Moment, speed: Double = 1.0, compact: Bool = false
    ) -> [Mark] {
        let t = speed == 1.0 ? moment.time : moment.time * speed
        let rawT = moment.time
        var marks: [Mark] = []
        for cell in cache.cells(size: size, clear: clear, compact: compact) {
            let (u, v) = (cell.u, cell.v)
            let cloud = 0.50 + 0.24 * sin(u * 5.2 - t * 0.30 + v * 2.4) + 0.16 * cos(u * 11.0 + v * 7.0 + t * 0.20)
                + 0.10 * sin((u - v) * 17.0 - t * 0.45)
            var d = max(0, cloud * 1.3 - 0.30) * (0.30 + 0.90 * cell.reach) * cell.weight * presence
            var roll = 0.0
            if let hover = moment.hover {
                let dist = Double(hypot(cell.point.x - hover.x, cell.point.y - hover.y))
                if dist < Double(lensRadius) * 1.6 {
                    let falloff = exp(-pow(dist / Double(lensRadius), 2))
                    d += falloff * lensGain * cell.weight
                    roll = falloff * 12
                }
            }
            for ripple in moment.ripples {
                let age = rawT - ripple.birth
                guard age >= 0, age < rippleLife else { continue }
                let delta = Double(hypot(cell.point.x - ripple.point.x, cell.point.y - ripple.point.y)) - age * rippleSpeed
                guard abs(delta) < rippleWidth * 2 else { continue }
                let ring = exp(-pow(delta / rippleWidth, 2)) * pow(1 - age / rippleLife, 2)
                d += ring * 0.9 * cell.weight
                roll += ring * 9
            }
            d = min(1, d)
            guard d >= 0.06 else { continue }
            if d < 0.28 && cell.hash > (d / 0.28) * 0.88 + 0.06 { continue }
            let glyph =
                d < 0.16
                ? (cell.hash > 0.45 ? 0 : 1)
                : 2 + ((Int(cell.hash * 37 + t * (0.6 + cell.hash * 0.8) + roll) % 10) + 10) % 10
            marks.append(
                Mark(
                    point: cell.point, glyph: glyph, stop: min(stops.count - 1, Int(d * 3.99)),
                    opacity: min(maxAlpha, 0.10 + pow(d, 1.1) * 0.75)))
        }
        return marks
    }

    /// What doesn't move between frames, kept per size and calm rect: each live cell's place, calm and edge fade, how
    /// far the clouds reach there, and its hash. Cells inside the calm zone or off the edge never exist.
    public final class Cache {
        struct Cell {
            let point: CGPoint
            let u: Double
            let v: Double
            /// The calm zone's and the edge's fades, together.
            let weight: Double
            let reach: Double
            let hash: Double
        }
        private var key: (CGSize, CGRect, Bool)?
        private var cells: [Cell] = []

        public init() {}

        func cells(size: CGSize, clear: CGRect, compact: Bool = false) -> [Cell] {
            if let key, key.0 == size, key.1 == clear, key.2 == compact { return cells }
            var built: [Cell] = []
            let cols = Int((size.width / cellWidth).rounded(.up)), rows = Int((size.height / cellHeight).rounded(.up))
            built.reserveCapacity(cols * rows / 2)
            let cIn: CGFloat = compact ? 10 : clearIn
            let cOut: CGFloat = compact ? 42 : clearOut
            let gath: CGFloat = compact ? 64 : gather
            let edgePad: CGFloat = compact ? 8 : edge
            let cornerR: CGFloat = compact ? 10 : 16
            for gy in 0..<rows {
                let y = (CGFloat(gy) + 0.5) * cellHeight
                for gx in 0..<cols {
                    let x = (CGFloat(gx) + 0.5) * cellWidth
                    let sd = Double(signedDistance(x, y, to: clear, radius: cornerR))
                    let calm = smooth(Double(cIn), Double(cOut), sd)
                    let fade = smooth(0, Double(edgePad), Double(min(x, y, size.width - x, size.height - y)))
                    guard calm > 0, fade > 0 else { continue }
                    let rawReach = smooth(Double(cOut), Double(cOut + gath), sd)
                    let reach = compact ? (0.48 + 0.52 * rawReach) : rawReach
                    built.append(
                        Cell(
                            point: CGPoint(x: x, y: y), u: Double(x / size.width), v: Double(y / size.height),
                            weight: calm * fade, reach: reach,
                            hash: Double(cellHash(gx, gy)) / 65535))
                }
            }
            key = (size, clear, compact)
            cells = built
            return built
        }
    }

    /// From a point to a rect with the box's 16pt corners: negative inside.
    static func signedDistance(_ x: CGFloat, _ y: CGFloat, to r: CGRect, radius: CGFloat = 16) -> CGFloat {
        let qx = abs(x - r.midX) - (r.width / 2 - radius), qy = abs(y - r.midY) - (r.height / 2 - radius)
        return hypot(max(qx, 0), max(qy, 0)) + min(max(qx, qy), 0) - radius
    }

    static func smooth(_ a: Double, _ b: Double, _ x: Double) -> Double {
        let t = min(1, max(0, (x - a) / (b - a)))
        return t * t * (3 - 2 * t)
    }

    /// A per-cell value in 0…65535 with no visible period. (A plain xor of two products tiles into repeating runs.)
    static func cellHash(_ gx: Int, _ gy: Int) -> Int {
        var h = UInt32(truncatingIfNeeded: gx) &* 374_761_393 &+ UInt32(truncatingIfNeeded: gy) &* 668_265_263
        h = (h ^ (h >> 13)) &* 1_274_126_177
        return Int((h ^ (h >> 16)) & 0xFFFF)
    }
}

/// Pure, deterministic generative patterns for the non-numeric Start Screen animation styles
/// (`.dots`, `.contour`, `.aurora`, `.starfield`, `.rain`). Shares `NumericField`'s exact calm-zone
/// signed distance, smooth edge fade, pointer hover lens, click ripple, and Reduce Motion stillness.
public enum StartField {
    public enum Shape: Equatable, Sendable {
        case dot(radius: CGFloat)
        case cross(radius: CGFloat)
        case dash(length: CGFloat, angle: Double)
        case bar(width: CGFloat, height: CGFloat)
        case star(radius: CGFloat, glint: Bool)
        case drop(length: CGFloat, head: Bool)
    }

    public struct Element: Equatable, Sendable {
        public let point: CGPoint
        public let shape: Shape
        public let stop: Int
        public let opacity: Double
    }

    public final class GridCache {
        struct Cell {
            let gx: Int
            let gy: Int
            let point: CGPoint
            let u: Double
            let v: Double
            let weight: Double
            let reach: Double
            let hash: Double
            let colHash: Double
        }

        private var key: (CGSize, CGRect, CGFloat, CGFloat, Bool)?
        private var cells: [Cell] = []

        public init() {}

        func cells(size: CGSize, clear: CGRect, cellWidth: CGFloat, cellHeight: CGFloat, compact: Bool = false) -> [Cell] {
            if let key, key.0 == size, key.1 == clear, key.2 == cellWidth, key.3 == cellHeight, key.4 == compact {
                return cells
            }
            var built: [Cell] = []
            let cols = Int((size.width / cellWidth).rounded(.up))
            let rows = Int((size.height / cellHeight).rounded(.up))
            built.reserveCapacity(max(16, cols * rows / 2))
            let width = max(size.width, 1)
            let height = max(size.height, 1)
            let cIn: CGFloat = compact ? 10 : NumericField.clearIn
            let cOut: CGFloat = compact ? 42 : NumericField.clearOut
            let gath: CGFloat = compact ? 64 : NumericField.gather
            let edgePad: CGFloat = compact ? 8 : NumericField.edge
            let cornerR: CGFloat = compact ? 10 : 16
            for gy in 0..<rows {
                let y = (CGFloat(gy) + 0.5) * cellHeight
                for gx in 0..<cols {
                    let x = (CGFloat(gx) + 0.5) * cellWidth
                    let sd = Double(NumericField.signedDistance(x, y, to: clear, radius: cornerR))
                    let calm = NumericField.smooth(Double(cIn), Double(cOut), sd)
                    let fade = NumericField.smooth(0, Double(edgePad), Double(min(x, y, size.width - x, size.height - y)))
                    guard calm > 0, fade > 0 else { continue }
                    let rawReach = NumericField.smooth(Double(cOut), Double(cOut + gath), sd)
                    let reach = compact ? (0.48 + 0.52 * rawReach) : rawReach
                    built.append(
                        Cell(
                            gx: gx,
                            gy: gy,
                            point: CGPoint(x: x, y: y),
                            u: Double(x / width),
                            v: Double(y / height),
                            weight: calm * fade,
                            reach: reach,
                            hash: Double(NumericField.cellHash(gx, gy)) / 65535.0,
                            colHash: Double(NumericField.cellHash(gx, 9_973)) / 65535.0
                        )
                    )
                }
            }
            key = (size, clear, cellWidth, cellHeight, compact)
            cells = built
            return built
        }
    }

    public static func cellSpacing(for style: StartAnimationStyle) -> (width: CGFloat, height: CGFloat) {
        switch style {
        case .numeric, .none: (NumericField.cellWidth, NumericField.cellHeight)
        case .dots: (15, 15)
        case .contour: (18, 18)
        case .aurora: (11, 18)
        case .starfield: (20, 20)
        case .rain: (12, 13)
        }
    }

    /// Evaluates one frame of `style` into renderable geometric `Element`s.
    /// `speed` scales the ambient clock without altering interactive click ripple speed.
    /// `compact` tightens calm/edge margins for miniature preview stages (always `false` on `StartPane`).
    public static func elements(
        style: StartAnimationStyle,
        size: CGSize,
        clear: CGRect,
        cache: GridCache,
        moment: NumericField.Moment,
        speed: Double = 1.0,
        compact: Bool = false
    ) -> [Element] {
        guard style != .numeric, style != .none, size.width > 1, size.height > 1 else { return [] }
        let spacing = cellSpacing(for: style)
        let cells = cache.cells(size: size, clear: clear, cellWidth: spacing.width, cellHeight: spacing.height, compact: compact)
        let t = moment.time * speed
        let rawT = moment.time
        var out: [Element] = []
        out.reserveCapacity(cells.count / 2)

        func interactionBoost(at point: CGPoint, weight: Double) -> Double {
            var boost = 0.0
            if let hover = moment.hover {
                let dist = Double(hypot(point.x - hover.x, point.y - hover.y))
                if dist < Double(NumericField.lensRadius) * 1.6 {
                    let falloff = exp(-pow(dist / Double(NumericField.lensRadius), 2))
                    boost += falloff * NumericField.lensGain * weight
                }
            }
            for ripple in moment.ripples {
                let age = rawT - ripple.birth
                guard age >= 0, age < NumericField.rippleLife else { continue }
                let delta = Double(hypot(point.x - ripple.point.x, point.y - ripple.point.y)) - age * NumericField.rippleSpeed
                guard abs(delta) < NumericField.rippleWidth * 2 else { continue }
                let ring = exp(-pow(delta / NumericField.rippleWidth, 2)) * pow(1 - age / NumericField.rippleLife, 2)
                boost += ring * 0.9 * weight
            }
            return boost
        }

        switch style {
        case .dots:
            for cell in cells {
                let (u, v) = (cell.u, cell.v)
                let wave = 0.50
                    + 0.28 * sin(u * 7.5 - t * 0.42 + v * 3.8)
                    + 0.22 * cos(u * 13.0 - v * 9.5 + t * 0.30)
                let base = max(0, wave * 1.15 - 0.16) * (0.35 + 0.85 * cell.reach) * cell.weight
                let d = min(1, base + interactionBoost(at: cell.point, weight: cell.weight))
                guard d >= 0.08 else { continue }
                let stop = min(3, Int(d * 3.99))
                let opacity = min(NumericField.maxAlpha, 0.14 + pow(d, 1.15) * 0.72)
                let shape: Shape = d > 0.78 && cell.hash > 0.55
                    ? .cross(radius: 2.6)
                    : .dot(radius: CGFloat(0.95 + d * 1.75))
                out.append(Element(point: cell.point, shape: shape, stop: stop, opacity: opacity))
            }

        case .contour:
            for cell in cells {
                let (u, v) = (cell.u, cell.v)
                let field = sin(u * 5.6 + t * 0.24) * cos(v * 4.4 - t * 0.18)
                    + 0.55 * sin((u + v) * 8.2 - t * 0.30)
                let band = 1.0 - min(1.0, abs(sin(field * 3.6)))
                let base = pow(band, 1.35) * (0.32 + 0.88 * cell.reach) * cell.weight
                let boost = interactionBoost(at: cell.point, weight: cell.weight)
                let d = min(1, base + boost)
                guard d >= 0.10 else { continue }
                // Tangent angle along the smooth contour field
                let du = 5.6 * cos(u * 5.6 + t * 0.24) * cos(v * 4.4 - t * 0.18) + 0.55 * 8.2 * cos((u + v) * 8.2 - t * 0.30)
                let dv = -4.4 * sin(u * 5.6 + t * 0.24) * sin(v * 4.4 - t * 0.18) + 0.55 * 8.2 * cos((u + v) * 8.2 - t * 0.30)
                let angle = atan2(du, -dv) + boost * 0.65
                let length = CGFloat(4.2 + d * 6.8)
                let stop = min(3, Int(d * 3.99))
                let opacity = min(NumericField.maxAlpha, 0.14 + pow(d, 1.1) * 0.70)
                out.append(Element(point: cell.point, shape: .dash(length: length, angle: angle), stop: stop, opacity: opacity))
            }

        case .aurora:
            for cell in cells {
                let (u, v) = (cell.u, cell.v)
                let curtain = 0.50
                    + 0.32 * sin(u * 5.8 - t * 0.24 + sin(v * 3.0 + t * 0.14) * 1.15)
                    + 0.18 * cos(u * 11.4 + v * 2.4 - t * 0.18)
                let verticalShimmer = 0.72 + 0.28 * sin(v * .pi * 1.15 + u * 2.4 - t * 0.12)
                let base = max(0, curtain * 1.38 - 0.18) * verticalShimmer * (0.42 + 0.78 * cell.reach) * cell.weight
                let d = min(1, base + interactionBoost(at: cell.point, weight: cell.weight))
                guard d >= 0.06 else { continue }
                let height = CGFloat(6.5 + d * 13.5)
                let stop = min(3, Int(d * 3.99))
                let opacity = min(NumericField.maxAlpha, 0.16 + pow(d, 1.0) * 0.72)
                out.append(Element(point: cell.point, shape: .bar(width: 2.0, height: height), stop: stop, opacity: opacity))
            }

        case .starfield:
            let cIn: CGFloat = compact ? 10 : NumericField.clearIn
            let cornerR: CGFloat = compact ? 10 : 16
            for cell in cells {
                // Organic sparse subset (~44% of cells) with deterministic sub-cell jitter.
                guard cell.hash > 0.56 else { continue }
                let jx = CGFloat((Double(NumericField.cellHash(cell.gx + 17, cell.gy)) / 65535.0 - 0.5) * Double(spacing.width) * 0.76)
                let jy = CGFloat((Double(NumericField.cellHash(cell.gx, cell.gy + 31)) / 65535.0 - 0.5) * Double(spacing.height) * 0.76)
                let pt = CGPoint(x: cell.point.x + jx, y: cell.point.y + jy)
                guard NumericField.signedDistance(pt.x, pt.y, to: clear, radius: cornerR) >= cIn else { continue }
                let twinkle = 0.48 + 0.52 * sin(t * (0.75 + cell.hash * 1.1) + cell.hash * 47.0)
                let cluster = 0.62 + 0.38 * sin(cell.u * 4.5 + cell.v * 3.5 - t * 0.10)
                let base = twinkle * cluster * (0.46 + 0.74 * cell.reach) * cell.weight
                let d = min(1, base + interactionBoost(at: pt, weight: cell.weight))
                guard d >= 0.08 else { continue }
                let radius = CGFloat(0.85 + d * 1.35)
                let glint = d > 0.62 && cell.hash > 0.84
                let stop = min(3, Int(d * 3.99))
                let opacity = min(NumericField.maxAlpha, 0.18 + pow(d, 1.05) * 0.76)
                out.append(Element(point: pt, shape: .star(radius: radius, glint: glint), stop: stop, opacity: opacity))
            }

        case .rain:
            for cell in cells {
                // Per-column coherent downward rain streaks.
                let colSpeed = 1.6 + cell.colHash * 2.2
                let period = 16.0 + Double(Int(cell.colHash * 10.0))
                let rawHead = (t * colSpeed + cell.colHash * 83.0).truncatingRemainder(dividingBy: period)
                let headRow = rawHead < 0 ? rawHead + period : rawHead
                var distBehind = headRow - Double(cell.gy).truncatingRemainder(dividingBy: period)
                if distBehind < 0 { distBehind += period }
                let trailLen = 7.5
                var trail = 0.0
                if distBehind < trailLen {
                    trail = pow(1.0 - distBehind / trailLen, 1.6)
                }
                let head = distBehind < 1.05
                let base = trail * (0.35 + 0.85 * cell.reach) * cell.weight
                let d = min(1, base + interactionBoost(at: cell.point, weight: cell.weight))
                guard d >= 0.08 else { continue }
                let length = CGFloat(head ? 6.5 : 3.2 + d * 5.2)
                let stop = head ? 3 : min(3, Int(d * 3.5))
                let opacity = min(NumericField.maxAlpha, 0.12 + pow(d, 1.05) * 0.76)
                out.append(Element(point: cell.point, shape: .drop(length: length, head: head), stop: stop, opacity: opacity))
            }

        case .numeric, .none:
            break
        }
        return out
    }
}
