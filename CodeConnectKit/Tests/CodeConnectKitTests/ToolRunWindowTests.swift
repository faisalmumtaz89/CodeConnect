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

    private func window(_ folded: ConversationRows.Folding.Folded) -> ConversationRows.Window? {
        folded.rows.lazy.compactMap { row -> ConversationRows.Window? in
            if case .window(let window) = row { return window } else { return nil }
        }.first
    }

    /// The places of the calls listed under a run, in order.
    private func listed(_ folded: ConversationRows.Folding.Folded) -> [String] {
        folded.rows.compactMap { row in
            if case .item(_, let place) = row { return place } else { return nil }
        }
    }

    private func calls(_ range: Range<Int>) -> [String] { range.map { "tool.c\($0)" } }

    private let run0 = "fold.tool.c0"
    private let more0 = "more.fold.tool.c0"

    // MARK: The sentence

    func testTheBoardsSentencesSettledAndLiveWithAnEditBeforeTheFirstCommand() {
        let edited = Array(repeating: ToolItem.Category.edit, count: 5)
        let ran = Array(repeating: ToolItem.Category.command, count: 3)
        XCTAssertEqual(
            words(Array(repeating: .read, count: 9) + [.search] + edited + [.search] + ran),
            "Read 9 files, searched 2 times, ran 3 commands, and edited 5 files")
        XCTAssertEqual(
            words([.read, .read, .read, .read, .read, .search, .edit, .command], live: true),
            "Reading 5 files, searching once, running 1 command, and editing 1 file")
        XCTAssertEqual(
            words([.read, .search, .edit, .command]), "Read 1 file, searched once, ran 1 command, and edited 1 file")
    }

    func testTheKindsComeInTheBoardsOrderWhicheverWasUsedFirst() {
        XCTAssertEqual(words([.edit, .command]), "Ran 1 command and edited 1 file")
        XCTAssertEqual(words([.other, .plan, .agent, .mcp, .web, .edit, .command, .list, .search, .read]),
            "Read 1 file, searched once, listed 1 directory, ran 1 command, edited 1 file, searched the web 1 time, "
                + "used 1 integration, ran 1 agent, updated the plan, and used 1 tool")
        XCTAssertEqual(words([.other, .plan, .agent, .mcp, .web, .edit, .command, .list, .search, .read], live: true),
            "Reading 1 file, searching once, listing 1 directory, running 1 command, editing 1 file, "
                + "searching the web 1 time, using 1 integration, running 1 agent, updating the plan, and using 1 tool")
    }

    func testEachKindsClauseForOneAndForMany() {
        let ones: [(ToolItem.Category, String, String)] = [
            (.read, "Read 1 file", "Read 2 files"),
            (.search, "Searched once", "Searched 2 times"),
            (.list, "Listed 1 directory", "Listed 2 directories"),
            (.command, "Ran 1 command", "Ran 2 commands"),
            (.edit, "Edited 1 file", "Edited 2 files"),
            (.web, "Searched the web 1 time", "Searched the web 2 times"),
            (.mcp, "Used 1 integration", "Used 2 integrations"),
            (.agent, "Ran 1 agent", "Ran 2 agents"),
            (.plan, "Updated the plan", "Updated the plan 2 times"),
            (.other, "Used 1 tool", "Used 2 tools"),
        ]
        for (category, one, many) in ones {
            XCTAssertEqual(words([category]), one)
            XCTAssertEqual(words([category, category]), many)
        }
    }

    func testOneSearchReadsOnceAndMoreReadTimes() {
        XCTAssertEqual(words([.search, .read]), "Read 1 file and searched once")
        XCTAssertEqual(words([.read, .search], live: true), "Reading 1 file and searching once")
        XCTAssertEqual(words([.search, .search, .search]), "Searched 3 times")
        XCTAssertEqual(words([.search, .search], live: true), "Searching 2 times")
    }

    /// A run's words for calls named as their agents name them, filed in the category the timeline files them in.
    private func wordsOfNamed(_ calls: [(name: String, source: EventSource, acpKind: String?)], live: Bool = false) -> String {
        SessionWords.run(calls.enumerated().map { index, call in
            ToolItem(toolUseID: "t\(index)", name: call.name, argument: "https://a.b/c", status: .succeeded, durationMS: nil,
                input: nil, output: "x", isTruncated: false,
                category: .of(name: call.name, source: call.source, acpKind: call.acpKind, input: nil))
        }, live: live)
    }

    func testFetchesAreCountedAsPagesApartFromWebSearches() {
        let fetch = (name: "WebFetch", source: EventSource.sdk, acpKind: String?.none)
        let search = (name: "WebSearch", source: EventSource.sdk, acpKind: String?.none)
        let acpFetch = (name: "Fetch", source: EventSource.acp, acpKind: String?.some("fetch"))
        XCTAssertEqual(wordsOfNamed([fetch]), "Fetched 1 page")
        XCTAssertEqual(wordsOfNamed([fetch, fetch]), "Fetched 2 pages")
        XCTAssertEqual(wordsOfNamed([fetch, search]), "Searched the web 1 time and fetched 1 page")
        XCTAssertEqual(wordsOfNamed([search, fetch, fetch, search], live: true),
            "Searching the web 2 times and fetching 2 pages")
        XCTAssertEqual(wordsOfNamed([acpFetch, acpFetch]), "Fetched 2 pages")
        XCTAssertEqual(wordsOfNamed([search, acpFetch]), "Searched the web 1 time and fetched 1 page")
        let read = (name: "Read", source: EventSource.sdk, acpKind: String?.none)
        let mcp = (name: "mcp__linear__create_issue", source: EventSource.sdk, acpKind: String?.none)
        XCTAssertEqual(wordsOfNamed([mcp, fetch, read]), "Read 1 file, fetched 1 page, and used 1 integration")
    }

    func testTheOtherKindsKeepTheirWords() {
        XCTAssertEqual(words([.web, .mcp, .agent]), "Searched the web 1 time, used 1 integration, and ran 1 agent")
        XCTAssertEqual(words([.plan, .plan, .other, .list]), "Listed 1 directory, updated the plan 2 times, and used 1 tool")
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

    func testAnOpenRunListsItsLatestFiveWithShowAllBetweenItsRowAndItsCalls() throws {
        var folding = ConversationRows.Folding()
        _ = fold(&folding, reads(19))
        folding.toggle(run0)
        let folded = fold(&folding, reads(19))
        XCTAssertEqual(folded.rows.map(\.place), [run0, more0] + calls(14..<19))
        XCTAssertEqual(try runRow(folded).calls, 19)
        XCTAssertEqual(try runRow(folded).tools.count, 19)
        let more = try XCTUnwrap(window(folded))
        XCTAssertEqual(more.words, "Show all 19 calls")
        XCTAssertTrue(more.expands)
        XCTAssertEqual(more.runPlace, run0)
    }

    func testShowAllListsEveryCallAndTheSameRowOffersShowFewer() throws {
        var folding = ConversationRows.Folding()
        _ = fold(&folding, reads(19))
        folding.toggle(run0)
        folding.toggleAll(run0)
        let all = fold(&folding, reads(19))
        XCTAssertEqual(all.rows.map(\.place), [run0, more0] + calls(0..<19))
        let more = try XCTUnwrap(window(all))
        XCTAssertEqual(more.words, "Show fewer")
        XCTAssertFalse(more.expands)
        folding.toggleAll(run0)
        XCTAssertEqual(fold(&folding, reads(19)).rows.count, 7)
    }

    func testFiveOrFewerCallsJustOpenWithNoWindowRow() throws {
        var folding = ConversationRows.Folding()
        _ = fold(&folding, reads(5))
        folding.toggle(run0)
        let folded = fold(&folding, reads(5))
        XCTAssertEqual(folded.rows.map(\.place), [run0] + calls(0..<5))
        XCTAssertNil(window(folded))
        folding.toggleAll(run0)
        XCTAssertNil(window(fold(&folding, reads(5))), "asking for all of five lists them and offers nothing")
        XCTAssertEqual(window(fold(&folding, reads(6)))?.words, "Show fewer", "a sixth call is a window")
    }

    func testAClosedRunHasNoWindowAndClosingResetsToFive() throws {
        var folding = ConversationRows.Folding()
        let closed = fold(&folding, reads(19))
        XCTAssertEqual(closed.rows.map(\.place), [run0])
        folding.toggle(run0)
        folding.toggleAll(run0)
        XCTAssertEqual(window(fold(&folding, reads(19)))?.words, "Show fewer")
        folding.toggle(run0)
        XCTAssertEqual(fold(&folding, reads(19)).rows.map(\.place), [run0])
        folding.toggle(run0)
        let reopened = fold(&folding, reads(19))
        XCTAssertEqual(reopened.rows.map(\.place), [run0, more0] + calls(14..<19), "closing reset the window")
    }

    func testNoWindowAsksForEveryCall() throws {
        var folding = ConversationRows.Folding()
        _ = fold(&folding, reads(19), latest: nil)
        folding.toggle(run0)
        let folded = fold(&folding, reads(19), latest: nil)
        XCTAssertEqual(folded.rows.count, 20)
        XCTAssertNil(window(folded))
    }

    func testALiveRunsWindowFollowsItsLatestCalls() throws {
        var folding = ConversationRows.Folding()
        _ = fold(&folding, reads(8), turnRunning: true)
        folding.toggle(run0)
        XCTAssertEqual(
            fold(&folding, reads(8), turnRunning: true).rows.map(\.place), [run0, more0] + calls(3..<8))
        let grown = fold(&folding, reads(9), turnRunning: true)
        XCTAssertEqual(grown.rows.map(\.place), [run0, more0] + calls(4..<9))
        XCTAssertTrue(try runRow(grown).isLive)
        XCTAssertEqual(window(grown)?.words, "Show all 9 calls")
        XCTAssertEqual(try runRow(grown).words, "Reading 9 files")
    }

    // MARK: Consecutive-call workloads

    func testWorkloadsOf1_2_5_6_22And100Calls() throws {
        for count in [1, 2, 5, 6, 22, 100] {
            var folding = ConversationRows.Folding()
            let closed = fold(&folding, reads(count))
            guard count > 1 else {
                XCTAssertEqual(closed.rows.map(\.place), ["tool.c0"], "one call stands alone")
                continue
            }
            XCTAssertEqual(closed.rows.map(\.place), [run0], "\(count) calls fold into one row")
            XCTAssertEqual(try runRow(closed).calls, count)
            XCTAssertEqual(try runRow(closed).words, "Read \(count) files")

            folding.toggle(run0)
            let latest = fold(&folding, reads(count))
            let shown = min(count, 5)
            XCTAssertEqual(listed(latest), calls((count - shown)..<count), "\(count): the latest five")
            XCTAssertEqual(window(latest) != nil, count > 5, "\(count): a window row only past five")
            if count > 5 {
                XCTAssertEqual(window(latest)?.place, more0)
                XCTAssertEqual(window(latest)?.words, "Show all \(count) calls")
                XCTAssertEqual(latest.rows.map(\.place), [run0, more0] + calls((count - 5)..<count))
            }

            folding.toggleAll(run0)
            let all = fold(&folding, reads(count))
            if count > 5 {
                XCTAssertEqual(listed(all), calls(0..<count), "\(count): show all")
                XCTAssertEqual(window(all)?.words, "Show fewer")
                XCTAssertEqual(window(all)?.place, more0, "the same place whichever window")
                folding.toggleAll(run0)
                XCTAssertEqual(listed(fold(&folding, reads(count))), listed(latest), "\(count): show fewer")
            }
            folding.toggle(run0)
            folding.toggle(run0)
            XCTAssertEqual(
                fold(&folding, reads(count)).rows.map(\.place), latest.rows.map(\.place),
                "\(count): closing resets to five")
        }
    }

    func testAMemberCallKeepsItsPlaceAsItsRowWhicheverWindowListsIt() throws {
        var folding = ConversationRows.Folding()
        _ = fold(&folding, reads(22))
        folding.toggle(run0)
        let latest = fold(&folding, reads(22))
        folding.toggleAll(run0)
        let all = fold(&folding, reads(22))
        folding.toggleAll(run0)
        let fewer = fold(&folding, reads(22))
        for place in calls(17..<22) {
            let row = { (folded: ConversationRows.Folding.Folded) in folded.rows.first { $0.place == place } }
            XCTAssertNotNil(row(latest))
            XCTAssertEqual(row(latest), row(all), "\(place) is the same row after Show all")
            XCTAssertEqual(row(latest), row(fewer), "\(place) is the same row after Show fewer")
        }
        XCTAssertEqual(Set(latest.rows.map(\.place)).subtracting(all.rows.map(\.place)), [])
    }

    // MARK: Opened details

    func testACallTheReaderOpenedThatTheWindowWouldHideMakesTheRunListEveryCall() throws {
        var folding = ConversationRows.Folding()
        _ = fold(&folding, reads(5))
        folding.toggle(run0)
        _ = fold(&folding, reads(5))
        let grown = fold(&folding, reads(6), callOpen: { $0 == "tool.c0" })
        XCTAssertEqual(grown.rows.map(\.place), [run0, more0] + calls(0..<6), "the call being read stays on screen")
        XCTAssertEqual(window(grown)?.words, "Show fewer")
        let later = fold(&folding, reads(6))
        XCTAssertEqual(listed(later), calls(0..<6), "and stays so once it is no longer reported")
        XCTAssertEqual(listed(fold(&folding, reads(6), callOpen: { $0 == "tool.c5" })), calls(0..<6))
    }

    func testShowFewerIsHonouredWhileAHiddenCallStaysOpenAndShowAllBringsItBackOpen() throws {
        var folding = ConversationRows.Folding()
        let open: (String) -> Bool = { $0 == "tool.c0" }
        _ = fold(&folding, reads(8))
        folding.toggle(run0)
        XCTAssertEqual(listed(fold(&folding, reads(8), callOpen: open)), calls(0..<8))
        folding.toggleAll(run0)
        let fewer = fold(&folding, reads(8), callOpen: open)
        XCTAssertEqual(listed(fewer), calls(3..<8), "Show fewer drops the older calls")
        XCTAssertEqual(window(fewer)?.words, "Show all 8 calls")
        XCTAssertEqual(listed(fold(&folding, reads(9), callOpen: open)), calls(4..<9), "and a new call does not undo it")
        XCTAssertEqual(listed(fold(&folding, reads(9), callOpen: open)), calls(4..<9))
        folding.toggleAll(run0)
        XCTAssertEqual(listed(fold(&folding, reads(9), callOpen: open)), calls(0..<9), "Show all lists the open call again")
        XCTAssertTrue(open("tool.c0"), "the reader's open call is the caller's, untouched by the window")
    }

    func testShowFewerWithNothingHiddenOpenDoesNotStopAnOpenCallStayingOnScreen() throws {
        var folding = ConversationRows.Folding()
        _ = fold(&folding, reads(8))
        folding.toggle(run0)
        folding.toggleAll(run0)
        _ = fold(&folding, reads(8))
        folding.toggleAll(run0)
        _ = fold(&folding, reads(8))
        let grown = fold(&folding, reads(9), callOpen: { $0 == "tool.c3" })
        XCTAssertEqual(listed(grown), calls(0..<9), "an open call pushed out by a new call keeps the run showing all")
    }

    func testClosingARunTakesItsWindowBackToFiveWhateverCallsStayOpenOutsideIt() throws {
        var folding = ConversationRows.Folding()
        let open: (String) -> Bool = { $0 == "tool.c0" }
        _ = fold(&folding, reads(6))
        folding.toggle(run0)
        folding.toggleAll(run0)
        XCTAssertEqual(listed(fold(&folding, reads(6), callOpen: open)), calls(0..<6))
        folding.toggle(run0)
        XCTAssertEqual(fold(&folding, reads(6), callOpen: open).rows.map(\.place), [run0], "closed")
        folding.toggle(run0)
        let reopened = fold(&folding, reads(6), callOpen: open)
        XCTAssertEqual(listed(reopened), calls(1..<6), "the next open lists the latest five")
        XCTAssertEqual(window(reopened)?.words, "Show all 6 calls")
        XCTAssertEqual(listed(fold(&folding, reads(7), callOpen: open)), calls(2..<7), "and a new call does not undo it")
        folding.toggleAll(run0)
        XCTAssertEqual(listed(fold(&folding, reads(7), callOpen: open)), calls(0..<7), "Show all brings the open call back")
        XCTAssertTrue(open("tool.c0"))
    }

    func testAfterACloseANewCallStillKeepsAnOpenCallOnScreenThatItWouldDisplace() throws {
        var folding = ConversationRows.Folding()
        let open: (String) -> Bool = { $0 == "tool.c4" }
        _ = fold(&folding, reads(8))
        folding.toggle(run0)
        XCTAssertEqual(listed(fold(&folding, reads(8), callOpen: open)), calls(3..<8))
        folding.toggle(run0)
        _ = fold(&folding, reads(8), callOpen: open)
        folding.toggle(run0)
        XCTAssertEqual(listed(fold(&folding, reads(8), callOpen: open)), calls(3..<8))
        XCTAssertEqual(listed(fold(&folding, reads(9), callOpen: open)), calls(4..<9))
        XCTAssertEqual(listed(fold(&folding, reads(10), callOpen: open)), calls(0..<10), "the call being read stays on screen")
    }

    func testAnOpenCallInAClosedRunDoesNotOpenIt() throws {
        var folding = ConversationRows.Folding()
        _ = fold(&folding, reads(8))
        let folded = fold(&folding, reads(8), callOpen: { $0 == "tool.c0" })
        XCTAssertEqual(folded.rows.map(\.place), [run0])
    }

    // MARK: Identity

    func testTheWindowRowKeepsTheRunsIdentityAndRenamesWithIt() throws {
        var folding = ConversationRows.Folding()
        let early = Array(reads(8).dropFirst())
        _ = fold(&folding, early)
        folding.toggle("fold.tool.c1")
        let before = fold(&folding, early)
        XCTAssertEqual(window(before)?.place, "more.fold.tool.c1")
        folding.toggleAll("fold.tool.c1")
        let paged = fold(&folding, reads(8))
        XCTAssertEqual(paged.renamed["fold.tool.c1"], run0)
        XCTAssertEqual(paged.renamed["more.fold.tool.c1"], more0)
        XCTAssertEqual(paged.renamed["tool.c7"], run0, "a call the window hides stands for its run")
        XCTAssertEqual(folding.open, [run0])
        XCTAssertEqual(paged.rows.map(\.place), [run0, more0] + calls(0..<8), "showing all follows the run to its new place")
    }

    func testTwoRunsMergingRenameTheOldWindowRowToo() throws {
        var folding = ConversationRows.Folding()
        let all = reads(9)
        let apart = Array(all.prefix(3)) + [.userMessage("x")] + Array(all.suffix(6))
        _ = fold(&folding, apart)
        folding.toggle("fold.tool.c3")
        XCTAssertEqual(window(fold(&folding, apart))?.place, "more.fold.tool.c3")
        let merged = fold(&folding, all)
        XCTAssertEqual(merged.renamed["fold.tool.c3"], run0)
        XCTAssertEqual(merged.renamed["more.fold.tool.c3"], more0)
        XCTAssertEqual(merged.rows.map(\.place), [run0, more0] + calls(4..<9))
    }
}
