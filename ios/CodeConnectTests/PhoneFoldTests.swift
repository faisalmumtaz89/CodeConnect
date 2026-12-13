import XCTest

@testable import CodeConnect
@testable import CodeConnectKit

/// The phone's folded rows (`PhoneRows.folded`), from the Kit's `ConversationRows.Folding`, so the phone folds as the
/// Mac does: the Kit's rule (any calls side by side in one turn, live only at the end of a running turn), a run the
/// reader opened kept open as it grows and when a page brings earlier calls in front of it, and the missed-events
/// notice under the row that draws the item it follows.
final class PhoneFoldTests: XCTestCase {

    private func event(_ seq: Int, _ kind: String, _ payload: String) throws -> Event {
        let json = """
            {"seq":\(seq),"session_uid":"s","session_id":"s","ts":"2027-01-15T08:00:\(String(format: "%02d", seq)).000Z",\
            "kind":"\(kind)","source":"hook","payload":\(payload)}
            """
        return try JSONDecoder().decode(Event.self, from: Data(json.utf8))
    }

    /// One call named `name`, numbered `n`, its call then its result (`interrupted`: it was cut off).
    private func call(_ n: Int, _ name: String, interrupted: Bool = false) throws -> [Event] {
        [
            try event(2 * n + 1, "tool_call",
                #"{"tool_use_id":"r\#(n)","tool_name":"\#(name)","tool_input":{"file_path":"/w/f\#(n).swift"}}"#),
            try event(2 * n + 2, "tool_result",
                #"{"tool_use_id":"r\#(n)","tool_name":"\#(name)","tool_response":{"stdout":"ok","interrupted":\#(interrupted)}}"#),
        ]
    }

    /// `count` finished Reads, numbered from `first`.
    private func reads(_ first: Int, _ count: Int) throws -> [Event] {
        try (first..<first + count).flatMap { try call($0, "Read") }
    }

    private func folded(
        _ items: [TimelineItem], gap: GapNotice? = nil, running: Bool = false,
        folding: inout ConversationRows.Folding, open calls: Set<String> = []
    ) -> ConversationRows.Folding.Folded {
        PhoneRows.folded(items, gap: gap, turnRunning: running, folding: &folding, openCalls: calls)
    }

    private func rows(_ events: [Event], running: Bool = false) -> [ConversationRows.Row] {
        var folding = ConversationRows.Folding()
        return folded(TimelineBuilder.build(events), running: running, folding: &folding).rows
    }

    private func runs(_ rows: [ConversationRows.Row]) -> [ConversationRows.ToolRun] {
        rows.compactMap { if case .run(let run) = $0 { return run } else { return nil } }
    }

    // MARK: The Kit's rule, on the phone's rows (Kit 6)

    func testCallsOfMixedKindAndStatusInOneTurnAreOneRunAndATurnsEndSplitsThem() throws {
        let one = try call(0, "Read") + call(1, "Bash", interrupted: true) + call(2, "Edit")
        let rows = rows(one)
        XCTAssertEqual(runs(rows).map(\.words), ["Read 1 file, ran 1 command, and edited 1 file"])
        XCTAssertEqual(runs(rows).map(\.failedWords), [nil], "an interrupted call is no failure")
        let split = one + [try event(7, "user_message", #"{"text":"next"}"#)] + (try reads(4, 2))
        XCTAssertEqual(runs(self.rows(split)).count, 2, "the person's message ends the turn")
    }

    func testARunIsLiveOnlyWhileItEndsARunningTurn() throws {
        let events = try reads(0, 2)
        XCTAssertEqual(runs(rows(events, running: true)).map(\.isLive), [true])
        XCTAssertEqual(runs(rows(events, running: true)).map(\.words), ["Reading 2 files"])
        XCTAssertEqual(runs(rows(events)).map(\.isLive), [false])
        let answered = events + [try event(5, "agent_message", #"{"text":"found it"}"#)]
        XCTAssertEqual(runs(rows(answered, running: true)).map(\.isLive), [false], "the agent's words settle it")
    }

    // MARK: What the phone keeps from one fold to the next

    func testARunTheReaderOpenedStaysOpenWhenItGrowsAndWhenEarlierCallsComeInFront() throws {
        var folding = ConversationRows.Folding()
        let opened = try XCTUnwrap(runs(folded(TimelineBuilder.build(try reads(5, 3)), folding: &folding).rows).first)
        XCTAssertFalse(opened.isOpen)
        folding.toggle(opened.place)

        let grown = try XCTUnwrap(runs(folded(TimelineBuilder.build(try reads(5, 4)), folding: &folding).rows).first)
        XCTAssertTrue(grown.isOpen, "a new call at its end")
        XCTAssertEqual(grown.tools.count, 4)

        let paged = folded(TimelineBuilder.build(try reads(2, 7)), folding: &folding).rows
        let front = try XCTUnwrap(runs(paged).first)
        XCTAssertNotEqual(front.place, opened.place, "its first call changed")
        XCTAssertTrue(front.isOpen, "earlier calls in front of it")
        XCTAssertEqual(paged.count, 1 + 1 + 5, "open, its window row and its latest five calls follow as rows of their own")
    }

    func testACallTheReaderOpenedOnItsOwnOpensTheRunItJoins() throws {
        var folding = ConversationRows.Folding()
        let alone = TimelineBuilder.build(try reads(0, 1))
        _ = folded(alone, folding: &folding, open: [TimelineItem.places(alone)[0]])
        let joined = folded(TimelineBuilder.build(try reads(0, 2)), folding: &folding, open: [TimelineItem.places(alone)[0]])
        XCTAssertEqual(runs(joined.rows).map(\.isOpen), [true])
    }

    func testTheListedRowsAreOnePerRowARunUnderItsOwnPlace() throws {
        let items = TimelineBuilder.build(try reads(0, 4))
        let run = ConversationRows.place(ofRunFrom: TimelineItem.places(items)[0])
        var folding = ConversationRows.Folding()
        let closed = PhoneRows.listed(folded(items, folding: &folding).rows, items: items)
        XCTAssertEqual(closed.map(\.id), [run])
        folding.toggle(run)
        let open = PhoneRows.listed(folded(items, folding: &folding).rows, items: items)
        XCTAssertEqual(open.map(\.id), [run] + items.map(\.id), "the run's row and its first call's are two rows")
        guard case .tool(let call) = open[0].content else { return XCTFail("a run stands in as a call") }
        XCTAssertNil(call.toolUseID, "an open run's row is no call's, so its first call's row is never taken for it")
        guard case .tool(let first) = closed[0].content else { return XCTFail("a run stands in as a call") }
        XCTAssertEqual(first.toolUseID, "r0", "a closed run's row stands for the first call it folds")
        XCTAssertEqual(closed[0].seq, items[0].seq, "it stands where its first call does")
    }

    /// An open run of more than five calls lists its latest five under a row that says "Show all 7 calls", then lists
    /// all seven under "Show fewer"; the list's one-row-per-row view (`PhoneRows.listed`) holds that row too, so the
    /// rows the screen counts are the rows it draws.
    func testAnOpenRunListsItsLatestFiveUnderItsWindowRowAndShowAllListsEveryCall() throws {
        let items = TimelineBuilder.build(try reads(0, 7))
        let run = ConversationRows.place(ofRunFrom: TimelineItem.places(items)[0])
        let more = ConversationRows.place(ofWindowOf: run)
        var folding = ConversationRows.Folding()
        _ = folded(items, folding: &folding)
        folding.toggle(run)
        let latest = folded(items, folding: &folding).rows
        XCTAssertEqual(latest.map(\.place).count, 1 + 1 + 5)
        XCTAssertEqual(latest.map(\.place).prefix(2), [run, more])
        let listed = PhoneRows.listed(latest, items: items)
        XCTAssertEqual(listed.map(\.id), [run, more] + items.suffix(5).map(\.id), "the window row is one row of the list")
        XCTAssertEqual(listed.count, latest.count)
        guard case .tool(let call) = listed[1].content else { return XCTFail("a window stands in as a call") }
        XCTAssertNil(call.toolUseID, "no call's own row is taken for it")

        folding.toggleAll(run)
        let all = folded(items, folding: &folding).rows
        XCTAssertEqual(all.count, 1 + 1 + 7)
        guard case .window(let window)? = all.dropFirst().first else { return XCTFail("the window row") }
        XCTAssertEqual(window.words, "Show fewer")
        XCTAssertEqual(PhoneRows.listed(all, items: items).count, all.count)
    }

    /// Closing a run takes its window back to the latest five: the call the reader still has open outside them (the
    /// phone keeps `openCalls` across a close) waits behind "Show all" and comes back open.
    func testAReopenedRunListsItsLatestFiveAndKeepsAnOpenOlderCallForShowAll() throws {
        let items = TimelineBuilder.build(try reads(0, 6))
        let run = ConversationRows.place(ofRunFrom: TimelineItem.places(items)[0])
        let oldest = TimelineItem.places(items)[0]
        var folding = ConversationRows.Folding()
        _ = folded(items, folding: &folding)
        folding.toggle(run)
        folding.toggleAll(run)
        XCTAssertEqual(folded(items, folding: &folding, open: [oldest]).rows.count, 1 + 1 + 6)
        folding.toggle(run)
        XCTAssertEqual(folded(items, folding: &folding, open: [oldest]).rows.count, 1)
        folding.toggle(run)
        let reopened = folded(items, folding: &folding, open: [oldest]).rows
        XCTAssertEqual(reopened.count, 1 + 1 + 5, "the latest five under Show all")
        guard case .window(let window)? = reopened.dropFirst().first else { return XCTFail("the window row") }
        XCTAssertEqual(window.words, "Show all 6 calls")
        folding.toggleAll(run)
        XCTAssertEqual(folded(items, folding: &folding, open: [oldest]).rows.count, 1 + 1 + 6)
    }

    func testTheNoticeGoesUnderAClosedRunAndUnderItsLastCallWhenOpen() throws {
        let items = TimelineBuilder.build(try reads(0, 3) + [try event(7, "agent_message", #"{"text":"ok"}"#)])
        let gap = GapNotice(cause: .logRewound, at: items[2].date)
        var folding = ConversationRows.Folding()
        XCTAssertEqual(folded(items, gap: gap, folding: &folding).gapAfter, 0, "under the run's row")
        folding.toggle(ConversationRows.place(ofRunFrom: TimelineItem.places(items)[0]))
        XCTAssertEqual(folded(items, gap: gap, folding: &folding).gapAfter, 3, "under its last call's row, not the run's")
    }

    /// A closed run's row, held as the reader's place, stands for its last call where a catch-up counts items, so "N new"
    /// counts what is below the run, not below its first call.
    func testAClosedRunStandsForItsLastCallWhereItemsAreCounted() throws {
        let items = TimelineBuilder.build(try reads(0, 3) + [try event(7, "agent_message", #"{"text":"ok"}"#)])
        var folding = ConversationRows.Folding()
        let run = try XCTUnwrap(runs(folded(items, folding: &folding).rows).first)
        XCTAssertEqual(PhoneRows.countedFromID(of: run.place, in: items, folding: folding), items[2].id)
        XCTAssertNil(PhoneRows.countedFromID(of: items[3].id, in: items, folding: folding), "a row that is no run's")
    }

    /// "N new" for a run's row held as the reader's place counts every row the list draws below it: below a closed run
    /// that is what follows its calls, below an open one its calls as well.
    func testNNewUnderAHeldRunIsTheRowsDrawnBelowItOpenOrClosed() throws {
        let replies = try (0..<13).map { try event(7 + $0, "agent_message", #"{"text":"reply \#($0)"}"#) }
        let asked = try event(0, "user_message", #"{"text":"look"}"#)
        let items = TimelineBuilder.build([asked] + (try reads(0, 3)) + replies)
        var folding = ConversationRows.Folding()
        let place = try XCTUnwrap(runs(folded(items, folding: &folding).rows).first).place
        for open in [false, true] {
            if open { folding.toggle(place) }
            let listed = PhoneRows.listed(folded(items, folding: &folding).rows, items: items)
            let header = try XCTUnwrap(listed.firstIndex { $0.id == place })
            let held = PhoneRows.countedFromID(of: place, in: items, folding: folding) ?? place
            let index = try XCTUnwrap(items.firstIndex { $0.id == held })
            XCTAssertEqual(items.count - 1 - index, listed.count - 1 - header, open ? "open" : "closed")
            XCTAssertEqual(listed.count - 1 - header, open ? 16 : 13, open ? "open" : "closed")
        }
    }

    /// A catch-up counts from the list it lands, so an item gone from it above the held run still leaves a count.
    func testNNewUnderAnOpenRunCountsFromTheListThatLands() throws {
        let asked = try event(0, "user_message", #"{"text":"look"}"#)
        let replies = try (0..<13).map { try event(9 + $0, "agent_message", #"{"text":"reply \#($0)"}"#) }
        let gone = try event(1, "agent_message", #"{"text":"gone by the catch-up"}"#)
        let shown = TimelineBuilder.build([asked, gone] + (try reads(1, 3)) + replies)
        let next = TimelineBuilder.build([asked] + (try reads(1, 3)) + replies + [try event(30, "agent_message", #"{"text":"new"}"#)])
        var folding = ConversationRows.Folding()
        let place = try XCTUnwrap(runs(folded(shown, folding: &folding).rows).first).place
        folding.toggle(place)
        _ = folded(shown, folding: &folding)
        let landing = folding
        let held = try XCTUnwrap(PhoneRows.countedFromID(of: place, in: next, folding: landing))
        let index = try XCTUnwrap(next.firstIndex { $0.id == held }, "counted from an item the landing list has")
        let listed = PhoneRows.listed(folded(next, folding: &folding).rows, items: next)
        let header = try XCTUnwrap(listed.firstIndex { $0.id == place })
        XCTAssertEqual(next.count - 1 - index, listed.count - 1 - header)
        XCTAssertEqual(next.count - 1 - index, 17, "3 calls, 13 replies and the new one")
    }

    /// Each closed run's row stands for its first call, found by its place: a list of 20,000 runs is listed in one pass,
    /// not by a search of every item for each run.
    func testAListOfTwentyThousandRunsIsListedInOnePass() throws {
        let when = Date(timeIntervalSince1970: 1_800_000_000)
        let call = ToolItem(
            toolUseID: nil, name: "Read", argument: "", status: .succeeded, durationMS: nil, input: nil, output: nil,
            isTruncated: false)
        let items = (0..<20_000).map { index in
            var tool = call
            tool.toolUseID = "c\(index)"
            return TimelineItem(id: "item\(index)", seq: UInt64(index), date: when, content: .tool(tool))
        }
        let places = TimelineItem.places(items)
        let rows = items.indices.map { index -> ConversationRows.Row in
            guard case .tool(let tool) = items[index].content else { preconditionFailure("every item is a call") }
            return .run(
                ConversationRows.ToolRun(
                    place: "fold.\(places[index])", memberPlaces: [places[index]], tools: [tool], date: when,
                    isOpen: false, isLive: false))
        }
        let started = Date()
        let listed = PhoneRows.listed(rows, items: items)
        let seconds = Date().timeIntervalSince(started)
        XCTAssertEqual(listed.count, 20_000)
        XCTAssertEqual(listed.map(\.seq), items.map(\.seq), "each run stands for its first call")
        XCTAssertEqual(listed.map(\.id), places.map { "fold.\($0)" })
        XCTAssertLessThan(seconds, 1, "listed in \(seconds) s")
    }
}
