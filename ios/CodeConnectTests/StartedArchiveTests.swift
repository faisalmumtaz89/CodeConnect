import XCTest

@testable import CodeConnectKit

/// Archiving a session that started sessions (board 53, r3-rules' "Ending and archiving"): the card's words, and which
/// started sessions stay with a main's Archive and why.
final class StartedArchiveTests: XCTestCase {
    private func row(_ id: String, title: String, startedBy: String? = nil, status: FleetStatus = .done) throws -> FleetRow {
        let by = startedBy.map { #","started_by":{"session_uid":"\#($0)"}"# } ?? ""
        let json = """
            {"session_uid":"\(id)","session_id":"\(id)","cwd":"/src/web/.claude/worktrees/\(id)","lifecycle":"exited",\
            "link":"attached","last_seq":3,"created_at":"2026-11-28T09:14:00.000Z","updated_at":"2026-11-28T09:14:00.000Z",\
            "title":"\(title)","in_worktree":true\(by)}
            """
        let summary = try JSONDecoder().decode(SessionSummary.self, from: Data(json.utf8))
        return FleetRow(
            summary: summary, status: status, subtitle: "", activity: nil, label: RunLabel(project: "web", qualifier: nil),
            capability: .control, blockedCount: 0, lastActivityAt: nil, cachedAt: nil, machineID: "m1", machineName: "Studio")
    }

    private func git(files: Int = 0, ahead: Int? = 0, mergedHead: String? = nil) throws -> RunGit {
        let aheadJSON = ahead.map { #","ahead":\#($0)"# } ?? ""
        let pr = mergedHead.map {
            #","pr":{"number":412,"url":"https://example.com/pull/412","state":"merged","base":"cc/settings","head_oid":"\#($0)"}"#
        } ?? ""
        let json = #"""
            {"branch":"cc/settings-devices","head_oid":"1234567",
             "base":{"name":"cc/settings","remote":"","ref":"refs/heads/cc/settings"},
             "changed":{"files":\#(files),"added":0,"removed":0,"complete":true}\#(aheadJSON)\#(pr),
             "pushed":false,"unmerged":false,"read_at":"2026-11-28T12:00:00Z"}
            """#
        return try JSONDecoder().decode(RunGit.self, from: Data(json.utf8))
    }

    func testParentArchiveNamesTheChildWhosePullRequestMergedAtItsCurrentHead() throws {
        let merged = try row("merged", title: "Devices pane", startedBy: "main")
        let advanced = try row("advanced", title: "Folders pane", startedBy: "main")
        let plan = StartedArchive([merged, advanced], gits: [
            merged.id: try git(ahead: 2, mergedHead: "1234567"),
            advanced.id: try git(ahead: 2, mergedHead: "7654321"),
        ])
        let ask = StartedSessionWords.archiveMainAsk("Settings", agent: "Claude", plan: plan, branch: "cc/settings")
        XCTAssertEqual(ask.items.last?.words, "Archives its started sessions already merged into cc/settings: “Devices pane”")
        XCTAssertEqual(plan.staying, ["Folders pane · 2 commits not merged"])
    }

    /// A main's Archive takes its started sessions already merged into its branch; one working (a turn running or a
    /// card open, V3b), with changes, with commits the branch lacks, or not read, stays, named on the card with why.
    func testArchivingAMainNamesTheStartedSessionsThatStay() throws {
        let children = try [
            row("a", title: "Merged pane", startedBy: "m"),
            row("b", title: "Devices pane", startedBy: "m"),
            row("c", title: "Folders pane", startedBy: "m"),
            row("d", title: "Busy pane", startedBy: "m", status: .running),
            row("e", title: "Asking pane", startedBy: "m", status: .blocked),
            row("f", title: "Far pane", startedBy: "m"),
        ]
        let plan = StartedArchive(
            children,
            gits: ["a": try git(), "b": try git(ahead: 4), "c": try git(files: 2), "d": try git(), "e": try git()])
        XCTAssertTrue(plan.goes)
        XCTAssertEqual(plan.staying, [
            "Devices pane · 4 commits not merged", "Folders pane · has uncommitted changes", "Busy pane · is working",
            "Asking pane · is working", "Far pane · couldn’t be read",
        ])
        let ask = StartedSessionWords.archiveMainAsk("Rebuild Settings", agent: "Claude", plan: plan, branch: "cc/settings")
        let shipped = FleetWords.archiveAsk("Rebuild Settings", agent: "Claude")
        XCTAssertEqual(ask.items.map(\.words), shipped.items.map(\.words) + [
            "Archives its started sessions already merged into cc/settings: “Merged pane”",
        ])
        XCTAssertEqual(ask.note, ([shipped.note] + plan.staying).joined(separator: "\n"))
        XCTAssertEqual(StartedArchive([try row("b", title: "One", startedBy: "m")], gits: ["b": try git(ahead: 1)]).staying,
                       ["One · 1 commit not merged"])
        let none = StartedArchive([try row("b", title: "One", startedBy: "m")], gits: ["b": try git(ahead: 1)])
        XCTAssertFalse(none.goes)
        XCTAssertEqual(
            StartedSessionWords.archiveMainAsk("Rebuild Settings", agent: "Claude", plan: none, branch: "cc/settings").items,
            shipped.items, "nothing goes with it: no line saying it does")
    }
}
