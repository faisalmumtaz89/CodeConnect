@testable import CodeConnectKit
import XCTest

/// Release 4 (minor 74): each session's log says what it sent and read, and the app draws a message as a box (read) or
/// a row (sent), at its latest state. The notices' fields are the protocol crate's (`event.rs`, `notice::MAIL_SENT`,
/// `MAIL_STATE`, `MAIL_RECEIVED`; `ws.rs`, `MailFact`).
final class MailTimelineTests: XCTestCase {
    private let uid = "01M8HNA10Z5QM6XNW42GFNC0Q7"
    private var seq: Int64 = 0

    private func event(_ type: String, _ payload: [String: JSONValue]) throws -> Event {
        seq += 1
        var body = payload
        body["notification_type"] = .string(type)
        let object: [String: JSONValue] = [
            "kind": .string("notification"), "payload": .object(body), "seq": .int(seq), "session_id": .string(uid),
            "session_uid": .string(uid), "source": .string("daemon"), "ts": .string("2026-11-29T16:13:00.000Z"),
        ]
        return try JSONDecoder().decode(Event.self, from: Data(JSONValue.object(object).canonicalJSONString.utf8))
    }

    private func sent(_ id: String, state: String = "not_yet_sent", at: String = "2026-11-29T16:12:00.000Z") throws
        -> Event
    {
        try event(
            "mail_sent",
            [
                "message_id": .string(id), "to_uid": .string("01M8HNA5DGHCD770KS8Z1RABFE"), "to_computer": .string("lumen5090"),
                "to_project": .string("router"), "text": .string("Which checkpoint?"), "at": .string(at), "state": .string(state),
            ])
    }

    private func change(_ id: String, _ state: String, at: String) throws -> Event {
        try event("mail_state", ["message_id": .string(id), "state": .string(state), "at": .string(at)])
    }

    private func received(_ id: String) throws -> Event {
        try event(
            "mail_received",
            [
                "message_id": .string(id), "from_uid": .string("u1"), "from_computer": .string("lumen5090"),
                "from_project": .string("router"), "text": .string("The default one."), "at": .string("2026-11-29T16:14:00.000Z"),
            ])
    }

    private func notices(_ items: [TimelineItem]) -> [NoticeItem] {
        items.compactMap { if case .notice(let n) = $0.content { n } else { nil } }
    }

    func testASentMessageStandsAtItsLatestState() throws {
        let items = TimelineBuilder.build([
            try sent("m1"), try change("m1", "sent", at: "2026-11-29T16:12:30.000Z"),
            try change("m1", "delivered", at: "2026-11-29T16:13:00.000Z"),
        ])
        let rows = notices(items)
        XCTAssertEqual(rows.count, 1, "one row; its state changes draw none")
        let mail = try XCTUnwrap(rows[0].sentMail)
        XCTAssertEqual(mail.messageID, "m1")
        XCTAssertEqual(mail.toUID, "01M8HNA5DGHCD770KS8Z1RABFE")
        XCTAssertEqual(mail.toComputer, "lumen5090")
        XCTAssertEqual(mail.toProject, "router")
        XCTAssertEqual(mail.text, "Which checkpoint?")
        XCTAssertEqual(mail.state, .delivered)
        XCTAssertEqual(mail.at, ISO8601.parse("2026-11-29T16:13:00.000Z"))
        XCTAssertEqual(rows[0].title, "Message to a session in router on lumen5090")
    }

    /// A state for a message whose row isn't on these pages draws nothing.
    func testAStateWithoutItsMessageDrawsNothing() throws {
        XCTAssertTrue(notices(TimelineBuilder.build([try change("m9", "delivered", at: "2026-11-29T16:13:00.000Z")])).isEmpty)
    }

    func testAReadMessageIsItsBox() throws {
        let rows = notices(TimelineBuilder.build([try received("m2")]))
        let fact = try XCTUnwrap(rows.first?.receivedMail)
        XCTAssertEqual(fact.messageID, "m2")
        XCTAssertEqual(fact.fromProject, "router")
        XCTAssertEqual(fact.text, "The default one.")
    }

    // MARK: The rows a daemon that files its mail draws

