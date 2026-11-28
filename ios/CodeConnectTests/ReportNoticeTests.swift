import XCTest

@testable import CodeConnectKit

/// A started session's report on its main (Release 3, 51): ccd's `report` notice drawn as "From “<title>” · <outcome> ·
/// <time>" over the session's own words (`r3-report.json`, ccd's emission), and, while a report is on the timeline, the
/// mail nudge and the msg_read that delivered it drawn no more (`r3-report-wake.json`, the R3 kit's recording).
final class ReportNoticeTests: XCTestCase {

    private func json(_ name: String) throws -> JSONValue {
        let url = try XCTUnwrap(Bundle(for: type(of: self)).url(forResource: name, withExtension: "json"))
        return try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    }

    private func event(_ value: JSONValue) throws -> Event {
        try JSONDecoder().decode(Event.self, from: Data(value.canonicalJSONString.utf8))
    }

    func testAReportNoticeCarriesWhoWhatWhenAndItsWords() throws {
        let notice = try event(try XCTUnwrap(try json("r3-report")["report_notice"]))
        let item = try XCTUnwrap(TimelineBuilder.build([notice]).first)
        guard case .notice(let drawn) = item.content else { return XCTFail("not a notice") }
        let report = try XCTUnwrap(drawn.report)
        XCTAssertEqual(report.fromUID, "01K1B3XQ8ZC0DE5FGH7JKMR3B1")
        XCTAssertEqual(report.outcome, "finished")
        XCTAssertEqual(report.text, "Done: the devices pane.")
        XCTAssertEqual(report.at, ISO8601.parse("2026-11-28T12:00:00.000Z"))
        XCTAssertEqual(
            StartAskWords.report(from: "Devices pane", outcome: report.outcome, at: report.at),
            "From “Devices pane” · finished · \(report.at.formatted(.dateTime.hour().minute()))")
    }

    /// The report's own wake (its nudge and the msg_read holding it) draws no rows; another mail's keeps its rows.
    func testAReportsWakeDrawsNoRowsAnotherMailsDoes() throws {
        let events = try XCTUnwrap(try json("r3-report-wake")["events"]?.arrayValue).map(event)
        let drawn = TimelineBuilder.drawn(TimelineBuilder.build(events))
        let nudges = drawn.filter { if case .notice(let n) = $0.content { n.title == NoticeItem.mailWake.title } else { false } }
        let reads = drawn.filter { if case .tool(let t) = $0.content { t.name.hasSuffix("msg_read") } else { false } }
        XCTAssertEqual(nudges.count, 1, "beta's nudge stays; alpha's goes")
        XCTAssertEqual(reads.count, 1, "beta's msg_read stays; alpha's goes")
        XCTAssertTrue(reads.allSatisfy { if case .tool(let t) = $0.content { !(t.output ?? "").contains("01M8GQJ69BJPSD6RMNCQWXKV8N@") } else { false } })
    }
}
