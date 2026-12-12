import XCTest

@testable import CodeConnectKit

/// The Mac column keeps the reader's place through every change a fold makes: a group opening or closing, Show all
/// listing calls above the reader, calls landing in or leaving the middle of the column, a group taller than the pane.
final class MacColumnAnchoringTests: XCTestCase {
    // MARK: The table's edit

    func testRowEditsAreTheRowsBetweenTheCommonHeadAndTail() {
        let same = ["earlier", "a", "b", "tail"]
        XCTAssertNil(MacColumnLayout.replacement(from: same, to: same))
        let appended = MacColumnLayout.replacement(from: same, to: ["earlier", "a", "b", "c", "tail"])
        XCTAssertEqual(appended?.removed, 3..<3)
        XCTAssertEqual(appended?.inserted, 3..<4)
        let paged = MacColumnLayout.replacement(from: same, to: ["earlier", "p", "q", "a", "b", "tail"])
        XCTAssertEqual(paged?.removed, 1..<1)
        XCTAssertEqual(paged?.inserted, 1..<3)
        let opened = MacColumnLayout.replacement(
            from: ["earlier", "fold", "tail"], to: ["earlier", "fold", "more", "c1", "c2", "tail"])
        XCTAssertEqual(opened?.removed, 2..<2)
        XCTAssertEqual(opened?.inserted, 2..<5)
        let closed = MacColumnLayout.replacement(
            from: ["earlier", "x", "fold", "more", "c1", "c2", "y", "tail"], to: ["earlier", "x", "fold", "y", "tail"])
        XCTAssertEqual(closed?.removed, 3..<6)
        XCTAssertEqual(closed?.inserted, 3..<3)
        let swapped = MacColumnLayout.replacement(from: same, to: ["earlier", "a", "z", "tail"])
        XCTAssertEqual(swapped?.removed, 2..<3)
        XCTAssertEqual(swapped?.inserted, 2..<3)
        let repeated = MacColumnLayout.replacement(from: ["e", "a", "a2", "tail"], to: ["e", "a", "a2", "a2", "tail"])
        XCTAssertEqual((repeated?.removed.count ?? 0) + (repeated?.inserted.count ?? 0) > 0, true)
    }

    func testApplyingTheEditToTheOldRowsGivesTheNewRows() {
        let cases: [([String], [String])] = [
            (["e", "a", "b", "t"], ["e", "a", "b", "c", "t"]),
            (["e", "a", "b", "t"], ["e", "p", "a", "b", "t"]),
            (["e", "f", "m", "1", "2", "3", "t"], ["e", "f", "t"]),
            (["e", "f", "t"], ["e", "g", "m", "1", "t"]),
            (["e", "a", "t"], ["e", "t"]),
            (["e", "t"], ["e", "a", "b", "t"]),
        ]
        for (old, new) in cases {
            var rows = old
            if let edit = MacColumnLayout.replacement(from: old, to: new) {
                rows.replaceSubrange(edit.removed, with: new[edit.inserted])
            }
            XCTAssertEqual(rows, new)
        }
    }

    // MARK: The reader's place

    /// The column as the Mac builds it: rows from `ConversationRows.Folding`, each a height of its kind, in a
    /// `MacColumnLayout` that takes the fold's renames.
    private struct Column {
        var items: [TimelineItem]
        var folding = ConversationRows.Folding()
        var layout: MacColumnLayout
        var places: [String] = []

        private static func height(_ row: ConversationRows.Row) -> CGFloat {
            switch row {
            case .run: return 38
            case .window: return 22
            case .item(let item, _):
                if case .tool = item.content { return 24 }
                return 60
            }
        }

        private static func layoutRows(_ folded: ConversationRows.Folding.Folded) -> [MacColumnLayout.Row] {
            [.init(place: "earlier", height: 1, isTimeline: false)]
                + folded.rows.map { .init(place: $0.place, height: height($0)) }
                + [.init(place: "tail", height: 1, isTimeline: false)]
        }

        init(_ items: [TimelineItem], pane: CGFloat) {
            self.items = items
            var folding = ConversationRows.Folding()
            let folded = folding.fold(items, places: TimelineItem.places(items), latest: 5)
            self.folding = folding
            layout = MacColumnLayout(rows: Self.layoutRows(folded), origin: 0, pane: pane)
        }

        /// Folds again (`change` first, on the folding the column holds) and applies the new rows with their renames.
        mutating func refold(items next: [TimelineItem]? = nil, _ change: (inout ConversationRows.Folding) -> Void = { _ in }) {
            if let next { items = next }
            change(&folding)
            let folded = folding.fold(items, places: TimelineItem.places(items), latest: 5)
            layout.apply(.init(rows: Self.layoutRows(folded), renamed: folded.renamed))
        }

        /// The reader scrolls until `place`'s top stands `y` below the pane's top.
        mutating func read(_ place: String, at y: CGFloat) {
            layout.scrolled(to: (layout.minY(of: place) ?? 0) - y)
            XCTAssertFalse(layout.following, "the reader is away from the end")
        }

        func screenY(_ place: String) -> CGFloat? { layout.minY(of: place).map { $0 - layout.origin } }
    }

    private let group = "fold.tool.n-1"
    private func call(_ number: Int) -> String { "tool.n-\(number)" }

    /// The settled board's conversation with six more replies after it, so a reader can stand below its group, which
    /// closing leaves a column still taller than the pane.
    private var scene: [TimelineItem] {
        ToolCallBoards.settled + (1...6).map {
            TimelineItem(id: "after-\($0)", seq: UInt64(100 + $0), date: .now, content: .agentMessage("More words"))
        }
    }

