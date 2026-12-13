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
            ("Ran a subagent", "14 calls"), ("Updated the plan", "3 of 5 done"),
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
        XCTAssertEqual(closed.words, "Read 9 files, searched 2 times, ran 3 commands, and edited 5 files")
        XCTAssertEqual(closed.failedWords, "1 failed")
        XCTAssertEqual(closed.spoken, "Read 9 files, searched 2 times, ran 3 commands, and edited 5 files, 1 failed")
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
            "Read 9 files, searched 2 times, ran 3 commands, and edited 5 files",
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
        XCTAssertEqual(run.words, "Reading 5 files, searching once, running 1 command, and editing 1 file")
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

    // MARK: Board 2: opened calls

    private func lines(_ detail: ToolDetail) -> [String] { detail.all.map(\.text) }

    func testTheOpenedEditIsTheBoardsDiffNumberedFromTheNewFile() {
        let detail = ToolDetail(ToolCallBoards.edited)
        XCTAssertEqual(detail.all.map(\.kind), [.context, .removed, .added, .added, .context, .removed, .added, .added])
        XCTAssertEqual(detail.all.map(\.number), [41, nil, 42, 43, 44, nil, 45, 46])
        XCTAssertEqual(lines(detail), [
            "    var body: some View {", "        List(sessions) { row in", "        List(groups) { group in",
            "            Section { rows(group) }", "                .listRowInsets(.init())", "        }.padding(.top, 4)",
            "        }.padding(.top, 2)", "        .animation(.snappy, value: groups)",
        ])
        XCTAssertEqual(detail.footer, "Sources/Sidebar/")
        XCTAssertNil(detail.remaining)
        XCTAssertNotNil(detail.rawInput)
    }

    func testTheOpenedCreateDrawsItsFirstFortyOfFortyEightLines() {
        let detail = ToolDetail(ToolCallBoards.opened[1])
        XCTAssertEqual(detail.all.count, 48)
        XCTAssertEqual(lines(detail).prefix(4), ["import Foundation", "", "struct ProjectGroup: Identifiable, Equatable {", "    let id: String"])
        XCTAssertEqual(detail.all.prefix(4).map(\.number), [1, 2, 3, 4])
        XCTAssertEqual(detail.body.count, 40)
        XCTAssertEqual(detail.showMore, "Show 8 more lines")
        XCTAssertEqual(detail.footer, "Sources/Model/ \u{00B7} new file")
    }

    func testTheOpenedCommandShowsItsLineItsOutputAndItsExit() {
        let detail = ToolDetail(ToolCallBoards.opened[2])
        XCTAssertEqual(detail.all.map(\.kind), [.command, .plain, .plain])
        XCTAssertEqual(lines(detail), [
            "swift test --filter SidebarTests", "Test Suite 'SidebarTests' passed.",
            "  Executed 18 tests, with 0 failures in 3.912s",
        ])
        XCTAssertEqual(detail.footer, "exit 0")
    }

    func testTheOpenedReadShowsItsFirstLinesNumbered() {
        let detail = ToolDetail(ToolCallBoards.opened[3])
        XCTAssertEqual(detail.all.map(\.number), [1, 2, 3, 4, 5])
        XCTAssertEqual(lines(detail), [
            "import SwiftUI", "", "struct SidebarView: View {", "    @Environment(Store.self) var store",
            "    var groups: [ProjectGroup]",
        ])
        XCTAssertEqual(detail.footer, "Sources/Sidebar/")
    }

    func testTheOpenedSearchShowsItsMatchesAndWhereItSearched() {
        let detail = ToolDetail(ToolCallBoards.opened[4])
        XCTAssertEqual(detail.all.count, 3)
        XCTAssertTrue(lines(detail)[0].hasPrefix("Sidebar/SidebarView.swift:5:"))
        XCTAssertEqual(detail.footer, "in Sources/", "board 2's footer, where the phone's line leaves the folder out")
    }

    func testTheOpenedWebSearchShowsTitlesAndAddresses() {
        let detail = ToolDetail(ToolCallBoards.opened[5])
        XCTAssertEqual(detail.all.map(\.kind), [.heading, .link, .heading, .link])
        XCTAssertEqual(lines(detail), [
            "List section spacing \u{00B7} Apple Developer", "developer.apple.com/documentation/swiftui/list",
            "Tighter List rows in iOS 18", "swiftbysundell.com/articles/swiftui-list-styling",
        ])
        XCTAssertNil(detail.footer)
    }

    func testTheOpenedFetchShowsItsTextWithNoTitleExcerptOrStatus() {
        let detail = ToolDetail(ToolCallBoards.openedOthers[0])
        XCTAssertEqual(detail.all.map(\.kind), [.plain, .plain])
        XCTAssertNil(detail.footer, "no status is sent")
    }

    func testTheOpenedMcpShowsItsRequestThenItsResult() {
        let detail = ToolDetail(ToolCallBoards.openedOthers[1])
        XCTAssertEqual(detail.all.filter { $0.kind == .heading }.map(\.text), ["Request", "Result"])
        XCTAssertEqual(
            detail.all.map(\.text),
            ["Request", "{ \"team\": \"MAC\", \"title\": \"Sidebar groups jump on reorder\" }", "Result",
                "Created MAC-412 \u{00B7} Sidebar groups jump on reorder"],
            "the request is one line of compact JSON, as board 2 prints it")
        XCTAssertEqual(detail.all.last?.text, "Created MAC-412 \u{00B7} Sidebar groups jump on reorder")
        XCTAssertEqual(detail.rawInput, "{\n  \"team\": \"MAC\",\n  \"title\": \"Sidebar groups jump on reorder\"\n}")
    }

    func testTheOpenedSubagentShowsItsAnswerAndItsTimeInTheFooter() {
        let detail = ToolDetail(ToolCallBoards.openedOthers[2])
        XCTAssertEqual(lines(detail), [
            "All six panes match screens 37\u{2013}41 except Folders: its empty state is missing. I listed the three strings it needs."
        ])
        XCTAssertEqual(detail.time, "1m 12s")
        XCTAssertEqual(ToolLine(ToolCallBoards.openedOthers[2]).cost, "14 calls")
    }

    func testTheOpenedFailureShowsItsErrorAndItsExitWithoutItsCommand() {
        let tool = ToolCallBoards.openedOthers[4]
        let detail = ToolDetail(tool)
        XCTAssertEqual(ToolLine(tool).state, .failed)
        XCTAssertEqual(detail.all.map(\.kind), [.plain, .plain, .plain])
        XCTAssertEqual(lines(detail)[0], "FAIL  src/sidebar.test.ts")
        XCTAssertEqual(detail.footer, "exit 1")
    }

    func testTheFiveHundredAndThirtyEightLineDiffStopsAtFortyAndKeepsTheRest() {
        let detail = ToolDetail(ToolCallBoards.largeDiff)
        XCTAssertEqual(detail.all.count, 538)
        XCTAssertEqual(detail.all.filter { $0.kind == .added }.count, 412)
        XCTAssertEqual(detail.all.filter { $0.kind == .removed }.count, 126)
        XCTAssertEqual(detail.body.count, 40)
        XCTAssertEqual(detail.showMore, "Show 498 more lines")
        XCTAssertEqual(detail.all[0].text, "        List(sessions) { row in")
        XCTAssertEqual(detail.all.first { $0.number != nil }?.number, 41)
    }

    func testTheSettledConversationOpensTheBoardsEditAndFailure() {
        let calls = ToolCallBoards.settled.compactMap { item -> ToolItem? in
            if case .tool(let tool) = item.content { return tool }
            return nil
        }
        let edit = calls.first { $0.toolUseID == "n-16" }!
        XCTAssertEqual(ToolDetail(edit).all.map(\.number), [41, nil, 42, 43, 44, nil, 45, 46])
        let failure = ToolDetail(calls.first { $0.toolUseID == "n-17" }!)
        XCTAssertEqual(failure.footer, "exit 1")
        XCTAssertEqual(failure.all.count, 2)
    }

    func testOnlyACallThatBeganJustNowIsArriving() {
        let now = Date()
        var call = ToolCallBoards.states(now: now)[0].tool
        call.startedAt = now.addingTimeInterval(-0.5)
        XCTAssertTrue(ToolLine(call).isArriving(now: now), "running, begun half a second ago")
        call.startedAt = now.addingTimeInterval(-4.4)
        XCTAssertFalse(ToolLine(call).isArriving(now: now), "running, begun 4 seconds ago: already on screen")
        XCTAssertFalse(ToolLine(ToolCallBoards.edited).isArriving(now: now), "settled when it came")
    }
}
