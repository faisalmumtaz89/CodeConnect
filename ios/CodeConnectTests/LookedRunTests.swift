import XCTest

@testable import CodeConnectKit

/// Runs of calls that only looked fold into one row ("Read 16 files"), on both apps (`ConversationRows`,
/// `ToolItem.looked`, `SessionWords.looked`).
final class LookedRunTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    // MARK: Which calls only looked, from the events

    private func event(_ seq: Int, _ kind: String, _ source: String, _ payload: String) throws -> Event {
        let json = """
            {"seq":\(seq),"session_uid":"s","session_id":"s","ts":"2027-01-15T08:00:0\(seq % 10).000Z",\
            "kind":"\(kind)","source":"\(source)","payload":\(payload)}
            """
        return try JSONDecoder().decode(Event.self, from: Data(json.utf8))
    }

    private func looked(_ events: [Event]) -> [ToolItem.Looking?] {
        TimelineBuilder.build(events).compactMap { item in
            if case .tool(let tool) = item.content { return .some(tool.looked) }
            return nil
        }
    }

    func testClaudesLookingToolsAreKnownByName() throws {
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
        XCTAssertEqual(looked(events), [.read, .search, .search, .list, .read, nil])
    }

    /// As ccd files agy's calls: the call carries the kind agy gave it, and a completion that does not repeat it is
    /// filed as `other`.
    func testAnAntigravityCallLooksOnlyByTheKindItsAgentGaveIt() throws {
        let events = [
            try event(1, "tool_call", "acp", #"{"tool_use_id":"c1","tool_name":"Read","kind":"read","tool_input":{}}"#),
            try event(2, "tool_result", "acp",
                #"{"tool_use_id":"c1","tool":"other","status":"completed","aggregated_output":"text"}"#),
            // A call of no known kind is named by its title, which may well say "Read": it never folds.
            try event(3, "tool_call", "acp", #"{"tool_use_id":"c2","tool_name":"Read","tool_input":{}}"#),
            try event(4, "tool_result", "acp",
                #"{"tool_use_id":"c2","tool":"other","status":"completed","aggregated_output":"text"}"#),
        ]
        XCTAssertEqual(looked(events), [.read, nil])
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
        XCTAssertEqual(tools.map(\.looked), [.read])
    }

    func testACodexCommandNeverLooksEvenWhenItsAgentCallsItARead() throws {
        let events = [
            try event(1, "tool_call", "codex",
                #"{"tool_use_id":"x1","tool_name":"command","tool_input":{"command":"cat README.md","command_actions":[{"type":"read","command":"cat README.md","name":"README.md","path":"README.md"}]}}"#),
            try event(2, "tool_result", "codex",
                #"{"tool_use_id":"x1","tool":"command","status":"completed","exit_code":0,"aggregated_output":"hi"}"#),
        ]
        XCTAssertEqual(looked(events), [nil])
    }

    func testACallWhoseResultTheComputerCutShortNeverFolds() throws {
        let events = [
            try event(1, "tool_call", "hook", #"{"tool_use_id":"t1","tool_name":"Read","tool_input":{"file_path":"/w/a"}}"#),
            try event(2, "tool_result", "hook",
                #"{"tool_use_id":"t1","_codeconnect_truncated":true,"_original_bytes":900000,"_preview":"…"}"#),
        ]
        let tools = TimelineBuilder.build(events).compactMap { item -> ToolItem? in
            if case .tool(let tool) = item.content { return tool }
            return nil
        }
        XCTAssertEqual(tools.map(\.looked), [nil])
        XCTAssertEqual(tools.map(\.isTruncated), [false], "the row's own cut-short mark is as it was")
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

    private func tool(_ id: String, _ looked: ToolItem.Looking?, _ argument: String? = nil, _ status: ToolStatus = .succeeded)
        -> TimelineItem.Content
    {
        .tool(ToolItem(toolUseID: id, name: "Read", argument: argument, status: status, durationMS: nil, input: nil,
            output: "x", isTruncated: false, looked: looked))
    }

    private func items(_ contents: [TimelineItem.Content]) -> [TimelineItem] {
        contents.enumerated().map { index, content in
            TimelineItem(id: "e\(index)", seq: UInt64(index + 1), date: t0.addingTimeInterval(Double(index)), content: content)
        }
    }

    private func folded(_ items: [TimelineItem], breaks: Set<Int> = [], open: Set<String> = []) -> [ConversationRows.Row] {
        ConversationRows.folded(items, places: TimelineItem.places(items), breaks: breaks, open: open)
    }

    func testARunFoldsClosedUnderItsFirstCallAndStandsWhereItEnded() {
        let rows = folded(items([
            .userMessage("look"), tool("a", .read, "/w/a"), tool("b", .read, "/w/b"), tool("c", .search, "TODO"),
            .agentMessage("done"),
        ]))
        XCTAssertEqual(rows.map(\.place), ["e0", "fold.tool.a", "e4"])
        guard case .looked(let run) = rows[1] else { return XCTFail("a run") }
        XCTAssertEqual(run.memberPlaces, ["tool.a", "tool.b", "tool.c"])
        XCTAssertEqual(run.date, t0.addingTimeInterval(3))
        XCTAssertEqual(run.words, "Read 2 files, searched 1 time")
        XCTAssertFalse(run.isOpen)
    }

    func testAnOpenRunIsFollowedByEachCallsOwnRow() {
        let rows = folded(items([tool("a", .read, "/w/a"), tool("b", .read, "/w/b")]), open: ["fold.tool.a"])
        XCTAssertEqual(rows.map(\.place), ["fold.tool.a", "tool.a", "tool.b"])
    }

    func testOneCallAloneStaysItsOwnRow() {
        XCTAssertEqual(folded(items([.userMessage("look"), tool("a", .read, "/w/a"), .agentMessage("ok")])).map(\.place),
            ["e0", "tool.a", "e2"])
    }

    func testAnyOtherRowOrACallThatDidNotFinishWellEndsARun() {
        for status in [ToolStatus.running, .failed, .denied, .interrupted, .unresolved] {
            let rows = folded(items([
                tool("a", .read, "/w/a"), tool("b", .read, "/w/b"), tool("c", .read, "/w/c", status),
                tool("d", .read, "/w/d"),
            ]))
            XCTAssertEqual(rows.map(\.place), ["fold.tool.a", "tool.c", "tool.d"], "\(status)")
        }
        XCTAssertEqual(
            folded(items([tool("a", .read, "/w/a"), tool("e", nil), tool("b", .read, "/w/b")])).map(\.place),
            ["tool.a", "tool.e", "tool.b"])
    }

    func testABreakTheCallerNamesEndsARun() {
        XCTAssertEqual(
            folded(items([tool("a", .read, "/w/a"), tool("b", .read, "/w/b"), tool("c", .read, "/w/c")]), breaks: [0])
                .map(\.place),
            ["tool.a", "fold.tool.b"])
    }

    func testTheWords() {
        func make(_ list: [(ToolItem.Looking, String?)]) -> String {
            SessionWords.looked(list.enumerated().map { index, pair in
                ToolItem(toolUseID: "t\(index)", name: "x", argument: pair.1, status: .succeeded, durationMS: nil,
                    input: nil, output: nil, isTruncated: false, looked: pair.0)
            })
        }
        XCTAssertEqual(make(Array(repeating: (.read, "/w/a"), count: 2) + [(.read, "/w/b")]), "Read 2 files")
        XCTAssertEqual(make([(.read, "/w/a"), (.read, nil)]), "Read 2 times", "a call that names no file: calls counted")
        XCTAssertEqual(make([(.search, "x"), (.search, "y")]), "Searched 2 times")
        XCTAssertEqual(make([(.list, "/w"), (.read, "/w/a")]), "Read 1 file, listed 1 folder")
        XCTAssertEqual(make([(.list, nil), (.list, "/w")]), "Listed 2 times")
    }

    // MARK: What a column keeps from one fold to the next (`ConversationRows.Folding`)

    private func fold(_ folding: inout ConversationRows.Folding, _ contents: [TimelineItem.Content],
        gapAfter: Int? = nil, hidden: Set<String> = [], open calls: Set<String> = []) -> ConversationRows.Folding.Folded
    {
        let items = items(contents)
        return folding.fold(items, places: TimelineItem.places(items), gapAfter: gapAfter, hidden: hidden,
            callOpen: { calls.contains($0) })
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
            tool("a", .read, "/w/a"), tool("b", .read, "/w/b"), tool("c", .read, "/w/c", .running),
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
