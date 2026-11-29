import XCTest

@testable import CodeConnectKit

/// A session another session started (`started_by`, minor 73): its summary names that session, and its Changes panel's
/// state line says nothing of pushing, since the session that started it merges its branch on the same computer.
final class StartedByTests: XCTestCase {
    /// ccd's own listing of a session and the one it started (`r3-start-ask.json`, `sessions_with_started_by`).
    func testASummaryNamesTheSessionThatStartedIt() throws {
        let url = try XCTUnwrap(
            Bundle(for: type(of: self)).url(forResource: "r3-start-ask", withExtension: "json"),
            "r3-start-ask.json is not in the test bundle (checked in at ios/CodeConnectTests/Resources/)")
        let root = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
        let listing = try XCTUnwrap(root.objectValue?["sessions_with_started_by"])
        let sessions = try JSONDecoder().decode([SessionSummary].self, from: JSONEncoder().encode(listing))
        XCTAssertEqual(sessions.count, 2)
        XCTAssertNil(sessions[0].startedBy, "the session that started it")
        XCTAssertEqual(sessions[1].startedBy, StartedBy(sessionUID: sessions[0].sessionUID), "the session it started")
    }

    /// Whether ending it reports a last message its main hasn't been sent (`report_pending`): absent, it doesn't.
    func testAStartedSessionSaysWhetherItsReportIsPending() throws {
        func by(_ json: String) throws -> StartedBy { try JSONDecoder().decode(StartedBy.self, from: Data(json.utf8)) }
        XCTAssertTrue(try by(#"{"session_uid":"m","report_pending":true}"#).reportPending)
        XCTAssertFalse(try by(#"{"session_uid":"m","report_pending":false}"#).reportPending)
        XCTAssertFalse(try by(#"{"session_uid":"m"}"#).reportPending)
    }

    private func git(ahead: Int, pushed: Bool) throws -> RunGit {
        let json = #"""
            {"branch":"cc/settings-devices","head_oid":"1234567",
             "base":{"name":"cc/settings","remote":"","ref":"refs/heads/cc/settings"},
             "changed":{"files":0,"added":0,"removed":0,"complete":true},"ahead":\#(ahead),
             "pushed":\#(pushed),"unmerged":false,"read_at":"2026-11-28T12:00:00Z"}
            """#
        return try JSONDecoder().decode(RunGit.self, from: Data(json.utf8))
    }

    func testAStartedSessionsStateLineSaysNothingOfPushing() throws {
        XCTAssertEqual(ChangesWords.state(try git(ahead: 4, pushed: false), started: true), "4 commits")
        XCTAssertEqual(ChangesWords.state(try git(ahead: 1, pushed: true), started: true), "1 commit")
        XCTAssertEqual(
            ChangesWords.state(try git(ahead: 4, pushed: false)), "4 commits · not pushed", "any other session says it")
    }
}