    /// A Codex call of a CodeConnect tool, its result as ccd words it ("Message <id> …").
    private func codexToolCall(_ tool: String, result: String = "", server: String = "codeconnect") throws -> Event {
        seq += 1
        let content: [JSONValue] = result.isEmpty ? [] : [.object(["type": .string("text"), "text": .string(result)])]
        let object: [String: JSONValue] = [
            "kind": .string("codex_mcpToolCall"),
            "payload": .object([
                "tool": .string(tool), "server": .string(server), "status": .string("completed"),
                "arguments": .object([:]), "result": .object(["content": .array(content)]),
            ]),
            "seq": .int(seq), "session_id": .string(uid), "session_uid": .string(uid), "source": .string("codex"),
            "ts": .string("2026-11-29T16:13:00.000Z"), "item_id": .string("exec-\(seq)"),
        ]
        return try JSONDecoder().decode(Event.self, from: Data(JSONValue.object(object).canonicalJSONString.utf8))
    }

    private func report(messageID: String, mailed: Bool = true) throws -> Event {
        try event(
            "report",
            [
                "from_uid": .string("01M8HNA4KC4YBV951C1Q2CWV81"), "outcome": .string("finished"),
                "at": .string("2026-11-29T16:14:00.000Z"), "text": .string("Done."), "commits": .int(2),
                "branch": .string("cc/settings-alpha"), "uncommitted": .bool(false), "mailed": .bool(mailed),
                "message_id": .string(messageID),
            ])
    }

    /// A session's first exchange, in the log's order: looking up the sessions, a read with nothing waiting, a denied
    /// send, the wake and (after another call) the read that filed a message, the send that filed one. Only the messages
    /// and the other call stand.
    func testTheFirstExchangeLeavesOnlyItsMessages() throws {
        let items = TimelineBuilder.build([
            try codexToolCall("msg_sessions", result: "01M8 · router · lumen5090"),
            try codexToolCall("msg_read", result: "No new messages."),
            try codexToolCall("msg_send", result: "The person denied this."),
            try event(
                "mail_sent",
                [
                    "message_id": .string("card:r1"), "to_uid": .string("u9"), "to_computer": .string("studio"),
                    "text": .string("Hi"), "at": .string("2026-11-29T16:11:00.000Z"), "state": .string("not_sent"),
                ]),
            try event("mail_nudge", ["message": .string("You have CodeConnect messages.")]),
            try codexToolCall("search", result: "found", server: "docs"),
            try codexToolCall("msg_read", result: "Message m2 from u1@lumen5090:\nThe default one."), try received("m2"),
            try codexToolCall("msg_send"), try sent("m3"),
        ])
        let rows = TimelineBuilder.withoutMailRows(items).map { row -> String in
            switch row.content {
            case .tool(let tool): return tool.name
            case .notice(let notice): return notice.sentMail?.messageID ?? notice.receivedMail?.messageID ?? notice.title
            default: return "other"
            }
        }
        XCTAssertEqual(rows, ["card:r1", "mcp__docs__search", "m2", "m3"])
    }

    /// A message whose words say "Message <something> " is still the one message its header names.
    func testAMessagesOwnWordsNameNoOtherMessage() throws {
        let items = TimelineBuilder.build([
            try event("mail_nudge", ["message": .string("You have CodeConnect messages.")]),
            try codexToolCall("msg_read", result: "Message m2 from u1@lumen5090:\nPlease check whether Message delivery works."),
            try received("m2"),
        ])
        XCTAssertEqual(notices(TimelineBuilder.withoutMailRows(items)).compactMap { $0.receivedMail?.messageID }, ["m2"])
        XCTAssertEqual(TimelineBuilder.withoutMailRows(items).count, 1)
        // Nor does a session's title, or a refused send's reason.
        let more = TimelineBuilder.build([
            try codexToolCall("msg_sessions", result: "01M8 · Message boxes · lumen5090"),
            try codexToolCall("msg_send", result: "Message m3 was refused: Message too large"),
            try sent("m3", state: "not_sent"),
        ])
        XCTAssertEqual(TimelineBuilder.withoutMailRows(more).count, 1)
    }

    /// A wake from before minor 74 keeps its place beside the read it led to, whatever mail call sits between them.
    func testAnEarlierWakeStaysWithItsRead() throws {
        let items = TimelineBuilder.build([
            try event("mail_nudge", ["message": .string("You have CodeConnect messages.")]),
            try codexToolCall("msg_sessions", result: "01M8 · router · lumen5090"),
            try codexToolCall("msg_read", result: "Message old1 from u9@lumen5090:\nFrom before the update."),
            try sent("m3"),
        ])
        XCTAssertEqual(TimelineBuilder.withoutMailRows(items).count, 3, "the wake, its read, the sent row")
    }

