import XCTest

@testable import CodeConnectKit

/// The boards' scenes (`ToolCallBoards`) read what the boards print wherever a rule has an exact source, and show the
/// empty slot where it has none.
final class ToolCallBoardsTests: XCTestCase {
    private let minus = "\u{2212}"

    func testEveryKindOfCallReadsAsBoardOnePrintsIt() {
        let costs: [(verb: String, cost: String?)] = [
            ("Read", "214 lines"), ("Searched", nil), ("Listed", nil), ("Ran", "4.2s"), ("Edited", "+4 \(minus)2"),
            ("Created", "+48"), ("Searched the web", nil), ("Fetched", nil), ("Used", "1.1s"),
            ("Ran a subagent", "14 calls"), ("Updated the plan", nil),
        ]
        XCTAssertEqual(ToolCallBoards.kinds.count, costs.count)
        for (tool, expected) in zip(ToolCallBoards.kinds, costs) {
            let line = ToolLine(tool)
            XCTAssertEqual(line.verb, expected.verb)
            XCTAssertEqual(line.cost, expected.cost, expected.verb)
        }
        XCTAssertEqual(Set(ToolCallBoards.kinds.map { ToolLine($0).kind }.map(String.init(describing:))).count, 11)
    }

    func testTheChangeCountsAreSeparateWords() {
        let edit = ToolLine(ToolCallBoards.edited)
        XCTAssertEqual(edit.addedWords, "+4")
        XCTAssertEqual(edit.removedWords, "\(minus)2")
        let create = ToolLine(ToolCallBoards.kinds[5])
        XCTAssertEqual(create.addedWords, "+48")
        XCTAssertNil(create.removedWords)
        XCTAssertNil(ToolLine(ToolCallBoards.kinds[0]).addedWords)
        let large = ToolLine(ToolCallBoards.largeDiff)
        XCTAssertEqual([large.addedWords, large.removedWords], ["+412", "\(minus)126"])
    }

    func testEveryStateReadsAsBoardOnePrintsIt() {
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        let states = ToolCallBoards.states(now: now)
        let lines = states.map { ToolLine($0.tool) }
        XCTAssertEqual(lines.map(\.verb), ["Running", "Ran", "Ran", "Ran", "Wanted to run", "Ran"])
        XCTAssertEqual(lines.map(\.edge), [nil, "2.3s", "Failed \u{00B7} 2.3s", "Stopped \u{00B7} 4.1s", "Denied", "No result"])
        XCTAssertEqual(lines[2].stateWord, "Failed")
        XCTAssertEqual(lines[2].time, "2.3s")
        guard case .running(let since?) = lines[0].state else { return XCTFail("running with its start") }
        XCTAssertEqual(ToolLine.timer(since: since, now: now), "0:04")
    }

    func testTheNineteenCallsFoldToTheBoardsSentenceAndOpenToTheirLatestFive() {
        let items = ToolCallBoards.nineteen
        var folding = ConversationRows.Folding()
        let places = TimelineItem.places(items)
        var rows = folding.fold(items, places: places, latest: 5).rows
        guard case .run(let closed) = rows[0] else { return XCTFail("one row") }
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(closed.words, "Read 9 files, searched 2 times, edited 5 files, and ran 3 commands")
        XCTAssertEqual(closed.failedWords, "1 failed")
        XCTAssertEqual(closed.spoken, "Read 9 files, searched 2 times, edited 5 files, and ran 3 commands, 1 failed")
        folding.toggle(closed.place)
        rows = folding.fold(items, places: places, latest: 5).rows
        XCTAssertEqual(rows.count, 7)
        guard case .window(let window) = rows[1] else { return XCTFail("the window row") }
        XCTAssertEqual(window.words, "Show all 19 calls")
        folding.toggleAll(closed.place)
        rows = folding.fold(items, places: places, latest: 5).rows
        XCTAssertEqual(rows.count, 21)
    }

