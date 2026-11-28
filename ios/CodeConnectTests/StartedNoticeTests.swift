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

    /// What a started session's row in the block says it is doing: waiting on you, the tool it is on, else its own
    /// sentence, else its status.
    func testABlockRowSaysWhatItIsDoing() throws {
        let json = #"{"session_uid":"c","session_id":"c","cwd":"/w","lifecycle":"live","link":"attached","last_seq":1,"created_at":"2026-11-28T12:00:00.000Z","updated_at":"2026-11-28T12:00:00.000Z"}"#
        let summary = try JSONDecoder().decode(SessionSummary.self, from: Data(json.utf8))
        func row(_ status: FleetStatus, _ subtitle: String, _ activity: FleetActivity?) -> FleetRow {
            FleetRow(
                summary: summary, status: status, subtitle: subtitle, activity: activity,
                label: RunLabel(project: "w", qualifier: nil), capability: .control, blockedCount: 1, lastActivityAt: nil,
                cachedAt: nil, machineID: nil, machineName: nil)
        }
        XCTAssertEqual(StartAskWords.doing(row(.blocked, "", FleetActivity(tool: "Bash", argument: "xcodebuild"))), "Waiting for you · Bash xcodebuild")
        XCTAssertEqual(StartAskWords.doing(row(.running, "", FleetActivity(tool: "Edit", argument: "DevicesPane.swift"))), "Edit DevicesPane.swift")
        XCTAssertEqual(StartAskWords.doing(row(.running, "Reading the panes", nil)), "Reading the panes")
        XCTAssertEqual(StartAskWords.doing(row(.done, "", nil)), "Done")
    }

    /// A reported session's card says what it left while it rests, and what it is doing once it works again.
    func testABlockLineFollowsTheSessionOnceReported() throws {
        let json = #"{"session_uid":"c","session_id":"c","cwd":"/w","lifecycle":"live","link":"attached","last_seq":1,"created_at":"2026-11-28T12:00:00.000Z","updated_at":"2026-11-28T12:00:00.000Z"}"#
        let summary = try JSONDecoder().decode(SessionSummary.self, from: Data(json.utf8))
        func row(_ status: FleetStatus) -> FleetRow {
            FleetRow(
                summary: summary, status: status, subtitle: "", activity: FleetActivity(tool: "Edit", argument: "Pane.swift"),
                label: RunLabel(project: "w", qualifier: nil), capability: .control, blockedCount: 0, lastActivityAt: nil,
                cachedAt: nil, machineID: nil, machineName: nil)
        }
        let report = NoticeItem.Report(
            fromUID: "c", outcome: "finished", at: Date(timeIntervalSince1970: 1_800_000_000), text: "", commits: 1,
            branch: "cc/w", uncommitted: false)
        XCTAssertEqual(StartAskWords.blockLine(row(.done), report: report), "Finished · 1 commit on cc/w")
        XCTAssertEqual(StartAskWords.blockLine(row(.idle), report: report), "Finished · 1 commit on cc/w")
        XCTAssertEqual(StartAskWords.blockLine(row(.running), report: report), "Edit Pane.swift")
        XCTAssertEqual(StartAskWords.blockLine(row(.blocked), report: report), "Waiting for you · Edit Pane.swift")
        XCTAssertEqual(StartAskWords.blockLine(row(.running), report: nil), "Edit Pane.swift")
    }
}

