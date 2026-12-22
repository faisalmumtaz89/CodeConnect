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

    /// A session a person stopped at an older computer, whose last message had already come back (`mailed` false): the notice brings the main's block row up to
    /// date and draws no row on the Mac; a mailed one, or one that doesn't say, keeps its row.
    func testAReportNeverMailedDrawsNoRowButCounts() throws {
        var notice = try XCTUnwrap(try json("r3-report")["report_notice"]?.objectValue)
        var payload = try XCTUnwrap(notice["payload"]?.objectValue)
        payload["outcome"] = .string("you ended it")
        payload["text"] = .string("")
        payload["mailed"] = .bool(false)
        notice["payload"] = .object(payload)
        let items = TimelineBuilder.build([try event(.object(notice))])
        XCTAssertEqual(TimelineBuilder.withoutReportWakes(TimelineBuilder.drawn(items)).count, 0, "no row on the Mac")
        XCTAssertEqual(TimelineBuilder.latestReports(items)["01K1B3XQ8ZC0DE5FGH7JKMR3B1"]?.outcome, "stopped")
        let mailed = TimelineBuilder.build([try event(try XCTUnwrap(try json("r3-report")["report_notice"]))])
        XCTAssertEqual(TimelineBuilder.withoutReportWakes(TimelineBuilder.drawn(mailed)).count, 1, "a mailed report's row")
    }

    // MARK: A report's wake

    /// The recording's events, by seq (`r3-report-wake.json`).
    private func recorded() throws -> [UInt64: JSONValue] {
        let events = try XCTUnwrap(try json("r3-report-wake")["events"]?.arrayValue)
        return Dictionary(uniqueKeysWithValues: try events.map { (UInt64(try XCTUnwrap($0["seq"]?.intValue)), $0) })
    }

    /// A msg_read result's text, and the same result holding `text` instead (with its seq): the recording's own shape.
    private func resultText(_ event: JSONValue) -> String { event["payload"]?["message"]?["content"]?[0]?["content"]?[0]?["text"]?.stringValue ?? "" }
    private func result(_ event: JSONValue, text: String, seq: Int64) throws -> JSONValue {
        var e = try XCTUnwrap(event.objectValue)
        var payload = try XCTUnwrap(e["payload"]?.objectValue), message = try XCTUnwrap(payload["message"]?.objectValue)
        var blocks = try XCTUnwrap(message["content"]?.arrayValue), block = try XCTUnwrap(blocks[0].objectValue)
        var inner = try XCTUnwrap(block["content"]?.arrayValue), part = try XCTUnwrap(inner[0].objectValue)
        part["text"] = .string(text); inner[0] = .object(part); block["content"] = .array(inner); blocks[0] = .object(block)
        message["content"] = .array(blocks); payload["message"] = .object(message); e["payload"] = .object(payload)
        e["seq"] = .int(seq)
        return .object(e)
    }
    private func renumbered(_ event: JSONValue, seq: Int64) throws -> JSONValue {
        var e = try XCTUnwrap(event.objectValue); e["seq"] = .int(seq); return .object(e)
    }

    /// The rows the Mac draws, and how many nudges and msg_reads are among them.
    private func shown(_ values: [JSONValue]) throws -> (nudges: Int, reads: Int) {
        let rows = TimelineBuilder.withoutReportWakes(TimelineBuilder.drawn(TimelineBuilder.build(try values.map(event))))
        let nudges = rows.filter { if case .notice(let n) = $0.content { n.title == NoticeItem.mailWake.title } else { false } }
        let reads = rows.filter { if case .tool(let t) = $0.content { t.name.hasSuffix("msg_read") } else { false } }
        return (nudges.count, reads.count)
    }

    private static let alpha = "01M8HNA4KC4YBV951C1Q2CWV81", beta = "01M8HNA5DGHCD770KS8Z1RABFE"

    /// The report's own wake (its nudge and the msg_read holding it) draws no rows on the Mac; another mail's keeps its
    /// rows; the iPhone, which draws no report row of its own, keeps them all.
    func testAReportsWakeDrawsNoRowsAnotherMailsDoes() throws {
        let e = try recorded()
        let all = [10, 16, 20, 21, 26, 28, 29].compactMap { e[$0] }
        let mac = try shown(all)
        XCTAssertEqual(mac.nudges, 1, "beta's nudge stays; alpha's goes")
        XCTAssertEqual(mac.reads, 1, "beta's msg_read stays; alpha's goes")
        let phone = TimelineBuilder.drawn(TimelineBuilder.build(try all.map(event)))
        XCTAssertEqual(phone.filter { if case .tool(let t) = $0.content { t.name.hasSuffix("msg_read") } else { false } }.count, 2)
    }

    /// One read holding alpha's report and beta's ordinary mail keeps its row, beta's words with it.
    func testAReadHoldingOtherMailStays() throws {
        let e = try recorded()
        let both = resultText(try XCTUnwrap(e[21])) + "\n\n" + resultText(try XCTUnwrap(e[29]))
        XCTAssertEqual(try shown([e[10]!, e[16]!, e[20]!, try result(e[21]!, text: both, seq: 21)]).reads, 1)
    }

    /// Once alpha's report is delivered, a later ordinary mail from alpha keeps its rows.
    func testAReportersLaterMailStays() throws {
        let e = try recorded()
        let later = resultText(try XCTUnwrap(e[29])).replacingOccurrences(of: Self.beta, with: Self.alpha)
        let shown = try shown([e[10]!, e[16]!, e[20]!, e[21]!, e[26]!, e[28]!, try result(e[29]!, text: later, seq: 29)])
        XCTAssertEqual(shown.nudges, 1)
        XCTAssertEqual(shown.reads, 1)
    }

    /// Two reports delivered under one wake hide that wake's nudge and read, and a later ordinary wake keeps its rows.
    func testTwoReportsUnderOneWake() throws {
        let e = try recorded()
        var betaReport = try XCTUnwrap(e[10]?.objectValue)
        var payload = try XCTUnwrap(betaReport["payload"]?.objectValue)
        payload["from_uid"] = .string(Self.beta); betaReport["payload"] = .object(payload); betaReport["seq"] = .int(11)
        let both = resultText(try XCTUnwrap(e[21])) + "\n\n" + resultText(try XCTUnwrap(e[29]))
        let later = resultText(try XCTUnwrap(e[29])).replacingOccurrences(of: Self.beta, with: Self.alpha)
        let shown = try shown([
            e[10]!, .object(betaReport), e[16]!, e[20]!, try result(e[21]!, text: both, seq: 21),
            e[26]!, e[28]!, try result(e[29]!, text: later, seq: 29),
        ])
        XCTAssertEqual(shown.nudges, 1, "the later wake's nudge stays")
        XCTAssertEqual(shown.reads, 1, "the later wake's read stays")
    }

    /// The iPhone's notice row shows the report's words as its detail.
    func testTheReportsWordsAreItsDetail() throws {
        let item = try XCTUnwrap(TimelineBuilder.build([try event(try XCTUnwrap(try json("r3-report")["report_notice"]))]).first)
        guard case .notice(let notice) = item.content else { return XCTFail("not a notice") }
        XCTAssertEqual(notice.detail, "Done: the devices pane.")
    }

    /// A started session's row in the main's block, once it has reported: how its turn ended and what it left.
    func testAReportedSessionsRowSaysWhatItLeft() throws {
        let notice = try event(try XCTUnwrap(try json("r3-report")["report_notice"]))
        let items = TimelineBuilder.build([notice])
        let report = try XCTUnwrap(TimelineBuilder.latestReports(items)["01K1B3XQ8ZC0DE5FGH7JKMR3B1"])
        XCTAssertEqual(StartAskWords.left(report), "Finished · 1 commit on cc/settings-devices; uncommitted changes stay in its worktree")
        guard case .notice(let drawn) = try XCTUnwrap(items.first).content else { return XCTFail("not a notice") }
        XCTAssertEqual(drawn.title, "From a started session · finished", "the row's own time stands beside it")
    }

    /// The latest report from each session is the one its row reads.
    func testTheLatestReportIsTheRowsOwn() throws {
        let e = try recorded()
        var later = try XCTUnwrap(e[10]?.objectValue)
        var payload = try XCTUnwrap(later["payload"]?.objectValue)
        payload["outcome"] = .string("you ended it"); later["payload"] = .object(payload); later["seq"] = .int(40)
        let items = TimelineBuilder.build([try event(e[10]!), try event(.object(later))])
        XCTAssertEqual(TimelineBuilder.latestReports(items)[Self.alpha]?.outcome, "stopped")
    }
}