    func testOpeningAGroupLeavesTheRowsAroundItWhereTheyAre() {
        var column = Column(scene, pane: 150)
        column.read("settled-middle", at: 40)
        column.refold { $0.toggle(group) }
        XCTAssertEqual(column.screenY("settled-middle"), 40, "a reader above the group")
        column.read("settled-end", at: 10)
        column.refold { $0.toggle(group) }
        XCTAssertEqual(column.screenY("settled-end"), 10, "a reader below the group, which closes above them")
    }

    func testShowAllListsTheOlderCallsAboveTheCallTheReaderIsOn() {
        var column = Column(scene, pane: 300)
        column.refold { $0.toggle(group) }
        column.read(call(17), at: 30)
        column.refold { $0.toggleAll(group) }
        XCTAssertEqual(column.screenY(call(17)), 30, "the call being read stays while fourteen rows land above it")
        XCTAssertNotNil(column.layout.minY(of: call(1)))
        column.refold { $0.toggleAll(group) }
        XCTAssertEqual(column.screenY(call(17)), 30, "and while they leave again")
    }

    func testClosingAGroupLeavesTheReaderOnTheRowsBelowItOrOnItsOwnRow() {
        var column = Column(scene, pane: 300)
        column.refold { $0.toggle(group) }
        column.read(call(17), at: 50)
        column.refold { $0.toggle(group) }
        XCTAssertEqual(column.screenY("settled-end"), 50 + 3 * 24 + 0, "the words below the group stay where they were")
        column.refold { $0.toggle(group) }
        column.read(group, at: 40)
        column.refold { $0.toggle(group) }
        XCTAssertEqual(column.screenY(group), 40, "the row the reader pressed stays under the pointer")
        var inside = Column(scene, pane: 100)
        inside.refold { $0.toggle(group) }
        inside.read(call(15), at: 0)
        inside.refold { $0.toggle(group) }
        XCTAssertEqual(inside.screenY(group), 0, "every row the reader saw is gone: the group's row stands in")
    }

    func testAGroupTallerThanThePaneKeepsTheReaderOnTheirCall() {
        var column = Column(scene, pane: 200)
        column.refold {
            $0.toggle(group)
            $0.toggleAll(group)
        }
        let height = column.layout.rows.filter { $0.place.hasPrefix("tool.n-") }.reduce(0) { $0 + $1.height }
        XCTAssertGreaterThan(height, 200)
        column.read(call(10), at: 70)
        var items = scene
        let end = items.firstIndex { $0.id == "settled-end" }!
        items.insert(
            TimelineItem(
                id: "n-20", seq: 30, date: .now,
                content: .tool(ToolItem(toolUseID: "n-20", name: "Read", argument: "a.swift", status: .succeeded,
                    input: nil, output: nil, isTruncated: false, category: .read))), at: end)
        column.refold(items: items)
        XCTAssertEqual(column.screenY(call(10)), 70, "a call landing below leaves the reader's call where it was")
        XCTAssertEqual(column.layout.rows.filter { $0.place.hasPrefix("tool.n-") }.count, 20)
    }

    func testShowFewerKeepsTheFirstRowItKeepsOnScreen() {
        var column = Column(scene, pane: 300)
        column.refold {
            $0.toggle(group)
            $0.toggleAll(group)
        }
        column.read(call(10), at: 70)
        column.refold { $0.toggleAll(group) }
        XCTAssertEqual(column.screenY(call(15)), 70 + 5 * 24, "the first call kept stands where it stood, the older ones gone")
        column.refold { $0.toggleAll(group) }
        column.read(call(3), at: 150)
        column.refold { $0.toggleAll(group) }
        XCTAssertEqual(column.screenY(call(15)), 150 - 2 * 24, "the Show fewer row, partly on screen, keeps its place, the latest calls after it")
    }

    func testTwoGroupsMergingKeepTheReaderWhereTheirRowWas() {
        let reads = (1...5).map { number in
            TimelineItem(
                id: "r-\(number)", seq: UInt64(number), date: Date(timeIntervalSince1970: Double(number)),
                content: .tool(ToolItem(toolUseID: "r-\(number)", name: "Read", argument: "f\(number)", status: .succeeded,
                    input: nil, output: nil, isTruncated: false, category: .read)))
        }
        let prose = TimelineItem(id: "p", seq: 9, date: .now, content: .agentMessage("Words"))
        let after = (1...3).map { TimelineItem(id: "a-\($0)", seq: UInt64(20 + $0), date: .now, content: .agentMessage("More")) }
        let before = (1...3).map { TimelineItem(id: "b-\($0)", seq: UInt64($0), date: .now, content: .agentMessage("Earlier")) }
        var column = Column(before + Array(reads[0..<2]) + [prose] + Array(reads[2...]) + after, pane: 38)
        column.read("fold.tool.r-3", at: 0)
        column.refold(items: before + reads + after)
        XCTAssertEqual(column.screenY("fold.tool.r-1"), 0, "the later group's row is the merged group's, where it stood")
        var below = Column(before + Array(reads[0..<2]) + [prose] + Array(reads[2...]) + after, pane: 100)
        below.read("fold.tool.r-3", at: 20)
        below.refold(items: before + reads + after)
        XCTAssertEqual(below.screenY("a-1"), 58, "the words below stay where they were")
    }
}
