@testable import CodeConnectKit
import XCTest

/// Release 4 on ccd's own emission (`r4-mail.json`, minor 74): the read cards with their messages, and both sessions'
/// logs drawn as an app that draws messages draws them.
final class RecordedMailTests: XCTestCase {
    private func recording() throws -> JSONValue {
        let url = try XCTUnwrap(Bundle(for: type(of: self)).url(forResource: "r4-mail", withExtension: "json"))
        return try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    }

    private func card(_ name: String) throws -> ApprovalCard {
        let card = try XCTUnwrap(try recording()["cards"]?[name]?["payload"]?["card"])
        return try JSONDecoder().decode(ApprovalCard.self, from: Data(card.canonicalJSONString.utf8))
    }

    private func rows(_ log: String) throws -> [NoticeItem] {
        let events = try XCTUnwrap(try recording()[log]?.arrayValue).map {
            try JSONDecoder().decode(Event.self, from: Data($0.canonicalJSONString.utf8))
        }
        let items = TimelineBuilder.withoutMailRows(TimelineBuilder.drawn(TimelineBuilder.build(events), keepingMail: true))
        return items.compactMap { if case .notice(let n) = $0.content { n } else { nil } }
    }

    func testEachRecordedCardReadsAsItsStep() throws {
        XCTAssertEqual(try card("claude_msg_read").mail?.count, 3)
        XCTAssertEqual(try card("claude_msg_read_empty").mail, [])
        XCTAssertEqual(try card("codex_msg_read").mail?.count, 1)
        XCTAssertNil(try card("claude_msg_send").mail)
        XCTAssertEqual(MessageCard.step(card: try card("claude_msg_read"), agent: .claude), .read)
        XCTAssertEqual(MessageCard.step(card: try card("codex_msg_read"), agent: .codex), .read)
        XCTAssertEqual(MessageCard.step(card: try card("claude_msg_send"), agent: .claude), .send)
        XCTAssertEqual(MessageCard.step(card: try card("codex_msg_send"), agent: .codex), .send)
        XCTAssertNotNil(MessageCard.outgoing(card: try card("codex_msg_send"), agent: .codex))
    }

    @MainActor
    func testAWaitingSessionNamesTheMessageItAsksToReadOrSend() async throws {
        let cards = try XCTUnwrap(try recording()["cards"]?.objectValue)
        for (name, frame) in cards {
            let event = try JSONDecoder().decode(Event.self, from: JSONEncoder().encode(frame))
            let agent = name.hasPrefix("codex") ? "codex" : "claude"
            let summary = try JSONDecoder().decode(SessionSummary.self, from: JSONSerialization.data(withJSONObject: [
                "session_id": event.sessionID, "session_uid": event.sessionUID, "cwd": "/work", "agent": agent,
                "lifecycle": "live", "link": "attached", "last_seq": event.seq, "created_at": event.ts, "updated_at": event.ts,
                "blocked_on": [try XCTUnwrap(event.approvalCard?.requestID)],
            ]))
            let model = AppModel(cache: EventCache())
            model.connection.injectForTesting(.sessions([summary]))
            model.connection.injectForTesting(.event(event))
            let state = try XCTUnwrap(model.statesForTesting[event.sessionUID])
            await state.settleForTesting()
            let row = try XCTUnwrap(model.fleet.first)
            let purpose = name.contains("msg_read") ? "read a message" : "send a message"
            XCTAssertEqual(StartAskWords.blockLine(row, report: nil), "Waiting for you · asks to \(purpose)", name)
        }
    }

    /// The main session: its report row stands for its own message, the other two messages read are boxes, and each
    /// message it sent is one row at its latest state.
    func testTheMainSessionsLogDrawsEachMessageOnce() throws {
        let rows = try rows("main_session_log")
        XCTAssertEqual(rows.filter { $0.report != nil }.count, 1)
        XCTAssertEqual(
            rows.compactMap { $0.receivedMail?.messageID },
            ["01K1B3XQ8ZC0DE5FGH7JKMS000", "01K1B3XQ8ZC0DE5FGH7JKMS001", "01K1B3XQ8ZC0DE5FGH7JKMR4M9"])
        XCTAssertEqual(
            rows.compactMap { $0.sentMail }.map { "\($0.messageID) \($0.state.rawValue)" },
            [
                "01K1B3XQ8ZC0DE5FGH7JKMS003 delivered", "01K1B3XQ8ZC0DE5FGH7JKMS004 not_delivered",
                "01K1B3XQ8ZC0DE5FGH7JKMS005 not_sent", "card:toolu_send not_sent",
            ])
    }

    /// A send refused before it had a recipient (no computer, no project) is still named in whole words.
    func testASendWithNoRecipientIsNamedWithoutAComputer() throws {
        let rows = try rows("main_session_log")
        let refused = try XCTUnwrap(rows.first { $0.sentMail?.messageID == "01K1B3XQ8ZC0DE5FGH7JKMS005" })
        XCTAssertEqual(refused.title, "Message to a session")
        XCTAssertEqual(MessageWords.messageTo(nil, project: "router", computer: ""), "Message to a session in router")
    }

    /// A report is drawn where its message was read, as that box carrying the report; if the read was denied, the main
    /// never got it, and nothing is drawn. The started block reads it either way.
    func testAReportIsDrawnWhereItsMessageWasRead() throws {
        let read = try rows("main_session_log").filter { $0.report != nil }
        XCTAssertEqual(read.count, 1)
        XCTAssertEqual(read.first?.receivedMail?.messageID, "01K1B3XQ8ZC0DE5FGH7JKMS001")
        XCTAssertEqual(read.first?.report?.outcome, "finished")
        let log = try XCTUnwrap(try recording()["main_session_log"]?.arrayValue)
        let denied = log.filter {
            !($0["payload"]?["notification_type"]?.stringValue == "mail_received"
                && $0["payload"]?["message_id"]?.stringValue == "01K1B3XQ8ZC0DE5FGH7JKMS001")
        }
        XCTAssertEqual(denied.count, log.count - 1)
        let built = TimelineBuilder.build(try denied.map { try JSONDecoder().decode(Event.self, from: Data($0.canonicalJSONString.utf8)) })
        let drawn = TimelineBuilder.withoutMailRows(TimelineBuilder.drawn(built, keepingMail: true))
        XCTAssertTrue(drawn.allSatisfy { if case .notice(let n) = $0.content { n.report == nil } else { true } })
        XCTAssertNotNil(TimelineBuilder.latestReports(built)["01K1B3XQ8ZC0DE5FGH7JKMR3B1"])
    }

    func testTheOtherSessionsLogDrawsEachMessageOnce() throws {
        let rows = try rows("other_session_log")
        XCTAssertEqual(rows.compactMap { $0.receivedMail?.messageID }, ["01K1B3XQ8ZC0DE5FGH7JKMS003"])
        XCTAssertEqual(
            rows.compactMap { $0.sentMail }.map { "\($0.messageID) \($0.state.rawValue)" },
            ["01K1B3XQ8ZC0DE5FGH7JKMS000 delivered", "01K1B3XQ8ZC0DE5FGH7JKMS002 sent"])
    }
}
