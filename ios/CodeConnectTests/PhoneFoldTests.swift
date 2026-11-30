import XCTest

@testable import CodeConnect
@testable import CodeConnectKit

/// The phone's folded rows (`PhoneRows.folded`): a run the reader opened stays open as it grows and when a page brings
/// earlier calls in front of it, and the missed-events notice goes under the row that draws the item it follows.
final class PhoneFoldTests: XCTestCase {

    private func event(_ seq: Int, _ kind: String, _ payload: String) throws -> Event {
        let json = """
            {"seq":\(seq),"session_uid":"s","session_id":"s","ts":"2027-01-15T08:00:\(String(format: "%02d", seq)).000Z",\
            "kind":"\(kind)","source":"hook","payload":\(payload)}
            """
        return try JSONDecoder().decode(Event.self, from: Data(json.utf8))
    }

    /// `reads` finished Reads, numbered from `first`, each its call then its result.
    private func reads(_ first: Int, _ count: Int) throws -> [Event] {
        try (first..<first + count).flatMap { n in
            [
                try event(2 * n + 1, "tool_call",
                    #"{"tool_use_id":"r\#(n)","tool_name":"Read","tool_input":{"file_path":"/w/f\#(n).swift"}}"#),
                try event(2 * n + 2, "tool_result", #"{"tool_use_id":"r\#(n)","tool_name":"Read","tool_response":"ok"}"#),
            ]
        }
    }

    private func rows(_ events: [Event], gap: Int? = nil, open: Set<String>) -> [ConversationRows.Row] {
        let items = TimelineBuilder.build(events)
        return PhoneRows.folded(items, places: TimelineItem.places(items), gap: gap, openCalls: open)
    }

    private func run(_ rows: [ConversationRows.Row]) -> ConversationRows.LookedRun? {
        for row in rows { if case .looked(let run) = row { return run } }
        return nil
    }

    func testARunTheReaderOpenedStaysOpenWhenItGrowsAndWhenEarlierCallsComeInFront() throws {
        let opened = try XCTUnwrap(run(rows(try reads(5, 3), open: [])))
        XCTAssertFalse(opened.isOpen)
        let open = Set(opened.memberPlaces)

        let grown = try XCTUnwrap(run(rows(try reads(5, 4), open: open)))
        XCTAssertTrue(grown.isOpen, "a new call at its end")
        XCTAssertEqual(grown.tools.count, 4)

        let paged = rows(try reads(2, 7), open: open)
        let front = try XCTUnwrap(run(paged))
        XCTAssertNotEqual(front.place, opened.place, "its first call changed")
        XCTAssertTrue(front.isOpen, "earlier calls in front of it")
        XCTAssertEqual(paged.count, 1 + 7, "open, each call follows as its own row")
    }

    func testTheListedRowsAreOnePerRowARunUnderItsOwnPlace() throws {
        let items = TimelineBuilder.build(try reads(0, 4))
        let run = ConversationRows.place(ofRunFrom: TimelineItem.places(items)[0])
        let closed = PhoneRows.listed(items, gap: nil, openCalls: [])
        XCTAssertEqual(closed.map(\.id), [run])
        let open = PhoneRows.listed(items, gap: nil, openCalls: [TimelineItem.places(items)[0]])
        XCTAssertEqual(open.map(\.id), [run] + items.map(\.id), "the run's row and its first call's are two rows")
        guard case .tool(let call) = open[0].content else { return XCTFail("a run stands in as a call") }
        XCTAssertNil(call.toolUseID, "an open run's row is no call's, so its first call's row is never taken for it")
        guard case .tool(let folded) = closed[0].content else { return XCTFail("a run stands in as a call") }
        XCTAssertEqual(folded.toolUseID, "r0", "a closed run's row stands for the first call it folds")
    }

    func testTheNoticeGoesUnderAClosedRunAndUnderItsLastCallWhenOpen() throws {
        let items = TimelineBuilder.build(try reads(0, 3))
        let places = TimelineItem.places(items)
        let closed = PhoneRows.folded(items, places: places, gap: 2, openCalls: [])
        XCTAssertEqual(closed.filter { PhoneRows.gapFollows($0, place: places[2]) }.count, 1)
        XCTAssertTrue(PhoneRows.gapFollows(closed[0], place: places[2]), "under the run's row")

        let open = PhoneRows.folded(items, places: places, gap: 2, openCalls: [places[0]])
        let under = open.filter { PhoneRows.gapFollows($0, place: places[2]) }
        XCTAssertEqual(under.map(\.place), [places[2]], "under its last call's row, not the run's")
    }
}
