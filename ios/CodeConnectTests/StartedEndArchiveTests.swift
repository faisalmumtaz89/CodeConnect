import XCTest

@testable import CodeConnectKit

/// Ending and archiving a session that started sessions, and a session another one started (board 53, r3-rules'
/// "Ending and archiving"): the cards' words, which started sessions stay with a main's Archive and why, and a project's
/// Archive taking a started session before the session that started it.
final class StartedEndArchiveTests: XCTestCase {
    private func row(_ id: String, title: String, startedBy: String? = nil, status: FleetStatus = .ended) throws -> FleetRow {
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

    /// Board 53: ending a started session says its main gets the report (only while it has a last message the main
    /// hasn't been sent) and merges the work, and never that it joins its project's earlier sessions (it stays under
    /// its main).
    func testEndingAStartedSessionSaysItsMainGetsItsReport() {
        let ask = StartedSessionWords.endAsk(
            "Devices pane", agent: "Claude", main: "Rebuild Settings to the new design", reports: true)
        XCTAssertEqual(ask.title, "End “Devices pane”?")
        XCTAssertEqual(ask.items.map(\.words), [
            "Claude stops", "The session moves to Ended", "“Rebuild Settings to the new design” gets its report",
        ])
        let reported = StartedSessionWords.endAsk(
            "Devices pane", agent: "Claude", main: "Rebuild Settings to the new design", reports: false)
        XCTAssertEqual(reported.items.map(\.words), ["Claude stops", "The session moves to Ended"])
        XCTAssertEqual([reported.title, reported.note, reported.confirm], [ask.title, ask.note, ask.confirm])
        XCTAssertEqual(
            ask.note,
            "Its branch and worktree stay, uncommitted changes included. “Rebuild Settings to the new design” merges the work when it chooses.")
        XCTAssertEqual([ask.cancel, ask.confirm], ["Cancel", "End Session"])
    }

    /// Ending a main whose started sessions are still open: the shipped card, with one line that they end too; with
    /// none open, the shipped card as it is.
    func testEndingAMainNamesTheStartedSessionsThatEndToo() {
        let shipped = FleetWords.endAsk("Rebuild Settings", agent: "Claude", then: FleetWords.joinsEarlier)
        let two = StartedSessionWords.endMainAsk("Rebuild Settings", agent: "Claude", open: ["Devices pane", "Folders pane"])
        XCTAssertEqual(two.items.map(\.words), shipped.items.map(\.words) + [
            "Its started sessions end too: “Devices pane”, “Folders pane”",
        ])
        XCTAssertEqual([two.title, two.note, two.confirm], [shipped.title, shipped.note, shipped.confirm])
        XCTAssertEqual(
            StartedSessionWords.endMainAsk("Rebuild Settings", agent: "Claude", open: ["Devices pane"]).items.last?.words,
            "Its started session ends too: “Devices pane”")
        XCTAssertEqual(StartedSessionWords.endMainAsk("Rebuild Settings", agent: "Claude", open: []), shipped)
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

    /// A project's Archive takes a started session before the session that started it, so the main's own Archive finds
    /// it already gone and none is archived twice (U14).
    func testAProjectsArchiveTakesStartedSessionsBeforeTheirMain() throws {
        let rows = try [row("m", title: "Main"), row("a", title: "Child", startedBy: "m"), row("x", title: "Other")]
        let plan = ArchiveEnded(rows, gits: ["m": try git(), "a": try git(), "x": try git()])
        XCTAssertEqual(plan.going.map(\.key), ["a", "m", "x"])
    }
}
