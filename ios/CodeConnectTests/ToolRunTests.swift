import XCTest

@testable import CodeConnectKit

/// Runs of tool calls fold into one row, Orca's way ("Read 3 files and ran 2 commands"), on both apps
/// (`ConversationRows`, `ToolItem.category`, `SessionWords.run`).
final class ToolRunTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    // MARK: What kind of call each is, from the events

    private func event(_ seq: Int, _ kind: String, _ source: String, _ payload: String) throws -> Event {
        let json = """
            {"seq":\(seq),"session_uid":"s","session_id":"s","ts":"2027-01-15T08:00:0\(seq % 10).000Z",\
            "kind":"\(kind)","source":"\(source)","payload":\(payload)}
            """
        return try JSONDecoder().decode(Event.self, from: Data(json.utf8))
    }

    private func categories(_ events: [Event]) -> [ToolItem.Category] {
        TimelineBuilder.build(events).compactMap { item in
            if case .tool(let tool) = item.content { return tool.category }
            return nil
        }
    }

    func testClaudesToolsAreKnownByNameAsOrcasWordTableReadsThem() throws {
        var events: [Event] = []
        for (index, (name, input)) in [
            ("Read", #"{"file_path":"/w/a.swift"}"#), ("Grep", #"{"pattern":"TODO"}"#), ("Glob", #"{"pattern":"*.md"}"#),
            ("LS", #"{"path":"/w"}"#), ("NotebookRead", #"{"notebook_path":"/w/n.ipynb"}"#), ("Edit", #"{"file_path":"/w/a"}"#),
        ].enumerated() {
            events.append(try event(2 * index + 1, "tool_call", "hook",
                #"{"tool_use_id":"t\#(index)","tool_name":"\#(name)","tool_input":\#(input)}"#))
            events.append(try event(2 * index + 2, "tool_result", "hook",
                #"{"tool_use_id":"t\#(index)","tool_name":"\#(name)","tool_response":"ok"}"#))
        }
        XCTAssertEqual(categories(events), [.read, .search, .search, .other, .other, .edit])
        func of(_ name: String) -> ToolItem.Category {
            ToolItem.Category.of(name: name, source: .sdk, acpKind: nil, input: nil)
        }
        XCTAssertEqual(
            ["Bash", "Write", "NotebookEdit", "WebSearch", "WebFetch", "Task", "Agent", "TodoWrite", "mcp__end__finish",
             "Skill"].map(of),
            [.command, .edit, .edit, .web, .web, .agent, .agent, .plan, .mcp, .other])
    }

    /// As ccd files agy's calls: the call carries the kind agy gave it, and a completion that does not repeat it is
    /// filed as `other`.
    func testAnAntigravityCallIsKnownOnlyByTheKindItsAgentGaveIt() throws {
        let events = [
            try event(1, "tool_call", "acp", #"{"tool_use_id":"c1","tool_name":"Read","kind":"read","tool_input":{}}"#),
            try event(2, "tool_result", "acp",
                #"{"tool_use_id":"c1","tool":"other","status":"completed","aggregated_output":"text"}"#),
            // A call of no known kind is named by its title, which may well say "Read": it is no read.
            try event(3, "tool_call", "acp", #"{"tool_use_id":"c2","tool_name":"Read","tool_input":{}}"#),
            try event(4, "tool_result", "acp",
                #"{"tool_use_id":"c2","tool":"other","status":"completed","aggregated_output":"text"}"#),
        ]
        XCTAssertEqual(categories(events), [.read, .other])
        XCTAssertEqual(
            ["execute", "edit", "search", "delete", "fetch", nil].map {
                ToolItem.Category.of(name: "Run", source: .acp, acpKind: $0, input: nil)
            },
            [.command, .edit, .search, .other, .other, .other])
    }

    /// agy's read as it really comes (Kit G's read capture, 2026-11-30): its input names the file as `Path`, and the
    /// row names the file.
    func testAnAntigravityReadNamesItsFile() throws {
        let events = [
            try event(1, "tool_call", "acp", #"{"tool_use_id":"c1","tool_name":"Read","kind":"read","tool_input":{"EndLine":5,"Path":"/w/proj/NOTE.txt","StartLine":1}}"#),
            try event(2, "tool_result", "acp",
                #"{"tool_use_id":"c1","tool":"read","status":"completed","aggregated_output":"1: first line"}"#),
        ]
        let tools = TimelineBuilder.build(events).compactMap { item -> ToolItem? in
            if case .tool(let tool) = item.content { return tool }
            return nil
        }
        XCTAssertEqual(tools.map(\.argument), ["/w/proj/NOTE.txt"])
        XCTAssertEqual(tools.map(\.status), [.succeeded])
        XCTAssertEqual(tools.map(\.category), [.read])
    }

    /// Orca's rule: the actions Codex parsed name the kind when they all agree, an action of no known kind skipped.
    func testACodexCommandTakesTheKindItsParsedActionsAgreeOn() throws {
        let events = [
            try event(1, "tool_call", "codex",
                #"{"tool_use_id":"x1","tool_name":"command","tool_input":{"command":"cat README.md","command_actions":[{"type":"read","command":"cat README.md","name":"README.md","path":"README.md"}]}}"#),
            try event(2, "tool_result", "codex",
                #"{"tool_use_id":"x1","tool":"command","status":"completed","exit_code":0,"aggregated_output":"hi"}"#),
        ]
        XCTAssertEqual(categories(events), [.read])
        func of(_ actions: String) -> ToolItem.Category {
            let input = try? JSONDecoder().decode(JSONValue.self, from: Data(#"{"command_actions":\#(actions)}"#.utf8))
            return ToolItem.Category.of(name: "command", source: .codex, acpKind: nil, input: input)
        }
        XCTAssertEqual(of(#"[{"type":"search"},{"type":"unknown"},{"type":"search"}]"#), .search)
        XCTAssertEqual(of(#"[{"type":"listFiles"}]"#), .list)
        XCTAssertEqual(of(#"[{"type":"read"},{"type":"search"}]"#), .command, "mixed kinds")
        XCTAssertEqual(of(#"[{"type":"unknown"}]"#), .command)
        XCTAssertEqual(of("[]"), .command)
        XCTAssertEqual(ToolItem.Category.of(name: "file change", source: .codex, acpKind: nil, input: nil), .edit)
    }

    func testACallWhoseResultTheComputerCutShortKeepsItsKind() throws {
        let events = [
            try event(1, "tool_call", "hook", #"{"tool_use_id":"t1","tool_name":"Read","tool_input":{"file_path":"/w/a"}}"#),
            try event(2, "tool_result", "hook",
                #"{"tool_use_id":"t1","_codeconnect_truncated":true,"_original_bytes":900000,"_preview":"…"}"#),
        ]
        let tools = TimelineBuilder.build(events).compactMap { item -> ToolItem? in
            if case .tool(let tool) = item.content { return tool }
            return nil
        }
        XCTAssertEqual(tools.map(\.category), [.read])
        XCTAssertEqual(tools.map(\.isTruncated), [false], "its call's input was whole")
        XCTAssertEqual(tools.map(\.isOutputTruncated), [true])
        XCTAssertEqual(tools.map(\.status), [.succeeded])
        // A hosted run's failure cut short still reads as a failure.
        let failed = [
            events[0],
            try event(2, "tool_result", "sdk",
                #"{"tool_use_id":"t1","is_error":true,"_codeconnect_truncated":true,"_preview":"…"}"#),
        ]
        XCTAssertEqual(TimelineBuilder.build(failed).compactMap { item -> ToolStatus? in
            if case .tool(let tool) = item.content { return tool.status }
            return nil
        }, [.failed])
        // So does an agy call's, which ccd keeps its `tool` and `status` for.
        let agy = [
            try event(1, "tool_call", "acp", #"{"tool_use_id":"c2","tool_name":"Read","kind":"read","tool_input":{}}"#),
            try event(2, "tool_result", "acp",
                #"{"tool_use_id":"c2","tool":"read","status":"failed","_codeconnect_truncated":true,"_preview":"…"}"#),
        ]
        XCTAssertEqual(TimelineBuilder.build(agy).compactMap { item -> ToolStatus? in
            if case .tool(let tool) = item.content { return tool.status }
            return nil
        }, [.failed])
    }

    // MARK: Folding

    private func tool(
        _ id: String, _ category: ToolItem.Category, _ argument: String? = nil, _ status: ToolStatus = .succeeded,
        callSeen: Bool = true
    ) -> TimelineItem.Content {
        .tool(ToolItem(toolUseID: id, name: "Read", argument: argument, status: status, durationMS: nil, input: nil,
            output: "x", isTruncated: false, category: category, callSeen: callSeen))
    }

    private func items(_ contents: [TimelineItem.Content]) -> [TimelineItem] {
        contents.enumerated().map { index, content in
            TimelineItem(id: "e\(index)", seq: UInt64(index + 1), date: t0.addingTimeInterval(Double(index)), content: content)
        }
    }

    private func folded(
        _ items: [TimelineItem], breaks: Set<Int> = [], open: Set<String> = [], turnRunning: Bool = false
    ) -> [ConversationRows.Row] {
        ConversationRows.folded(
            items, places: TimelineItem.places(items), breaks: breaks, open: open, turnRunning: turnRunning)
    }

    private func run(_ row: ConversationRows.Row) -> ConversationRows.ToolRun? {
        if case .run(let run) = row { return run }
        return nil
    }

    private let turnComplete = TimelineItem.Content.notice(
        NoticeItem(kind: .turnComplete, symbol: "check", title: "Turn complete", detail: nil, severity: .info))

    func testARunFoldsClosedUnderItsFirstCallAndStandsWhereItEnded() {
        let rows = folded(items([
            .userMessage("look"), tool("a", .read, "/w/a"), tool("b", .read, "/w/b"), tool("c", .search, "TODO"),
            .agentMessage("done"),
        ]))
        XCTAssertEqual(rows.map(\.place), ["e0", "fold.tool.a", "e4"])
        guard let run = run(rows[1]) else { return XCTFail("a run") }
        XCTAssertEqual(run.memberPlaces, ["tool.a", "tool.b", "tool.c"])
        XCTAssertEqual(run.date, t0.addingTimeInterval(3))
        XCTAssertEqual(run.words, "Read 2 files and searched once")
        XCTAssertFalse(run.isOpen)
    }

    func testAnOpenRunIsFollowedByEachCallsOwnRow() {
        let rows = folded(items([tool("a", .read, "/w/a"), tool("b", .read, "/w/b")]), open: ["fold.tool.a"])
        XCTAssertEqual(rows.map(\.place), ["fold.tool.a", "tool.a", "tool.b"])
    }

    func testOneCallAloneStaysItsOwnRow() {
        XCTAssertEqual(folded(items([.userMessage("look"), tool("a", .command), .agentMessage("ok")])).map(\.place),
            ["e0", "tool.a", "e2"])
    }

    /// The decision's first red test (Kit 6): calls of any kind and any ending, side by side in one turn, are one run.
    func testAdjacentCallsOfMixedKindAndStatusInOneTurnFoldIntoOneRun() {
        let rows = folded(items([
            .userMessage("go"), tool("a", .read, "/w/a"), tool("b", .command, nil, .failed),
            tool("c", .edit, "/w/c", .interrupted), tool("d", .read, "/w/d", .denied), tool("e", .other, nil, .unresolved),
            tool("f", .command, nil, .running), .agentMessage("so far"),
        ]))
        XCTAssertEqual(rows.map(\.place), ["e0", "fold.tool.a", "e7"])
        guard let run = run(rows[1]) else { return XCTFail("a run") }
        XCTAssertEqual(run.tools.count, 6)
        XCTAssertEqual(run.words, "Read 2 files, ran 2 commands, edited 1 file, and used 1 tool")
        XCTAssertEqual(run.failed, 2, "a denied call counts as failed")
        XCTAssertEqual(run.failedWords, "2 failed", "an interrupted call is no failure")
        XCTAssertFalse(run.succeeded)
    }

    func testATurnChangeSplitsARun() {
        let rows = folded(items([
            tool("a", .command), tool("b", .command), turnComplete, tool("c", .read, "/w/c"), tool("d", .read, "/w/d"),
        ]))
        XCTAssertEqual(rows.map(\.place), ["fold.tool.a", "e2", "fold.tool.c"])
    }

    func testACallWithNoResultIsNoSuccess() {
        let unresolved = folded(items([tool("a", .read, "/w/a"), tool("b", .read, "/w/b", .unresolved)]))
        XCTAssertEqual(unresolved.compactMap(run).map(\.succeeded), [false])
        let running = folded(items([tool("a", .read, "/w/a"), tool("b", .read, "/w/b", .running)]))
        XCTAssertEqual(running.compactMap(run).map(\.succeeded), [false])
        let fine = folded(items([tool("a", .read, "/w/a"), tool("b", .read, "/w/b")]))
        XCTAssertEqual(fine.compactMap(run).map(\.succeeded), [true])
        XCTAssertEqual(unresolved.compactMap(run).map(\.failed), [0])
    }

    func testARunIsLiveOnlyWhileItIsTheLastRowOfARunningTurn() {
        let trailing: [TimelineItem.Content] = [.userMessage("go"), tool("a", .read, "/w/a"), tool("b", .command)]
        XCTAssertEqual(folded(items(trailing), turnRunning: true).compactMap(run).map(\.isLive), [true])
        XCTAssertEqual(folded(items(trailing), turnRunning: true).compactMap(run).map(\.words),
            ["Reading 1 file and running 1 command"])
        XCTAssertEqual(folded(items(trailing)).compactMap(run).map(\.isLive), [false], "the turn ended")
        XCTAssertEqual(
            folded(items(trailing + [.agentMessage("found it")]), turnRunning: true).compactMap(run).map(\.isLive),
            [false], "words after it settle it")
        XCTAssertEqual(
            folded(items(trailing + [.agentMessage("next"), tool("c", .read), tool("d", .read)]), turnRunning: true)
                .compactMap(run).map(\.isLive),
            [false, true], "only the last run")
    }

    func testARowFromAResultWhoseCallWasNeverSeenStandsAloneAndEndsARun() {
        XCTAssertEqual(
            folded(items([
                tool("a", .read, "/w/a"), tool("b", .read, "/w/b"), tool("c", .command, nil, callSeen: false),
                tool("d", .read, "/w/d"), tool("e", .read, "/w/e"),
            ])).map(\.place),
            ["fold.tool.a", "tool.c", "fold.tool.d"])
    }

    func testAnyOtherRowEndsARun() {
        XCTAssertEqual(
            folded(items([tool("a", .read, "/w/a"), .agentMessage("hm"), tool("b", .read, "/w/b")])).map(\.place),
            ["tool.a", "e1", "tool.b"])
    }

    func testABreakTheCallerNamesEndsARun() {
        XCTAssertEqual(
            folded(items([tool("a", .read, "/w/a"), tool("b", .read, "/w/b"), tool("c", .read, "/w/c")]), breaks: [0])
                .map(\.place),
            ["tool.a", "fold.tool.b"])
    }

    /// Orca's copy (`chat.toolRun`, its `native-chat-tool-run-sentence.ts`): counted by calls, kinds in first-use order,
    /// its joiners.
    func testTheWords() {
        func words(_ list: [ToolItem.Category], live: Bool = false) -> String {
            SessionWords.run(list.enumerated().map { index, category in
                ToolItem(toolUseID: "t\(index)", name: "x", argument: "/w/a", status: .succeeded, durationMS: nil,
                    input: nil, output: nil, isTruncated: false, category: category)
            }, live: live)
        }
        XCTAssertEqual(words([.read, .read, .read]), "Read 3 files", "calls counted, the same file or not")
        XCTAssertEqual(words([.search, .search]), "Searched 2 times")
        XCTAssertEqual(words([.search]), "Searched once")
        XCTAssertEqual(words([.list, .read]), "Listed 1 directory and read 1 file")
        XCTAssertEqual(words([.command, .read, .command, .edit]), "Ran 2 commands, read 1 file, and edited 1 file")
        XCTAssertEqual(words([.web, .mcp, .agent]), "Searched the web 1 time, used 1 integration, and ran 1 agent")
        XCTAssertEqual(words([.plan, .plan, .other]), "Updated the plan 2 times and used 1 tool")
        XCTAssertEqual(words([.plan]), "Updated the plan")
        XCTAssertEqual(words([.read, .read, .command], live: true), "Reading 2 files and running 1 command")
        XCTAssertEqual(words([.web, .plan, .other], live: true),
            "Searching the web 1 time, updating the plan, and using 1 tool")
    }

    // MARK: What a column keeps from one fold to the next (`ConversationRows.Folding`)

    private func fold(_ folding: inout ConversationRows.Folding, _ contents: [TimelineItem.Content],
        gapAfter: Int? = nil, hidden: Set<String> = [], turnRunning: Bool = false, open calls: Set<String> = [])
        -> ConversationRows.Folding.Folded
    {
        let items = items(contents)
        return folding.fold(items, places: TimelineItem.places(items), gapAfter: gapAfter, hidden: hidden,
            turnRunning: turnRunning, callOpen: { calls.contains($0) })
    }

    func testAColumnsFoldIsLiveOnlyWhileItsTurnRuns() {
        var folding = ConversationRows.Folding()
        let contents: [TimelineItem.Content] = [tool("a", .read, "/w/a"), tool("b", .read, "/w/b")]
        XCTAssertEqual(fold(&folding, contents, turnRunning: true).rows.compactMap(run).map(\.isLive), [true])
        XCTAssertEqual(fold(&folding, contents).rows.compactMap(run).map(\.isLive), [false])
    }

    func testARunThatTakesInACallTheReaderOpenedOpensAndClosesWhenTheyCloseIt() {
        var folding = ConversationRows.Folding()
        _ = fold(&folding, [tool("a", .read, "/w/a")], open: ["tool.a"])
        let taken = fold(&folding, [tool("a", .read, "/w/a"), tool("b", .read, "/w/b")], open: ["tool.a"])
        XCTAssertEqual(taken.rows.map(\.place), ["fold.tool.a", "tool.a", "tool.b"], "the read call stays on screen")
        XCTAssertEqual(taken.renamed["tool.a"], "fold.tool.a")
        folding.toggle("fold.tool.a")
        XCTAssertEqual(
            fold(&folding, [tool("a", .read, "/w/a"), tool("b", .read, "/w/b")], open: ["tool.a"]).rows.map(\.place),
            ["fold.tool.a"], "closed, it stays closed though its call's own row is open")
    }

    func testARunThatTakesInAnOpenRunIsOpen() {
        var folding = ConversationRows.Folding()
        let split: [TimelineItem.Content] = [
            tool("a", .read, "/w/a"), tool("b", .read, "/w/b"), .agentMessage("and"),
            tool("d", .read, "/w/d"), tool("e", .read, "/w/e"),
        ]
        _ = fold(&folding, split)
        folding.toggle("fold.tool.d")
        var merged = split
        merged[2] = tool("c", .read, "/w/c")
        let folded = fold(&folding, merged)
        XCTAssertEqual(folded.rows.first?.place, "fold.tool.a")
        XCTAssertEqual(folding.open, ["fold.tool.a"])
        XCTAssertEqual(folded.renamed["fold.tool.d"], "fold.tool.a")
    }

    func testARunSplitInTwoKeepsBothOpenAndEachClosesAlone() {
        var folding = ConversationRows.Folding()
        let whole: [TimelineItem.Content] = [
            tool("a", .read, "/w/a"), tool("b", .read, "/w/b"), tool("c", .read, "/w/c"), tool("d", .read, "/w/d"),
        ]
        _ = fold(&folding, whole)
        folding.toggle("fold.tool.a")
        _ = fold(&folding, Array(whole[0..<2]) + [.agentMessage("so far")] + Array(whole[2...]))
        XCTAssertEqual(folding.open, ["fold.tool.a", "fold.tool.c"])
        folding.toggle("fold.tool.c")
        XCTAssertEqual(folding.open, ["fold.tool.a"])
    }

    func testARunWhoseFirstCallChangesIsTheSameRowUnderItsNewPlace() {
        var folding = ConversationRows.Folding()
        _ = fold(&folding, [tool("b", .read, "/w/b"), tool("c", .read, "/w/c")])
        folding.toggle("fold.tool.b")
        let paged = fold(&folding, [tool("a", .read, "/w/a"), tool("b", .read, "/w/b"), tool("c", .read, "/w/c")])
        XCTAssertEqual(paged.renamed["fold.tool.b"], "fold.tool.a")
        XCTAssertEqual(folding.open, ["fold.tool.a"])
        XCTAssertTrue(ConversationRows.Folding.paged(from: ["x", "y"], to: ["w", "x", "y"]))
        XCTAssertFalse(ConversationRows.Folding.paged(from: ["x", "y"], to: ["x", "y", "z"]), "rows below are no page")
        XCTAssertTrue(ConversationRows.Folding.paged(from: [], to: ["x"]), "a window that drew nothing yet")
        XCTAssertFalse(ConversationRows.Folding.paged(from: ["x"], to: ["x"]))
    }

    func testARowLeftUndrawnStillEndsARun() {
        var folding = ConversationRows.Folding()
        let folded = fold(&folding,
            [tool("a", .read, "/w/a"), tool("b", .read, "/w/b"), .userMessage("waiting"), tool("c", .read, "/w/c"),
             tool("d", .read, "/w/d")],
            hidden: ["e2"])
        XCTAssertEqual(folded.rows.map(\.place), ["fold.tool.a", "fold.tool.c"])
    }

    func testTheMissedEventsNoticeFollowsTheRowThatDrawsItsItem() {
        var folding = ConversationRows.Folding()
        let contents: [TimelineItem.Content] = [tool("a", .read, "/w/a"), tool("b", .read, "/w/b"), .agentMessage("ok")]
        XCTAssertEqual(fold(&folding, contents, gapAfter: 1).gapAfter, 0, "after the closed run's row")
        folding.toggle("fold.tool.a")
        XCTAssertEqual(fold(&folding, contents, gapAfter: 1).gapAfter, 2, "after its last call's own row, open")
        XCTAssertEqual(fold(&folding, contents, gapAfter: 2).gapAfter, 3)
        XCTAssertNil(fold(&folding, contents).gapAfter)
    }
}
