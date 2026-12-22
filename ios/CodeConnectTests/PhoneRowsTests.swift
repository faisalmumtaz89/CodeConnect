@testable import CodeConnect
@testable import CodeConnectKit
import XCTest

/// The phone's rows (`PhoneRows.drawn`): the report of a session a person stopped at an older computer, which was
/// never mailed (`mailed: false`, no text), draws nothing on the main, never a received box, whether or not the main has read other messages.
final class PhoneRowsTests: XCTestCase {
    private let uid = "01M8HNA10Z5QM6XNW42GFNC0Q7"
    private var seq: Int64 = 0

    private func notice(_ type: String, _ payload: [String: JSONValue]) throws -> Event {
        seq += 1
        var body = payload
        body["notification_type"] = .string(type)
        let object: [String: JSONValue] = [
            "kind": .string("notification"), "payload": .object(body), "seq": .int(seq), "session_id": .string(uid),
            "session_uid": .string(uid), "source": .string("daemon"), "ts": .string("2026-11-29T16:13:00.000Z"),
        ]
        return try JSONDecoder().decode(Event.self, from: Data(JSONValue.object(object).canonicalJSONString.utf8))
    }

    private func endedReport() throws -> Event {
        try notice(
            "report",
            [
                "from_uid": .string("01M8HNA4KC4YBV951C1Q2CWV81"), "outcome": .string("stopped"),
                "at": .string("2026-11-29T16:14:00.000Z"), "text": .string(""), "commits": .int(0),
                "branch": .string("cc/settings-alpha"), "uncommitted": .bool(false), "mailed": .bool(false),
            ])
    }

    private func received(_ id: String) throws -> Event {
        try notice(
            "mail_received",
            [
                "message_id": .string(id), "from_uid": .string("u1"), "from_computer": .string("lumen5090"),
                "from_project": .string("router"), "text": .string("The default one."),
                "at": .string("2026-11-29T16:14:00.000Z"),
            ])
    }

    private func notices(_ items: [TimelineItem]) -> [NoticeItem] {
        items.compactMap { if case .notice(let n) = $0.content { n } else { nil } }
    }

    func testAnEndNeverMailedDrawsNothing() throws {
        let alone = notices(PhoneRows.drawn(TimelineBuilder.build([try endedReport()]), agent: .claude))
        XCTAssertTrue(alone.allSatisfy { $0.report == nil && $0.receivedMail == nil }, "\(alone)")
        let afterMail = notices(PhoneRows.drawn(TimelineBuilder.build([try received("m1"), try endedReport()]), agent: .claude))
        XCTAssertEqual(afterMail.compactMap { $0.receivedMail?.messageID }, ["m1"])
        XCTAssertTrue(afterMail.allSatisfy { $0.report == nil }, "\(afterMail)")
    }
}