    func testMessagesStandForTheirToolRowsAndWakes() throws {
        // In the log's order: the wake and the read that filed a message, then the send that filed one, then any other
        // mail call. The messages stand for all of them.
        let items = TimelineBuilder.build([
            try event("mail_nudge", ["message": .string("You have CodeConnect messages.")]),
            try codexToolCall("msg_read", result: "Message m2 from u1@lumen5090:\nThe default one."), try received("m2"),
            try codexToolCall("msg_send", result: "Message m3 is in r@studio's inbox."), try sent("m3"),
            try codexToolCall("msg_sessions"),
        ])
        let rows = notices(TimelineBuilder.withoutMailRows(items))
        XCTAssertEqual(rows.map { $0.receivedMail?.messageID ?? $0.sentMail?.messageID }, ["m2", "m3"])
    }

    /// A report's message is drawn by its report row; a report never mailed draws no row; other mail keeps its box.
    func testAReportStandsForItsMessage() throws {
        let items = TimelineBuilder.build([
            try report(messageID: "m4"), try received("m4"), try received("m5"), try report(messageID: "m6", mailed: false),
        ])
        let rows = notices(TimelineBuilder.withoutMailRows(items))
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[0].receivedMail?.messageID, "m4")
        XCTAssertEqual(rows[0].report?.messageID, "m4")
        XCTAssertEqual(rows[1].receivedMail?.messageID, "m5")
        XCTAssertNil(rows[1].report)
    }

    /// A conversation with no message filed (from before minor 74) keeps the rows that carry its messages, and so does the
    /// part of one from before its first message filed.
    /// A session's first mail calls, before it has filed any mail, draw no row: Codex's `msg_sessions` and a read with
    /// nothing waiting carry no message (codeconnect's mcp.rs: "No new messages.").
    func testASessionsFirstMailCallsDrawNoRow() throws {
        let first = TimelineBuilder.build([
            try codexToolCall("msg_sessions", result: "1 session: r@studio"),
            try codexToolCall("msg_read", result: "No new messages."),
        ])
        XCTAssertEqual(TimelineBuilder.withoutMailRows(first).count, 0)
    }

    /// The same on Claude, from a real run's own events (`first-mail-call-wire.json`: a real Claude main's first msg_read
    /// call and its result, seqs 21 and 25 of the 0.19.38 run through a rig ccd at 33491a33, before the session had filed
    /// any mail): no row while it waits, none once it has read nothing.
    func testAClaudeSessionsFirstReadDrawsNoRow() throws {
        let url = try XCTUnwrap(Bundle(for: type(of: self)).url(forResource: "first-mail-call-wire", withExtension: "json"))
        let wire = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
        func recorded(_ key: String) throws -> Event {
            try JSONDecoder().decode(Event.self, from: Data(try XCTUnwrap(wire[key]).canonicalJSONString.utf8))
        }
        let call = try recorded("call"), result = try recorded("result")
        XCTAssertEqual(TimelineBuilder.withoutMailRows(TimelineBuilder.build([call])).count, 0, "while it waits")
        XCTAssertEqual(TimelineBuilder.withoutMailRows(TimelineBuilder.build([call, result])).count, 0, "once it has read")
    }

    func testWhatCameBeforeTheFirstMessageFiledKeepsItsRows() throws {
        let before = [
            try event("mail_nudge", ["message": .string("You have CodeConnect messages.")]),
            try codexToolCall("msg_read", result: "Message old1 from u9@lumen5090:\nFrom before the update."),
        ]
        XCTAssertEqual(TimelineBuilder.withoutMailRows(TimelineBuilder.build(before)).count, 2)
        let both = TimelineBuilder.build(
            before + [
                try codexToolCall("msg_send", result: "Message m3 is in r@studio's inbox."), try sent("m3"),
                try codexToolCall("msg_read", result: "Message m4 from u1@lumen5090:\nHi."), try received("m4"),
            ])
        let rows = TimelineBuilder.withoutMailRows(both)
        // The two earlier rows, then only the sent row and the box.
        let kinds = rows.map { row -> String in
            switch row.content {
            case .tool(let tool): return tool.name
            case .notice(let notice): return notice.sentMail?.messageID ?? notice.receivedMail?.messageID ?? notice.title
            default: return "other"
            }
        }
        XCTAssertEqual(kinds, [NoticeItem.mailWake.title, "mcp__codeconnect__msg_read", "m3", "m4"])
    }

    /// Claude's spelling of the mail tools goes too; any other tool, CodeConnect's own included, stays.
    func testOnlyTheMailToolsGo() throws {
        func claudeTool(_ name: String, _ id: String) throws -> Event {
            seq += 1
            let object: [String: JSONValue] = [
                "kind": .string("agent_message"),
                "payload": .object(["message": .object(["content": .array([
                    .object(["id": .string(id), "input": .object([:]), "name": .string(name), "type": .string("tool_use")]),
                ])])]),
                "seq": .int(seq), "session_id": .string(uid), "session_uid": .string(uid), "source": .string("sdk"),
                "ts": .string("2026-11-29T16:13:00.000Z"), "item_id": .string("i\(seq)"),
            ]
            return try JSONDecoder().decode(Event.self, from: Data(JSONValue.object(object).canonicalJSONString.utf8))
        }
        let items = TimelineBuilder.build([
            try sent("m1"), try claudeTool("mcp__codeconnect__msg_send", "t1"), try claudeTool("Bash", "t2"),
            try claudeTool("mcp__codeconnect__sessions_start", "t3"),
        ])
        let tools = TimelineBuilder.withoutMailRows(items).compactMap { if case .tool(let t) = $0.content { t.name } else { nil } }
        XCTAssertEqual(tools, ["Bash", "mcp__codeconnect__sessions_start"])
    }

    /// A message to another computer names no project.
    func testAMessageToAnotherComputerNamesNoProject() throws {
        let e = try event(
            "mail_sent",
            [
                "message_id": .string("m7"), "to_uid": .string("u9"), "to_computer": .string("studio"),
                "text": .string("Hi"), "at": .string("2026-11-29T16:12:00.000Z"), "state": .string("not_sent"),
            ])
        let row = try XCTUnwrap(notices(TimelineBuilder.build([e])).first)
        XCTAssertNil(row.sentMail?.toProject)
        XCTAssertEqual(row.sentMail?.state, .notSent)
        XCTAssertEqual(row.title, "Message to a session on studio")
    }

    /// An app that draws no box or row for a message draws none of the notices, and keeps the tool rows.
    func testAnAppThatDrawsNoBoxesDrawsNoMailNotices() throws {
        let items = TimelineBuilder.build([try codexToolCall("msg_send"), try sent("m3"), try received("m2")])
        let rows = TimelineBuilder.drawn(items)
        XCTAssertEqual(rows.count, 1)
        guard case .tool = rows.first?.content else { return XCTFail("\(rows)") }
        XCTAssertEqual(TimelineBuilder.drawn(items, keepingMail: true).count, 3)
    }

    // MARK: Words

    func testTheSentRowAndItsStates() throws {
        let at = try XCTUnwrap(ISO8601.parse("2026-11-29T16:13:00.000Z"))
        let time = at.formatted(.dateTime.hour().minute())
        XCTAssertEqual(MessageWords.messageTo("Retry the router on 5xx", project: "local-ai", computer: "lumen5090"), "Message to “Retry the router on 5xx”")
        XCTAssertEqual(MessageWords.messageTo(nil, project: "local-ai", computer: "lumen5090"), "Message to a session in local-ai on lumen5090")
        XCTAssertEqual(MessageWords.messageTo(nil, project: nil, computer: "lumen5090"), "Message to a session on lumen5090")
        XCTAssertEqual(
            [MailLabel.sent, .delivered, .notYetSent, .notSent, .notDelivered].map { MessageWords.state($0, at: at) },
            ["Sent \(time)", "Delivered \(time)", "Not yet sent", "Not sent", "Not delivered"])
        XCTAssertEqual(MessageWords.place(project: "local-ai", branch: "router-retry", computer: "lumen5090"), "local-ai › router-retry · lumen5090")
        XCTAssertEqual(MessageWords.place(project: "local-ai", branch: nil, computer: "lumen5090"), "local-ai · lumen5090")
    }
}
