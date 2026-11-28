import XCTest

@testable import CodeConnectKit

/// The main's note that its ask started sessions (Release 3, 50), against ccd's own bytes (`r3-started.json`, recorded
/// from the R3 kit's rig ccd and copied here byte for byte): "Started N sessions from <sha> · you approved at <time>",
/// holding the sessions it started for the block under it.
final class StartedNoticeTests: XCTestCase {

    /// A recorded notice as an event. The recording keeps each event's own fields; the two an app's event also carries
    /// (its run's name and its source) are added as ccd sends them for a run it started: the name is the uid.
    private func event(_ key: String) throws -> Event {
        let url = try XCTUnwrap(Bundle(for: type(of: self)).url(forResource: "r3-started", withExtension: "json"))
        let wire = try XCTUnwrap(try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url)).objectValue)
        var event = try XCTUnwrap(wire[key]?.objectValue)
        event["session_id"] = event["session_uid"]
        event["source"] = .string("daemon")
        return try JSONDecoder().decode(Event.self, from: Data(JSONValue.object(event).canonicalJSONString.utf8))
    }

    func testTheStartedNoticeNamesTheCommitAndHoldsTheSessions() throws {
        for key in ["claude_main_sessions_started", "codex_main_sessions_started"] {
            let started = try event(key)
            let notices = TimelineBuilder.build([started]).compactMap { item -> NoticeItem? in
                if case .notice(let notice) = item.content { return notice } else { return nil }
            }
            let notice = try XCTUnwrap(notices.first, key)
            let at = try XCTUnwrap(ISO8601.parse(try XCTUnwrap(started.payload["approved_at"]?.stringValue)))
            let sha = String(try XCTUnwrap(started.payload["oid"]?.stringValue).prefix(7))
            XCTAssertEqual(notice.title, "Started 2 sessions from \(sha) · you approved at \(at.formatted(.dateTime.hour().minute()))")
            XCTAssertEqual(notice.started, started.payload["session_uids"]?.arrayValue?.compactMap(\.stringValue))
            XCTAssertEqual(notice.started.count, 2)
        }
    }

    func testOneSessionIsCountedAsOne() {
        let at = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(
            StartAskWords.started(1, sha: "dff7bab49f", at: at),
            "Started 1 session from dff7bab · you approved at \(at.formatted(.dateTime.hour().minute()))")
    }
}
