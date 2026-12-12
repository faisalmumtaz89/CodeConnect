import CoreGraphics

/// The Mac conversation column's geometry, kept by the app: its rows top to bottom (the Earlier row, the timeline's
/// rows by `TimelineItem.places`, the tail), each row's height, the pane's height and where its top stands in the
/// column (`origin`, flipped). Every height and every change of rows goes through `apply`, which keeps the reader's place
/// in the same call: a reader following the newest rows stays at the end; any other keeps the first timeline row on
/// screen that the change keeps exactly where its top was; with none kept, the end. Whether the reader follows is
/// theirs, kept here (`following`): it is set when they reach the end and cleared only when they move up out of it or
/// open a row to read it, never by rows landing. The reader's own scroll is the other way the origin moves
/// (`scrolled`). Nothing here reads the screen: the table is told what this decided.
public struct MacColumnLayout: Sendable, Equatable {
    public struct Row: Sendable, Hashable {
        public let place: String
        public let height: CGFloat
        /// A timeline row, which can keep the reader's place; the Earlier row and the tail never do.
        public let isTimeline: Bool

        public init(place: String, height: CGFloat, isTimeline: Bool = true) {
            self.place = place
            self.height = height
            self.isTimeline = isTimeline
        }
    }

    /// A change to the column: its rows set anew (inserted, removed, reordered), rows' new heights by place, or the
    /// pane's new height. A row the change brings takes the height it carries. `renamed`: rows that stand on as a row
    /// of another place (a folded run whose first call changed, a call folded into a run), new place by old.
    public struct Change: Sendable {
        public var rows: [Row]?
        public var heights: [String: CGFloat]
        public var pane: CGFloat?
        public var renamed: [String: String]

        public init(
            rows: [Row]? = nil, heights: [String: CGFloat] = [:], pane: CGFloat? = nil, renamed: [String: String] = [:]
        ) {
            self.rows = rows
            self.heights = heights
            self.pane = pane
            self.renamed = renamed
        }
    }

    /// What `apply` moved: the origin and the column's height. The follow takes them out of its next reading, so it
    /// reads only the reader's own move.
    public struct Moved: Sendable, Equatable {
        public let dy: CGFloat
        public let grown: CGFloat

        public init(dy: CGFloat, grown: CGFloat) {
            self.dy = dy
            self.grown = grown
        }
    }

    /// What a table is told when its rows go from the places `old` to `new`: the rows after their common head and
    /// before their common tail, removed, and the rows that stand in their place, inserted (indices in `old` and `new`).
    /// Nil when the places are the same. A page above, a row below, a fold opening or closing and a call landing in the
    /// middle are each one such edit.
    public static func replacement(from old: [String], to new: [String]) -> (removed: Range<Int>, inserted: Range<Int>)? {
        guard old != new else { return nil }
        let shortest = min(old.count, new.count)
        var head = 0
        while head < shortest, old[head] == new[head] { head += 1 }
        var tail = 0
        while tail < shortest - head, old[old.count - 1 - tail] == new[new.count - 1 - tail] { tail += 1 }
        return (head..<(old.count - tail), head..<(new.count - tail))
    }

    /// Within this of the end, the reader has reached the end.
    public static let endSlack: CGFloat = 32

    public private(set) var rows: [Row]
    public private(set) var origin: CGFloat
    public private(set) var pane: CGFloat
    /// The reader follows the newest rows: `apply` keeps the column at its end.
    public private(set) var following = false
    /// Blank space above a short conversation when the reader chose a row. Keep it while new rows land below.
    public private(set) var heldSpace: CGFloat = 0

    public init(rows: [Row], origin: CGFloat, pane: CGFloat) {
        self.rows = rows
        self.pane = pane
        self.origin = 0
        self.origin = clamped(origin)
        following = isAtEnd
    }

    /// The column's height: its rows' heights summed.
    public var height: CGFloat { rows.reduce(heldSpace) { $0 + $1.height } }

    public var isAtEnd: Bool { height - (origin + pane) <= Self.endSlack }

    public func minY(of place: String) -> CGFloat? {
        var y = heldSpace
        for row in rows {
            if row.place == place { return y }
            y += row.height
        }
        return nil
    }

    /// The reader moved the column themselves (a trackpad, keys, the scroller, VoiceOver): reaching the end follows; moving
    /// up out of it stops following; any other move keeps what was.
    public mutating func scrolled(to y: CGFloat) {
        let was = origin
        origin = clamped(y)
        if isAtEnd {
            following = true
        } else if origin < was {
            following = false
        }
    }

    /// The reader opened a row to read it (a tool's output, a card's full input or all its files): their row is kept
    /// as it grows, and rows landing below do not pull them down.
    public mutating func left() {
        heldSpace += max(0, pane - height)
        following = false
    }

    /// Makes `change` and keeps the reader's place in the same step (the end while following, else the first row on
    /// screen); returns what moved. A change that leaves the column at its end has the reader follow from there.
    @discardableResult
    public mutating func apply(_ change: Change) -> Moved {
        let before = (origin: origin, height: height)
        let anchor = following
            ? nil : firstOnScreen(keptBy: change.rows.map { Set($0.map(\.place)) }, renamed: change.renamed)
        var next = change.rows ?? rows
        if !change.heights.isEmpty {
            next = next.map { row in
                change.heights[row.place].map { Row(place: row.place, height: $0, isTimeline: row.isTimeline) } ?? row
            }
        }
        if following || anchor == nil { heldSpace = 0 }
        rows = next
        if let newPane = change.pane { pane = newPane }
        if let anchor, let newMinY = minY(of: anchor.place) {
            origin = clamped(before.origin + newMinY - anchor.minY)
        } else {
            origin = clamped(height - pane)
        }
        if isAtEnd { following = true }
        return Moved(dy: origin - before.origin, grown: height - before.height)
    }

    /// The first timeline row on screen (its foot below the pane's top, its top above the pane's foot) whose place
    /// `kept` keeps; any, when the change keeps every row. With none kept, the first renamed one, by its new place.
    private func firstOnScreen(keptBy kept: Set<String>?, renamed: [String: String] = [:]) -> (place: String, minY: CGFloat)? {
        var y = heldSpace
        var moved: (place: String, minY: CGFloat)?
        for row in rows {
            defer { y += row.height }
            guard row.isTimeline, y + row.height > origin, y < origin + pane else { continue }
            if kept?.contains(row.place) ?? true { return (row.place, y) }
            if moved == nil, let place = renamed[row.place], kept?.contains(place) ?? true { moved = (place, y) }
        }
        return moved
    }

    private func clamped(_ y: CGFloat) -> CGFloat {
        min(max(y, 0), max(0, height - pane))
    }
}
