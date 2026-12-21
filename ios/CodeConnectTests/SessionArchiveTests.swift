import XCTest

@testable import CodeConnectKit

/// Whether a session can be archived, from its repository as its computer read it, by Archive Session's own rule.
final class SessionArchiveTests: XCTestCase {
    private func row(_ id: String, title: String) throws -> FleetRow {
        let json = """
            {"session_uid":"\(id)","session_id":"\(id)","cwd":"/src/web/.claude/worktrees/\(id)","lifecycle":"exited",\
            "link":"attached","last_seq":3,"created_at":"2026-07-31T09:14:00.000Z","updated_at":"2026-07-31T09:14:00.000Z",\
            "title":"\(title)","in_worktree":true}
            """
        let summary = try JSONDecoder().decode(SessionSummary.self, from: Data(json.utf8))
        return FleetRow(
            summary: summary, status: .done, subtitle: "", activity: nil, label: RunLabel(project: "web", qualifier: nil),
            capability: .control, blockedCount: 0, lastActivityAt: nil, cachedAt: nil, machineID: "m1", machineName: "Studio")
    }

    private func git(files: Int = 0, ahead: Int = 0, base: Bool = true) throws -> RunGit {
        let baseJSON = base ? #""base":{"name":"main","remote":"origin","ref":"refs/remotes/origin/main"},"# : ""
        let json = #"""
            {"branch":"fix/x","head_oid":"1234567",\#(baseJSON)
             "changed":{"files":\#(files),"added":0,"removed":0,"complete":true},"ahead":\#(ahead),
             "pushed":false,"unmerged":false,"read_at":"2026-11-26T12:00:00Z"}
            """#
        return try JSONDecoder().decode(RunGit.self, from: Data(json.utf8))
    }

    /// A clean worktree whose commits are on its base goes; uncommitted changes, commits not on the base, or no base known
    /// keep a session, named with why.
    func testOnlyAWorktreeWithNothingToLoseGoes() throws {
        guard case .goes(let target) = SessionArchive(try row("a", title: "Merged fix"), git: try git()) else {
            return XCTFail("a clean, merged worktree stays")
        }
        XCTAssertEqual([target.key, target.branch, target.headOID], ["a", "fix/x", "1234567"])
        XCTAssertEqual(
            SessionArchive(try row("b", title: "Half done"), git: try git(files: 2)),
            .stays("“Half done” has uncommitted changes, so it stays."))
        XCTAssertEqual(
            SessionArchive(try row("c", title: "Unmerged work"), git: try git(ahead: 3)),
            .stays("“Unmerged work” has commits not on its base, so it stays."))
        XCTAssertEqual(
            SessionArchive(try row("e", title: "Local only"), git: try git(base: false)),
            .stays("“Local only” has no base branch known, so it stays."))
    }
}