    func testTheSettledConversationHasTwentyTwoCallsInThreeRows() {
        let items = ToolCallBoards.settled
        let rows = {
            var folding = ConversationRows.Folding()
            return folding.fold(items, places: TimelineItem.places(items), latest: 5).rows
        }()
        let runs = rows.compactMap { row -> ConversationRows.ToolRun? in
            if case .run(let run) = row { return run }
            return nil
        }
        XCTAssertEqual(runs.map(\.words), [
            "Read 1 file and searched once",
            "Read 9 files, searched 2 times, edited 5 files, and ran 3 commands",
        ])
        let alone = rows.compactMap { row -> ToolLine? in
            if case .item(let item, _) = row, case .tool(let tool) = item.content { return ToolLine(tool) }
            return nil
        }
        XCTAssertEqual(alone.count, 1)
        XCTAssertEqual(alone[0].verb, "Ran")
        XCTAssertEqual(alone[0].edge, "Allowed \u{00B7} 0.2s")
        XCTAssertEqual(runs.map(\.calls).reduce(alone.count, +), 22)
    }

    func testTheLiveCallsSayTheirSentenceInThePresentTenseAndNameTheLatest() {
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        let items = ToolCallBoards.eightCalls(now: now, live: true)
        var folding = ConversationRows.Folding()
        let rows = folding.fold(items, places: TimelineItem.places(items), turnRunning: true, latest: 5).rows
        guard case .run(let run) = rows[0] else { return XCTFail("one row") }
        XCTAssertTrue(run.isLive)
        XCTAssertEqual(run.words, "Reading 5 files, searching once, editing 1 file, and running 1 command")
        XCTAssertEqual(run.since.map { ToolLine.timer(since: $0, now: now) }, "1:12")
        guard let last = run.tools.last else { return XCTFail("calls") }
        let line = ToolLine(last)
        XCTAssertEqual(line.named, "swift build")
        guard case .running(let since?) = line.state else { return XCTFail("running") }
        XCTAssertEqual(ToolLine.timer(since: since, now: now), "0:07")
    }

    func testTheHundredAndThreeCallsFoldToOneSentence() {
        let items = ToolCallBoards.hundredAndThree
        var folding = ConversationRows.Folding()
        let rows = folding.fold(items, places: TimelineItem.places(items), latest: 5).rows
        XCTAssertEqual(rows.count, 1)
        guard case .run(let run) = rows[0] else { return XCTFail("one row") }
        XCTAssertEqual(run.calls, 103)
        XCTAssertEqual(run.words, "Read 64 files, searched 18 times, ran 12 commands, and edited 9 files")
        XCTAssertNil(run.failedWords)
    }

    func testAnApprovalEndsTheRunBeforeIt() {
        let items = ToolCallBoards.approvalBetween(now: .now)
        var folding = ConversationRows.Folding()
        let rows = folding.fold(items, places: TimelineItem.places(items), latest: 5).rows
        XCTAssertEqual(rows.count, 2)
        guard case .run(let run) = rows[0] else { return XCTFail("the reads") }
        XCTAssertEqual(run.words, "Read 3 files")
    }

    func testANamedTargetIsOneLineOfWords() {
        let named = ToolCallBoards.kinds.map { ToolLine($0).named }
        XCTAssertEqual(named[0], "SidebarView.swift")
        XCTAssertEqual(named[1], "ProjectGroup in Sources/")
        XCTAssertEqual(named[8], "Linear \u{00B7} create_issue")
        XCTAssertNil(named[10])
    }

    func testTheEdgeCasesAreFiveLines() {
        XCTAssertEqual(ToolCallBoards.edgeCases.map { ToolLine($0).verb }, ["Read", "Ran", "Edited", "Read", "Read"])
    }

    func testTheDisclosureWordsAreOneSource() {
        XCTAssertEqual(SessionWords.disclosure(open: false), "Collapsed")
        XCTAssertEqual(SessionWords.disclosure(open: true), "Open")
    }
}
