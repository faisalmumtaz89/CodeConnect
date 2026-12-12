import XCTest

@testable import CodeConnectKit

/// A folded run's sentence ("searched once", ", 1 failed" apart from it) and the window an opened run lists its calls
/// in: the latest few, with "Show all N calls" above them (`ConversationRows`, `SessionWords.run`).
final class ToolRunWindowTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func tool(_ id: String, _ category: ToolItem.Category = .read, _ status: ToolStatus = .succeeded)
        -> TimelineItem.Content
    {
        .tool(ToolItem(toolUseID: id, name: "x", argument: "/w/\(id)", status: status, durationMS: nil, input: nil,
            output: "x", isTruncated: false, category: category))
    }

    private func items(_ contents: [TimelineItem.Content]) -> [TimelineItem] {
        contents.enumerated().map { index, content in
            TimelineItem(id: "e\(index)", seq: UInt64(index + 1), date: t0.addingTimeInterval(Double(index)), content: content)
        }
    }

    private func reads(_ count: Int) -> [TimelineItem.Content] { (0..<count).map { tool("c\($0)") } }

    private func words(_ categories: [ToolItem.Category], live: Bool = false) -> String {
        SessionWords.run(categories.map { category in
            guard case .tool(let item) = tool("t", category) else { fatalError() }
            return item
        }, live: live)
    }

    private func fold(
        _ folding: inout ConversationRows.Folding, _ contents: [TimelineItem.Content], latest: Int? = 5,
        turnRunning: Bool = false, callOpen: @escaping (String) -> Bool = { _ in false }
    ) -> ConversationRows.Folding.Folded {
        let items = items(contents)
        return folding.fold(
            items, places: TimelineItem.places(items), turnRunning: turnRunning, latest: latest, callOpen: callOpen)
    }

    private func runRow(_ folded: ConversationRows.Folding.Folded) throws -> ConversationRows.ToolRun {
        let runs = folded.rows.compactMap { row -> ConversationRows.ToolRun? in
            if case .run(let run) = row { return run } else { return nil }
        }
        return try XCTUnwrap(runs.first)
    }

    // MARK: The sentence

    func testTheBoardsSentences() {
        XCTAssertEqual(
            words([.read, .read, .read, .read, .read, .search, .command, .edit], live: true),
            "Reading 5 files, searching once, running 1 command, and editing 1 file")
        XCTAssertEqual(
            words(Array(repeating: .read, count: 9) + [.search, .search] + Array(repeating: .command, count: 3)
                + Array(repeating: .edit, count: 5)),
            "Read 9 files, searched 2 times, ran 3 commands, and edited 5 files")
    }

    func testOneSearchReadsOnceAndMoreReadTimes() {
        XCTAssertEqual(words([.search, .read]), "Searched once and read 1 file")
        XCTAssertEqual(words([.read, .search], live: true), "Reading 1 file and searching once")
        XCTAssertEqual(words([.search, .search, .search]), "Searched 3 times")
        XCTAssertEqual(words([.search, .search], live: true), "Searching 2 times")
    }

    func testTheOtherKindsKeepTheirWords() {
        XCTAssertEqual(words([.web, .mcp, .agent]), "Searched the web 1 time, used 1 integration, and ran 1 agent")
        XCTAssertEqual(words([.plan, .plan, .other, .list]), "Updated the plan 2 times, used 1 tool, and listed 1 directory")
    }

    func testFailedWordsStandApartFromTheSentenceAndCountDeniedNotInterrupted() throws {
        var folding = ConversationRows.Folding()
        let none = try runRow(fold(&folding, [tool("a"), tool("b", .read, .interrupted), tool("c", .read, .unresolved)]))
        XCTAssertNil(none.failedWords)
        XCTAssertEqual(none.words, "Read 3 files")
        let one = try runRow(fold(&folding, [tool("a"), tool("b", .command, .failed)]))
        XCTAssertEqual(one.failedWords, "1 failed")
        XCTAssertEqual(one.words, "Read 1 file and ran 1 command")
        let two = try runRow(fold(&folding, [tool("a", .read, .denied), tool("b", .command, .failed), tool("c")]))
        XCTAssertEqual(two.failedWords, "2 failed")
    }

    // MARK: The window

    func testAnOpenRunListsItsLatestFiveWithShowAllAbove() throws {
        var folding = ConversationRows.Folding()
        _ = fold(&folding, reads(19))
        folding.toggle("fold.tool.c0")
        let folded = fold(&folding, reads(19))
        XCTAssertEqual(folded.rows.map(\.place), ["fold.tool.c0"] + (14..<19).map { "tool.c\($0)" })
        let run = try runRow(folded)
        XCTAssertEqual(run.calls, 19)
        XCTAssertEqual(run.hidden, 14)
        XCTAssertFalse(run.isShowingAll)
        XCTAssertEqual(run.windowWords, "Show all 19 calls")
        XCTAssertEqual(run.tools.count, 19)
    }

    func testShowAllListsEveryCallAndOffersShowFewerInTheSamePlace() throws {
        var folding = ConversationRows.Folding()
        _ = fold(&folding, reads(19))
        folding.toggle("fold.tool.c0")
        folding.toggleAll("fold.tool.c0")
        let all = fold(&folding, reads(19))
        XCTAssertEqual(all.rows.map(\.place), ["fold.tool.c0"] + (0..<19).map { "tool.c\($0)" })
        let run = try runRow(all)
        XCTAssertEqual(run.hidden, 0)
        XCTAssertTrue(run.isShowingAll)
        XCTAssertEqual(run.windowWords, "Show fewer")
        folding.toggleAll("fold.tool.c0")
        XCTAssertEqual(fold(&folding, reads(19)).rows.count, 6)
    }

    func testFiveOrFewerCallsJustOpen() throws {
        var folding = ConversationRows.Folding()
        _ = fold(&folding, reads(5))
        folding.toggle("fold.tool.c0")
        let folded = fold(&folding, reads(5))
        XCTAssertEqual(folded.rows.map(\.place), ["fold.tool.c0"] + (0..<5).map { "tool.c\($0)" })
        let run = try runRow(folded)
        XCTAssertEqual(run.hidden, 0)
        XCTAssertNil(run.windowWords)
        folding.toggleAll("fold.tool.c0")
        XCTAssertNil(try runRow(fold(&folding, reads(5))).windowWords)
    }

    func testAClosedRunHasNoWindowAndClosingResetsToFive() throws {
        var folding = ConversationRows.Folding()
        let closed = try runRow(fold(&folding, reads(19)))
        XCTAssertEqual(closed.hidden, 0)
        XCTAssertNil(closed.windowWords)
        folding.toggle("fold.tool.c0")
        folding.toggleAll("fold.tool.c0")
        XCTAssertTrue(try runRow(fold(&folding, reads(19))).isShowingAll)
        folding.toggle("fold.tool.c0")
        XCTAssertFalse(try runRow(fold(&folding, reads(19))).isOpen)
        folding.toggle("fold.tool.c0")
        let reopened = try runRow(fold(&folding, reads(19)))
        XCTAssertEqual(reopened.hidden, 14, "closing reset the window to the latest five")
        XCTAssertFalse(reopened.isShowingAll)
    }

    func testNoWindowAsksForEveryCall() throws {
        var folding = ConversationRows.Folding()
        _ = fold(&folding, reads(19), latest: nil)
        folding.toggle("fold.tool.c0")
        let folded = fold(&folding, reads(19), latest: nil)
        XCTAssertEqual(folded.rows.count, 20)
        XCTAssertNil(try runRow(folded).windowWords)
    }

    func testALiveRunsWindowFollowsItsLatestCalls() throws {
        var folding = ConversationRows.Folding()
        _ = fold(&folding, reads(8), turnRunning: true)
        folding.toggle("fold.tool.c0")
        XCTAssertEqual(
            fold(&folding, reads(8), turnRunning: true).rows.map(\.place),
            ["fold.tool.c0", "tool.c3", "tool.c4", "tool.c5", "tool.c6", "tool.c7"])
        let grown = fold(&folding, reads(9), turnRunning: true)
        XCTAssertEqual(grown.rows.map(\.place), ["fold.tool.c0", "tool.c4", "tool.c5", "tool.c6", "tool.c7", "tool.c8"])
        let run = try runRow(grown)
        XCTAssertTrue(run.isLive)
        XCTAssertEqual(run.windowWords, "Show all 9 calls")
        XCTAssertEqual(run.words, "Reading 9 files")
    }

    func testACallTheReaderOpenedThatTheWindowWouldHideMakesTheRunShowAll() throws {
        var folding = ConversationRows.Folding()
        _ = fold(&folding, reads(5))
        folding.toggle("fold.tool.c0")
        _ = fold(&folding, reads(5))
        let grown = fold(&folding, reads(6), callOpen: { $0 == "tool.c0" })
        XCTAssertEqual(grown.rows.count, 7, "the call being read stays on screen")
        XCTAssertTrue(try runRow(grown).isShowingAll)
        let later = fold(&folding, reads(6))
        XCTAssertTrue(try runRow(later).isShowingAll, "and stays so once it is no longer reported")
        XCTAssertEqual(fold(&folding, reads(6), callOpen: { $0 == "tool.c5" }).rows.count, 7)
    }

    func testAnOpenCallInAClosedRunDoesNotOpenIt() throws {
        var folding = ConversationRows.Folding()
        _ = fold(&folding, reads(8))
        let folded = fold(&folding, reads(8), callOpen: { $0 == "tool.c0" })
        XCTAssertEqual(folded.rows.map(\.place), ["fold.tool.c0"])
    }

    func testTheWindowKeepsTheRunsIdentityAndRenames() throws {
        var folding = ConversationRows.Folding()
        let early = Array(reads(8).dropFirst())
        _ = fold(&folding, early)
        folding.toggle("fold.tool.c1")
        folding.toggleAll("fold.tool.c1")
        let paged = fold(&folding, reads(8))
        XCTAssertEqual(paged.renamed["fold.tool.c1"], "fold.tool.c0")
        XCTAssertEqual(paged.renamed["tool.c7"], "fold.tool.c0", "a call the window hides stands for its run")
        XCTAssertEqual(folding.open, ["fold.tool.c0"])
        XCTAssertEqual(paged.rows.count, 9, "showing all follows the run to its new place")
        XCTAssertTrue(try runRow(paged).isShowingAll)
    }
}
