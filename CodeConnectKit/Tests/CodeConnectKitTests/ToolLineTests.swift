import XCTest

@testable import CodeConnectKit

/// A call's line (`ToolLine`) built from what each family really sent: the recorded Claude session
/// (`sdk-session-events.json`), Codex's app-server items (`file-change.jsonl`, `declined-command-wire.json`,
/// `codex-mcp-wire.json`) filed as ccd files them (`codex_adapter.rs`, `tool_call_payload`/`tool_result_payload`), and
/// ACP's updates (`opencode.jsonl`, `copilot.jsonl`).
final class ToolLineTests: XCTestCase {
    private let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../")

    // MARK: Building tools from the recordings

    private func json(_ path: String) throws -> Any {
        try JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent(path)))
    }

    private func lines(_ path: String) throws -> [[String: Any]] {
        try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
            .split(separator: "\n").map { try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]) }
    }

    private func string(_ value: Any) throws -> String {
        try String(decoding: JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]), as: UTF8.self)
    }

    private func event(
        _ seq: Int, _ kind: String, _ source: String, _ payload: [String: Any], at second: Int = 0
    ) throws -> Event {
        let json = """
            {"seq":\(seq),"session_uid":"s","session_id":"s","ts":"2027-01-15T08:00:\(String(format: "%02d", second)).000Z",\
            "kind":"\(kind)","source":"\(source)","payload":\(try string(payload))}
            """
        return try JSONDecoder().decode(Event.self, from: Data(json.utf8))
    }

    private func tools(_ events: [Event]) -> [ToolItem] {
        TimelineBuilder.build(events).compactMap { item in
            if case .tool(let tool) = item.content { return tool }
            return nil
        }
    }

    private func claudeEvents(dropDetails: Bool = false) throws -> [Event] {
        var rows = try XCTUnwrap(json("fixtures/claude/sdk-session-events.json") as? [[String: Any]])
        if dropDetails {
            rows = rows.map { row in
                var row = row
                var payload = row["payload"] as? [String: Any] ?? [:]
                payload["result_details"] = nil
                row["payload"] = payload
                return row
            }
        }
        return try JSONDecoder().decode([Event].self, from: JSONSerialization.data(withJSONObject: rows))
    }

    private func claude(_ name: String, dropDetails: Bool = false, nth: Int = 0) throws -> ToolItem {
        try XCTUnwrap(tools(claudeEvents(dropDetails: dropDetails)).filter { $0.name == name }[nth])
    }

    /// A Codex app-server item as ccd files its call and its result.
    private func codex(
        _ item: [String: Any], seconds: (Int, Int) = (0, 0), replacing result: [String: Any] = [:]
    ) throws -> [Event] {
        let isFile = item["type"] as? String == "fileChange"
        var call: [String: Any] = isFile
            ? ["tool": "file_change", "changes": item["changes"] as Any]
            : [
                "tool": "command_execution", "command": item["command"] as Any, "cwd": item["cwd"] as Any,
                "command_actions": item["commandActions"] as Any,
            ]
        call["tool_use_id"] = item["id"]
        var done: [String: Any] = isFile
            ? ["tool": "file_change", "status": item["status"] as Any, "interrupted": false, "changes": item["changes"] as Any]
            : [
                "tool": "command_execution", "status": item["status"] as Any, "interrupted": false,
                "command": item["command"] as Any, "exit_code": item["exitCode"] as Any,
                "aggregated_output": item["aggregatedOutput"] as Any, "duration_ms": item["durationMs"] as Any,
            ]
        done["tool_use_id"] = item["id"]
        for (key, value) in result { done[key] = value }
        return [
            try event(1, "tool_call", "codex", call, at: seconds.0),
            try event(2, "tool_result", "codex", done, at: seconds.1),
        ]
    }

    private func codexItem(_ method: String, _ type: String, containing text: String) throws -> [String: Any] {
        let line = try lines("fixtures/codex/file-change.jsonl").first { line in
            guard line["method"] as? String == method,
                let item = (line["params"] as? [String: Any])?["item"] as? [String: Any]
            else { return false }
            return item["type"] as? String == type && ((try? string(item))?.contains(text) ?? false)
        }
        return try XCTUnwrap(((line?["params"]) as? [String: Any])?["item"] as? [String: Any])
    }

    private func codexTool(_ method: String, _ type: String, containing text: String, replacing: [String: Any] = [:])
        throws -> ToolItem
    {
        try XCTUnwrap(tools(codex(codexItem(method, type, containing: text), replacing: replacing)).first)
    }

    /// An ACP call as the host forwards it: the input of the update that names it when the call was announced empty.
    private func acp(_ file: String, call: Int, input late: Int, result: Int) throws -> [Event] {
        let all = try lines(file)
        func update(_ index: Int) throws -> [String: Any] {
            try XCTUnwrap(((all[index]["params"] as? [String: Any])?["update"]) as? [String: Any])
        }
        let first = try update(call)
        let named = (try update(late)["rawInput"] as? [String: Any]).flatMap { $0.isEmpty ? nil : $0 }
        let done = try update(result)
        let id = try XCTUnwrap(first["toolCallId"] as? String)
        let kind = try XCTUnwrap(first["kind"] as? String)
        let names = ["read": "Read", "execute": "Run", "edit": "Edit", "fetch": "Fetch", "search": "Search"]
        let texts = (done["content"] as? [[String: Any]] ?? []).compactMap { ($0["content"] as? [String: Any])?["text"] as? String }
        return [
            try event(1, "tool_call", "acp", [
                "tool_use_id": id, "tool_name": names[kind] ?? "tool", "tool_input": named ?? first["rawInput"] ?? [:], "kind": kind,
            ]),
            try event(2, "tool_result", "acp", [
                "tool_use_id": id, "tool": kind, "status": done["status"] as Any, "aggregated_output": texts.joined(separator: "\n"),
            ]),
        ]
    }

    private func acpEdit(_ diffs: String, output: String = "x") throws -> ToolItem {
        let call = try event(1, "tool_call", "acp", ["tool_use_id": "e1", "tool_name": "Edit", "tool_input": ["filePath": "/w/a"], "kind": "edit"])
        let result = try event(
            2, "tool_result", "acp",
            ["tool_use_id": "e1", "tool": "edit", "status": "completed", "aggregated_output": output]
                .merging(["diffs": JSONSerialization.jsonObject(with: Data(diffs.utf8))]) { $1 })
        return try XCTUnwrap(tools([call, result]).first)
    }

    private func item(
        _ name: String, input: JSONValue? = nil, status: ToolStatus = .succeeded, ms: Int? = nil, output: String? = nil,
        argument: String? = nil, category: ToolItem.Category? = nil, details: ToolResultDetails? = nil,
        started: Date? = nil, truncatedCall: Bool = false, truncatedResult: Bool = false
    ) -> ToolItem {
        ToolItem(
            toolUseID: "t", name: name, argument: argument ?? ToolSummary.principalArgument(tool: name, input: input),
            status: status, durationMS: ms, input: input, output: output, isTruncated: truncatedCall,
            category: category ?? .of(name: name, source: .sdk, acpKind: nil, input: input),
            isOutputTruncated: truncatedResult, details: details, startedAt: started, source: .sdk)
    }

    private func object(_ text: String) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
    }

    // MARK: Claude

    func testClaudeReadSaysItsLinesFromTheDetailsTheComputerSends() throws {
        let line = ToolLine(try claude("Read"))
        XCTAssertEqual(line.kind, .read)
        XCTAssertEqual(line.target, .file(folder: "/tmp/cc-sdk-rig/qa/capture/repo/", name: "calc.py"))
        XCTAssertEqual(line.cost, "7 lines")
        XCTAssertEqual(line.verb, "Read")
        XCTAssertEqual(line.state, .done)
    }

    func testClaudeReadFromAnOldComputerCountsTheLinesOfItsWholeOutput() throws {
        let tool = try claude("Read", dropDetails: true)
        XCTAssertNil(tool.details)
        XCTAssertEqual(ToolLine(tool).cost, "7 lines")
    }

    func testClaudeEditCountsItsRealPatch() throws {
        let line = ToolLine(try claude("Edit"))
        XCTAssertEqual(line.kind, .edit)
        XCTAssertEqual(line.cost, "+1 \u{2212}1")
        XCTAssertEqual(line.target, .file(folder: "/tmp/cc-sdk-rig/qa/capture/repo/", name: "calc.py"))
        XCTAssertEqual(line.verb, "Edited")
    }

    func testClaudeEditWithoutDetailsHasNoCost() throws {
        let line = ToolLine(try claude("Edit", dropDetails: true))
        XCTAssertEqual(line.kind, .edit)
        XCTAssertNil(line.cost)
    }

    func testClaudeWriteThatCreatedCountsItsWrittenLines() throws {
        let line = ToolLine(try claude("Write"))
        XCTAssertEqual(line.kind, .create)
        XCTAssertEqual(line.cost, "+22")
        XCTAssertEqual(line.verb, "Created")
    }

    func testClaudeWriteFromAnOldComputerIsCreatedByItsResultText() throws {
        let tool = try claude("Write", dropDetails: true)
        XCTAssertTrue(try XCTUnwrap(tool.output).hasPrefix("File created"))
        let line = ToolLine(tool)
        XCTAssertEqual(line.kind, .create)
        XCTAssertEqual(line.cost, "+22")
    }

    func testACreatedFileWithCRLFLinesCountsTheLinesTheDetailNumbers() throws {
        let tool = item(
            "Write", input: try object(#"{"file_path":"/w/a","content":"one\r\ntwo\r\n"}"#), output: "File created successfully")
        let line = ToolLine(tool)
        XCTAssertEqual(line.kind, .create)
        XCTAssertEqual(line.cost, "+2")
        XCTAssertEqual(ToolDetail(tool).all.compactMap(\.number), [1, 2])
    }

    func testClaudeWriteThatUpdatedIsAnEdit() throws {
        var tool = try claude("Write")
        tool.details = ToolResultDetails(
            payload: try object(#"{"result_details":{"type":"update","structuredPatch":[{"oldStart":1,"oldLines":1,"newStart":1,"newLines":2,"lines":["-a","+b","+c"]}]}}"#))
        let line = ToolLine(tool)
        XCTAssertEqual(line.kind, .edit)
        XCTAssertEqual(line.cost, "+2 \u{2212}1")
        var old = try claude("Write", dropDetails: true)
        old.output = "The file /w/a has been updated successfully."
        XCTAssertEqual(ToolLine(old).kind, .edit)
        XCTAssertNil(ToolLine(old).cost)
    }

    func testClaudeAgentCountsItsCalls() throws {
        let line = ToolLine(try claude("Agent"))
        XCTAssertEqual(line.kind, .subagent)
        XCTAssertEqual(line.cost, "1 call")
        XCTAssertEqual(line.target, .text("Review calc and tests"))
        XCTAssertEqual(line.verb, "Ran a subagent")
        XCTAssertNil(ToolLine(try claude("Agent", dropDetails: true)).cost)
    }

    func testClaudeBashIsACommandWhoseTargetIsTheCommandAsSent() throws {
        let line = ToolLine(try claude("Bash"))
        XCTAssertEqual(line.kind, .command)
        XCTAssertEqual(line.target, .text("python3 -m unittest -v 2>&1 | tail -40"))
        XCTAssertEqual(line.verb, "Ran")
        XCTAssertNil(line.cost, "the recording's events carry one timestamp: no measured time")
    }

    func testClaudeKindsByTheNameOfTheTool() throws {
        let kinds: [(String, String, ToolLine.Kind)] = [
            ("Read", #"{"file_path":"/w/a"}"#, .read), ("Grep", #"{"pattern":"x"}"#, .search),
            ("Glob", #"{"pattern":"*.swift"}"#, .search), ("Bash", #"{"command":"ls"}"#, .command),
            ("Edit", #"{"file_path":"/w/a"}"#, .edit), ("MultiEdit", #"{"file_path":"/w/a"}"#, .edit),
            ("NotebookEdit", #"{"notebook_path":"/w/a"}"#, .edit), ("WebSearch", #"{"query":"swift"}"#, .webSearch),
            ("WebFetch", #"{"url":"https://a.b"}"#, .fetch), ("mcp__linear__create_issue", "{}", .mcp),
            ("Agent", #"{"description":"d"}"#, .subagent), ("Task", #"{"description":"d"}"#, .subagent),
            ("TodoWrite", #"{"todos":[]}"#, .plan), ("ToolSearch", "{}", .other),
        ]
        for (name, input, kind) in kinds {
            XCTAssertEqual(ToolLine(item(name, input: try object(input))).kind, kind, name)
        }
    }

    func testSearchKeepsItsQueryApartFromWhereItSearched() throws {
        let both = ToolLine(item("Grep", input: try object(#"{"pattern":"TODO","path":"/w/src"}"#)))
        XCTAssertEqual(both.target, .query("TODO", inFolder: "/w/src"))
        let bare = ToolLine(item("Glob", input: try object(#"{"pattern":"*.swift"}"#)))
        XCTAssertEqual(bare.target, .query("*.swift", inFolder: nil))
    }

    func testMcpNamesItsServerAndItsTool() throws {
        let line = ToolLine(item("mcp__linear__create_issue", input: try object("{}")))
        XCTAssertEqual(line.target, .mcp(server: "linear", tool: "create_issue"))
        XCTAssertEqual(line.verb, "Used")
        let nested = ToolLine(item("mcp__a__b__c", input: try object("{}")))
        XCTAssertEqual(nested.target, .mcp(server: "a", tool: "b__c"))
    }

    func testAFilesFolderEndsInItsSlashAndAFileWithoutOneHasNone() throws {
        XCTAssertEqual(
            ToolLine(item("Read", input: try object(#"{"file_path":"/w/src/a.swift"}"#))).target,
            .file(folder: "/w/src/", name: "a.swift"))
        XCTAssertEqual(
            ToolLine(item("Read", input: try object(#"{"file_path":"/a.swift"}"#))).target,
            .file(folder: "/", name: "a.swift"))
        XCTAssertEqual(
            ToolLine(item("Read", input: try object(#"{"file_path":"a.swift"}"#))).target,
            .file(folder: "", name: "a.swift"))
    }

    // MARK: Codex

    func testCodexReadActionIsAFileAndCountsTheLinesItWasGiven() throws {
        let tool = try codexTool("item/completed", "commandExecution", containing: #""type":"read""#)
        let line = ToolLine(tool)
        XCTAssertEqual(line.kind, .read)
        XCTAssertEqual(line.target, .file(folder: "/work/", name: "hello.txt"))
        XCTAssertEqual(line.cost, "1 line")
    }

    func testCodexCommandWithOneActionShowsTheInnerCommand() throws {
        let tool = try codexTool("item/completed", "commandExecution", containing: #""type":"unknown""#)
        let line = ToolLine(tool)
        XCTAssertEqual(line.kind, .command)
        XCTAssertEqual(line.target, .text("pwd && sed -n '1,40p' hello.txt"))
        XCTAssertNil(line.cost, "a measured 0 ms is no time")
    }

    func testCodexCommandWithSeveralActionsShowsTheCommandAsSent() throws {
        var item = try codexItem("item/completed", "commandExecution", containing: #""type":"read""#)
        item["commandActions"] = [
            ["type": "read", "command": "cat a", "name": "a", "path": "/w/a"],
            ["type": "read", "command": "cat b", "name": "b", "path": "/w/b"],
        ]
        let line = ToolLine(try XCTUnwrap(tools(codex(item)).first))
        XCTAssertEqual(line.kind, .read)
        XCTAssertEqual(line.target, .text("/bin/zsh -lc \"sed -n '1,40p' hello.txt\""))
    }

    func testCodexFileChangeCountsItsHunk() throws {
        let line = ToolLine(try codexTool("item/completed", "fileChange", containing: "hello.txt"))
        XCTAssertEqual(line.kind, .edit)
        XCTAssertEqual(line.target, .file(folder: "/work/", name: "hello.txt"))
        XCTAssertEqual(line.cost, "+1 \u{2212}1")
    }

    func testCodexFileChangeThatAddsCountsItsHunkOrNothing() throws {
        var item = try codexItem("item/completed", "fileChange", containing: "hello.txt")
        func add(_ diff: String) throws -> ToolLine {
            item["changes"] = [["path": "/work/new.txt", "kind": ["type": "add", "move_path": NSNull()], "diff": diff]]
            return ToolLine(try XCTUnwrap(tools(codex(item)).first))
        }
        let hunk = try add("@@ -0,0 +1,2 @@\n+one\n+two\n")
        XCTAssertEqual(hunk.kind, .create)
        XCTAssertEqual(hunk.cost, "+2")
        let raw = try add("one\ntwo\n")
        XCTAssertEqual(raw.kind, .create)
        XCTAssertNil(raw.cost, "a new file's diff of another shape is not counted")
    }

    func testCodexMcpNamesItsServerAndTool() throws {
        let rows = try XCTUnwrap(json("ios/CodeConnectTests/Resources/codex-mcp-wire.json") as? [[String: Any]])
        let events = try JSONDecoder().decode([Event].self, from: JSONSerialization.data(withJSONObject: rows))
        let line = ToolLine(try XCTUnwrap(tools(events).first))
        XCTAssertEqual(line.kind, .mcp)
        XCTAssertEqual(line.target, .mcp(server: "codeconnect", tool: "read_messages"))
        XCTAssertEqual(line.verb, "Used")
        XCTAssertEqual(line.state, .done)
    }

    func testADeclinedCodexCommandWantedToRun() throws {
        let file = try XCTUnwrap(json("fixtures/codex/declined-command-wire.json") as? [String: Any])
        let frames = try XCTUnwrap(file["frames"] as? [[String: Any]])
        let events = try JSONDecoder().decode(
            [Event].self, from: JSONSerialization.data(withJSONObject: frames.compactMap { $0["event"] }))
        let line = ToolLine(try XCTUnwrap(tools(events).first))
        XCTAssertEqual(line.state, .denied)
        XCTAssertEqual(line.kind, .command)
        XCTAssertEqual(line.verb, "Wanted to run")
        XCTAssertEqual(line.edge, "Denied")
        XCTAssertEqual(line.target, .text("/bin/zsh -lc 'touch /work/probe.txt'"))
        XCTAssertNil(line.time, "a denied call never ran")
    }

    // MARK: ACP

    func testOpenCodeReadHasItsFileFromFilePathAndNoCount() throws {
        let tool = try XCTUnwrap(tools(acp("fixtures/acp/opencode.jsonl", call: 2, input: 3, result: 4)).first)
        XCTAssertNotNil(tool.output)
        let line = ToolLine(tool)
        XCTAssertEqual(line.kind, .read)
        XCTAssertEqual(
            line.target,
            .file(folder: "<rig>/fx-opencode/.claude/worktrees/read-fx-a-txt-and-tell-me-in-one-line/fx/", name: "a.txt"))
        XCTAssertNil(line.cost, "an ACP read's output may be a preview: no count")
    }

    func testAnACPExecuteIsACommand() throws {
        let tool = try XCTUnwrap(tools(acp("fixtures/acp/copilot.jsonl", call: 1, input: 1, result: 2)).first)
        let line = ToolLine(tool)
        XCTAssertEqual(line.kind, .command)
        XCTAssertEqual(line.target, .text("cargo test"))
        XCTAssertEqual(line.verb, "Ran")
    }

    func testACPEditWhoseFileHadNoOldTextIsCreatedAndCountsItsNewText() throws {
        let created = ToolLine(try acpEdit(#"[{"path":"/w/a","new_text":"one\ntwo\nthree\n"}]"#))
        XCTAssertEqual(created.kind, .create)
        XCTAssertEqual(created.cost, "+3")
        XCTAssertEqual(created.target, .file(folder: "/w/", name: "a"))
        let edited = ToolLine(try acpEdit(#"[{"path":"/w/a","old_text":"one","new_text":"two"}]"#))
        XCTAssertEqual(edited.kind, .edit)
        XCTAssertNil(edited.cost, "no minimal diff is claimed")
        let without = ToolLine(try acpEdit("[]"))
        XCTAssertEqual(without.kind, .edit)
        XCTAssertNil(without.cost)
    }

    func testACPEditOfSeveralFilesIsNotACreateAndOpensEveryFile() throws {
        let tool = try acpEdit(
            #"[{"path":"/w/a","old_text":null,"new_text":"first"},{"path":"/w/b","old_text":"before","new_text":"after"}]"#,
            output: "/w/a\nfirst\n/w/b\nafter")
        let line = ToolLine(tool)
        XCTAssertEqual(line.kind, .edit, "the first file's new text alone does not make the call a create")
        XCTAssertNil(line.cost)
        XCTAssertEqual(line.target, .text("2 files"))
        let body = ToolDetail(tool).all
        XCTAssertEqual(body.map(\.text), ["/w/a", "first", "/w/b", "before", "after"])
        XCTAssertNil(ToolDetail(tool).footer)
    }

    func testACPFetchIsAFetchByItsName() throws {
        let line = ToolLine(item(
            "Fetch", input: try object(#"{"url":"https://a.b/c"}"#), category: .other))
        XCTAssertEqual(line.kind, .fetch)
        XCTAssertEqual(line.target, .text("https://a.b/c"))
    }

    // MARK: Empty slots (the cost is empty unless its source is exact)

    func testEveryCostThatIsNotExactIsEmpty() throws {
        let others: [ToolItem] = [
            item("Grep", input: try object(#"{"pattern":"x"}"#), output: "a\nb\nc"),
            item("Glob", input: try object(#"{"pattern":"*"}"#), output: "a\nb"),
            item("WebSearch", input: try object(#"{"query":"x"}"#), output: "r1\nr2"),
            item("WebFetch", input: try object(#"{"url":"https://a.b"}"#), output: "text"),
            item("ToolSearch", input: try object("{}"), output: "ok"),
        ]
        for tool in others { XCTAssertNil(ToolLine(tool).cost, tool.name) }
        let list = ToolLine(item("list", input: try object(#"{"path":"/w"}"#), output: "a\nb"))
        XCTAssertEqual(list.kind, .list)
        XCTAssertNil(list.cost)
        let plan = ToolLine(item("update_plan", input: try object("{}")))
        XCTAssertEqual(plan.kind, .plan)
        XCTAssertNil(plan.cost)
        XCTAssertNil(plan.target)
    }

    func testACutCallOrACutResultHasNoCountedCost() throws {
        let edit = try claude("Edit")
        XCTAssertEqual(ToolLine(edit).cost, "+1 \u{2212}1")
        var cutResult = edit
        cutResult.details = nil
        cutResult.output = nil
        cutResult.isOutputTruncated = true
        XCTAssertNil(ToolLine(cutResult).cost)
        var cutCall = edit
        cutCall.isTruncated = true
        cutCall.input = nil
        cutCall.argument = nil
        XCTAssertNil(ToolLine(cutCall).cost, "a call cut short is never counted")
        XCTAssertNil(ToolLine(cutCall).target)
        var cutRead = try claude("Read", dropDetails: true)
        XCTAssertEqual(ToolLine(cutRead).cost, "7 lines")
        cutRead.output = nil
        cutRead.isOutputTruncated = true
        XCTAssertNil(ToolLine(cutRead).cost)
        var cutWrite = try claude("Write")
        cutWrite.isTruncated = true
        cutWrite.input = nil
        XCTAssertNil(ToolLine(cutWrite).cost)
        var cutCodex = try codexTool("item/completed", "fileChange", containing: "hello.txt")
        XCTAssertEqual(ToolLine(cutCodex).cost, "+1 \u{2212}1")
        cutCodex.isTruncated = true
        XCTAssertNil(ToolLine(cutCodex).cost)
    }

    func testAReadWithNoOutputOrAnEmptyOneHasNoCount() throws {
        XCTAssertNil(ToolLine(item("Read", input: try object(#"{"file_path":"/w/a"}"#))).cost)
        XCTAssertNil(ToolLine(item("Read", input: try object(#"{"file_path":"/w/a"}"#), output: "")).cost)
        XCTAssertEqual(ToolLine(item("Read", input: try object(#"{"file_path":"/w/a"}"#), output: "1\tx\n")).cost, "1 line")
        XCTAssertEqual(ToolLine(item("Read", input: try object(#"{"file_path":"/w/a"}"#), output: "1\tx\n\n3\ty")).cost, "3 lines")
    }

    func testAHandBuiltCallOfNoKnownFamilyCountsNoReadOutput() throws {
        var tool = item("Read", input: try object(#"{"file_path":"/w/a"}"#), output: "1\tx\n2\ty")
        tool.source = nil
        XCTAssertNil(ToolLine(tool).cost)
    }

    // MARK: Plan

    private func todos(_ statuses: [String]) throws -> JSONValue {
        let rows = statuses.enumerated().map { #"{"content":"step \#($0.offset)","status":"\#($0.element)","activeForm":"Doing \#($0.offset)"}"# }
        return try object(#"{"todos":[\#(rows.joined(separator: ","))]}"#)
    }

    func testAPlanCountsItsDoneStepsFromItsInput() throws {
        let board = ToolLine(ToolCallBoards.openedOthers[3])
        XCTAssertEqual(board.kind, .plan)
        XCTAssertEqual(board.cost, "3 of 5 done")
        XCTAssertEqual(ToolLine(item("TodoWrite", input: try todos(["pending", "pending"]))).cost, "0 of 2 done")
        XCTAssertEqual(ToolLine(item("TodoWrite", input: try todos(["completed", "completed"]))).cost, "2 of 2 done")
        XCTAssertEqual(ToolLine(item("TodoWrite", input: try todos(["completed", "in_progress", "pending"]))).cost, "1 of 3 done")
    }

    func testAPlanOfClaudesRealShapeIsCountedAndSpoken() throws {
        let input = try object(
            #"{"todos":[{"content":"Fix the parser","status":"completed","activeForm":"Fixing the parser"},"#
                + #"{"content":"Add tests","status":"in_progress","activeForm":"Adding tests"},"#
                + #"{"content":"Ship it","status":"pending","activeForm":"Shipping it"}]}"#)
        let line = ToolLine(item("TodoWrite", input: input, output: "Todos have been modified successfully."))
        XCTAssertEqual(line.cost, "1 of 3 done")
        XCTAssertEqual(line.edge, "1 of 3 done")
        XCTAssertEqual(line.spoken(now: Date()), "Updated the plan, 1 of 3 done")
    }

    func testAPlanWithoutAnExactSourceHasNoCost() throws {
        XCTAssertNil(ToolLine(item("TodoWrite")).cost, "no input")
        XCTAssertNil(ToolLine(item("TodoWrite", input: try object("{}"))).cost, "no todos")
        XCTAssertNil(ToolLine(item("TodoWrite", input: try object(#"{"todos":"a"}"#))).cost, "todos that are not a list")
        XCTAssertNil(ToolLine(item("TodoWrite", input: try object(#"{"todos":[]}"#))).cost, "no steps to count")
        XCTAssertNil(ToolLine(item("TodoWrite", input: try todos(["completed", "paused"]))).cost, "a status this build does not know")
        XCTAssertNil(ToolLine(item("TodoWrite", input: try object(#"{"todos":[{"content":"a"}]}"#))).cost, "a step with no status")
        XCTAssertNil(ToolLine(item("TodoWrite", input: try object(#"{"todos":[{"status":"completed"}]}"#))).cost, "a step with no text")
        XCTAssertNil(ToolLine(item("TodoWrite", input: try todos(["completed"]), truncatedCall: true)).cost, "a cut call")
        XCTAssertNil(ToolLine(item("TodoWrite", input: try todos(["completed"]), truncatedResult: true)).cost, "a cut result")
        XCTAssertNil(ToolLine(item("TodoWrite", input: try todos(["completed"]), status: .failed)).cost)
    }

    func testACodexPlanUpdateCarriesNoSteps() throws {
        let input = try object(#"{"explanation":"e","plan":[{"step":"Read","status":"completed"},{"step":"Edit","status":"pending"}]}"#)
        let line = ToolLine(item("update_plan", input: input))
        XCTAssertEqual(line.kind, .plan)
        XCTAssertNil(line.cost)
    }

    // MARK: Time, state and edge

    func testCommandAndMcpCostTheirMeasuredTime() throws {
        let command = ToolLine(item("Bash", input: try object(#"{"command":"npm test"}"#), ms: 2300))
        XCTAssertEqual(command.cost, "2.3s")
        XCTAssertEqual(command.time, "2.3s")
        XCTAssertEqual(command.edge, "2.3s")
        let mcp = ToolLine(item("mcp__linear__create_issue", input: try object("{}"), ms: 4200))
        XCTAssertEqual(mcp.cost, "4.2s")
        XCTAssertNil(ToolLine(item("Bash", input: try object(#"{"command":"x"}"#))).cost)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var measured = item("Bash", input: try object(#"{"command":"x"}"#), started: start)
        measured.endedAt = start.addingTimeInterval(0.2)
        XCTAssertEqual(ToolLine(measured).cost, "0.2s")
    }

    func testEachStateSaysWhatTheBoardsSay() throws {
        let input = try object(#"{"command":"npm test"}"#)
        func line(_ status: ToolStatus, ms: Int? = 2300) -> ToolLine {
            ToolLine(item("Bash", input: input, status: status, ms: ms))
        }
        XCTAssertEqual(line(.succeeded).state, .done)
        XCTAssertNil(line(.succeeded).stateWord)
        XCTAssertEqual(line(.failed).state, .failed)
        XCTAssertEqual(line(.failed).stateWord, "Failed")
        XCTAssertEqual(line(.failed).edge, "Failed \u{00B7} 2.3s")
        XCTAssertEqual(line(.failed, ms: nil).edge, "Failed")
        XCTAssertEqual(line(.interrupted, ms: 4100).state, .stopped)
        XCTAssertEqual(line(.interrupted, ms: 4100).edge, "Stopped \u{00B7} 4.1s")
        XCTAssertEqual(line(.interrupted, ms: nil).edge, "Stopped")
        XCTAssertEqual(line(.denied).state, .denied)
        XCTAssertEqual(line(.denied).edge, "Denied")
        XCTAssertEqual(line(.unresolved).state, .noResult)
        XCTAssertEqual(line(.unresolved).edge, "No result")
        XCTAssertEqual(line(.running).state, .running(since: nil))
        XCTAssertNil(line(.running).edge, "the app draws the running timer")
        XCTAssertNil(line(.running).cost)
    }

    func testARunningCallRemembersWhenItStarted() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let running = item("Bash", input: try object(#"{"command":"swift build"}"#), status: .running, started: start)
        XCTAssertEqual(ToolLine(running).state, .running(since: start))
    }

    // MARK: Verbs

    func testVerbsSettledLiveAndDeniedForEveryKind() {
        let table: [ToolLine.Kind: (String, String, String)] = [
            .read: ("Read", "Reading", "Wanted to read"), .search: ("Searched", "Searching", "Wanted to search"),
            .list: ("Listed", "Listing", "Wanted to list"), .command: ("Ran", "Running", "Wanted to run"),
            .edit: ("Edited", "Editing", "Wanted to edit"), .create: ("Created", "Creating", "Wanted to create"),
            .webSearch: ("Searched the web", "Searching the web", "Wanted to search the web"),
            .fetch: ("Fetched", "Fetching", "Wanted to fetch"), .mcp: ("Used", "Using", "Wanted to use"),
            .subagent: ("Ran a subagent", "Running a subagent", "Wanted to run a subagent"),
            .plan: ("Updated the plan", "Updating the plan", "Wanted to update the plan"),
            .other: ("Used", "Using", "Wanted to use"),
        ]
        XCTAssertEqual(Set(table.keys), Set(ToolLine.Kind.allCases))
        for (kind, words) in table {
            XCTAssertEqual(kind.settledVerb, words.0)
            XCTAssertEqual(kind.liveVerb, words.1)
            XCTAssertEqual(kind.deniedVerb, words.2)
        }
    }

    func testTheVerbFollowsTheState() throws {
        let input = try object(#"{"command":"x"}"#)
        XCTAssertEqual(ToolLine(item("Bash", input: input, status: .succeeded)).verb, "Ran")
        XCTAssertEqual(ToolLine(item("Bash", input: input, status: .failed)).verb, "Ran")
        XCTAssertEqual(ToolLine(item("Bash", input: input, status: .running)).verb, "Running")
        XCTAssertEqual(ToolLine(item("Bash", input: input, status: .denied)).verb, "Wanted to run")
        XCTAssertEqual(ToolLine(item("Edit", input: try object(#"{"file_path":"/w/a"}"#), status: .denied)).verb, "Wanted to edit")
    }

    func testACallOfNoKnownKindNamesItself() throws {
        let line = ToolLine(item("ToolSearch", input: try object("{}")))
        XCTAssertEqual(line.kind, .other)
        XCTAssertEqual(line.target, .text("ToolSearch"))
    }

    // MARK: A call the person allowed

    private func allowed(_ tool: ToolItem) -> ToolItem {
        var tool = tool
        let asked = Date(timeIntervalSince1970: 1_800_000_000)
        tool.approval = ToolApproval(verdict: .allowed, requestedAt: asked, answeredAt: asked.addingTimeInterval(2))
        return tool
    }

    func testAnAllowedCommandOrMcpCallTradesItsTimeForAllowedAndItsTime() throws {
        let command = ToolLine(allowed(item("Bash", input: try object(#"{"command":"rm -rf build"}"#), ms: 200)))
        XCTAssertEqual(command.edge, "Allowed \u{00B7} 0.2s")
        XCTAssertTrue(command.allowed)
        XCTAssertEqual(command.spoken(now: Date()), "Ran rm -rf build, allowed, 0.2 seconds")
        let mcp = ToolLine(allowed(item("mcp__linear__create_issue", input: try object("{}"), ms: 112_000)))
        XCTAssertEqual(mcp.edge, "Allowed \u{00B7} 1m 52s")
        XCTAssertTrue(mcp.allowed)
    }

    func testAnAllowedEditKeepsItsChangeSizeAndSaysAllowedOnlyOutLoud() throws {
        var tool = item("Edit", input: try object(#"{"file_path":"/w/Sources/SidebarView.swift"}"#), ms: 100)
        tool.details = ToolResultDetails(
            payload: try object(#"{"result_details":{"structuredPatch":[{"oldStart":1,"oldLines":3,"newStart":1,"newLines":5,"lines":["+a","+b","-c"," x","+d","+e","-f"]}]}}"#))
        let line = ToolLine(allowed(tool))
        XCTAssertEqual(line.edge, "+4 \u{2212}2")
        XCTAssertEqual(line.addedWords, "+4")
        XCTAssertEqual(line.removedWords, "\u{2212}2")
        XCTAssertFalse(line.allowed, "the edge is a measure, not words")
        XCTAssertEqual(line.spoken(now: Date()), "Edited SidebarView.swift, 4 lines added, 2 removed, allowed")
    }

    func testAnAllowedCreateReadAndSubagentKeepTheirCost() throws {
        let created = ToolLine(allowed(try claude("Write")))
        XCTAssertEqual(created.edge, "+22")
        XCTAssertEqual(created.addedWords, "+22")
        XCTAssertEqual(
            created.spoken(now: Date()), "Created qa-cap-04-wjdc-plan-the-smallest-functional-octopus.md, 22 lines added, allowed")
        var read = item("Read", input: try object(#"{"file_path":"/w/a.swift"}"#), ms: 100)
        read.details = ToolResultDetails(payload: try object(#"{"result_details":{"file":{"numLines":9}}}"#))
        XCTAssertEqual(ToolLine(allowed(read)).edge, "9 lines")
        let agent = ToolLine(allowed(try claude("Agent")))
        XCTAssertEqual(agent.edge, "1 call")
        XCTAssertTrue(agent.spoken(now: Date()).hasSuffix(", 1 call, allowed"), agent.spoken(now: Date()))
    }

    func testAnAllowedCallWhoseCostIsNotExactStillSaysAllowed() throws {
        let cut = ToolLine(allowed(item("Edit", input: try object(#"{"file_path":"/w/a"}"#), ms: 100, truncatedResult: true)))
        XCTAssertNil(cut.cost)
        XCTAssertEqual(cut.edge, "Allowed \u{00B7} 0.1s")
        XCTAssertTrue(cut.allowed)
    }

    // MARK: What VoiceOver reads

    func testSpokenFailedCommand() throws {
        let line = ToolLine(item("Bash", input: try object(#"{"command":"npm test"}"#), status: .failed, ms: 2300))
        XCTAssertEqual(line.spoken(now: Date()), "Failed, ran npm test, 2.3 seconds")
    }

    func testSpokenEdit() throws {
        var tool = item("Edit", input: try object(#"{"file_path":"/w/Sources/SidebarView.swift"}"#))
        tool.details = ToolResultDetails(
            payload: try object(#"{"result_details":{"structuredPatch":[{"oldStart":1,"oldLines":3,"newStart":1,"newLines":5,"lines":["+a","+b","-c"," x","+d","+e","-f"]}]}}"#))
        let line = ToolLine(tool)
        XCTAssertEqual(line.cost, "+4 \u{2212}2")
        XCTAssertEqual(line.spoken(now: Date()), "Edited SidebarView.swift, 4 lines added, 2 removed")
    }

    func testSpokenRunningUsesTheTimerAtTheMomentItIsAsked() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let tool = item("Bash", input: try object(#"{"command":"swift build"}"#), status: .running, started: start)
        let line = ToolLine(tool)
        XCTAssertEqual(line.spoken(now: start.addingTimeInterval(7)), "Running, swift build, 7 seconds so far")
        XCTAssertEqual(line.spoken(now: start.addingTimeInterval(61)), "Running, swift build, 1 minute so far")
        let unstarted = ToolLine(item("Bash", input: try object(#"{"command":"swift build"}"#), status: .running))
        XCTAssertEqual(unstarted.spoken(now: start), "Running, swift build")
    }

    func testSpokenOtherStates() throws {
        let input = try object(#"{"command":"rm -rf build"}"#)
        func spoken(_ status: ToolStatus, ms: Int? = nil) -> String {
            ToolLine(item("Bash", input: input, status: status, ms: ms)).spoken(now: Date())
        }
        XCTAssertEqual(spoken(.succeeded, ms: 1000), "Ran rm -rf build, 1 second")
        XCTAssertEqual(spoken(.succeeded), "Ran rm -rf build")
        XCTAssertEqual(spoken(.interrupted, ms: 4100), "Stopped, ran rm -rf build, 4.1 seconds")
        XCTAssertEqual(spoken(.denied), "Denied, wanted to run rm -rf build")
        XCTAssertEqual(spoken(.unresolved), "No result, ran rm -rf build")
        XCTAssertEqual(spoken(.succeeded, ms: 184_000), "Ran rm -rf build, 3 minutes 4 seconds")
    }

    func testSpokenActionAndStateSplitTheLineWithTheStateOutOfTheName() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let failed = ToolLine(item("Bash", input: try object(#"{"command":"npm test"}"#), status: .failed, ms: 2300))
        XCTAssertEqual(failed.spokenAction, "Ran npm test")
        XCTAssertEqual(failed.spokenState(now: start), "Failed, 2.3 seconds")
        let running = ToolLine(
            item("Bash", input: try object(#"{"command":"swift build"}"#), status: .running, started: start))
        XCTAssertEqual(running.spokenAction, "Running swift build")
        XCTAssertEqual(running.spokenState(now: start.addingTimeInterval(7)), "7 seconds so far")
        let denied = ToolLine(item("Bash", input: try object(#"{"command":"rm -rf build"}"#), status: .denied))
        XCTAssertEqual(denied.spokenAction, "Wanted to run rm -rf build")
        XCTAssertEqual(denied.spokenState(now: start), "Denied")
        var edit = item("Edit", input: try object(#"{"file_path":"/w/Sources/SidebarView.swift"}"#))
        edit.details = ToolResultDetails(
            payload: try object(#"{"result_details":{"structuredPatch":[{"oldStart":1,"oldLines":3,"newStart":1,"newLines":5,"lines":["+a","+b","-c"," x","+d","+e","-f"]}]}}"#))
        XCTAssertEqual(ToolLine(edit).spokenAction, "Edited SidebarView.swift")
        XCTAssertEqual(ToolLine(edit).spokenState(now: start), "4 lines added, 2 removed")
        let plain = ToolLine(item("Bash", input: try object(#"{"command":"ls"}"#), status: .succeeded))
        XCTAssertEqual(plain.spokenState(now: start), "")
    }

    func testSpokenCostsAndTargets() throws {
        var read = item("Read", input: try object(#"{"file_path":"/w/a.swift"}"#))
        read.details = ToolResultDetails(payload: try object(#"{"result_details":{"file":{"numLines":1}}}"#))
        XCTAssertEqual(ToolLine(read).spoken(now: Date()), "Read a.swift, 1 line")
        let search = ToolLine(item("Grep", input: try object(#"{"pattern":"TODO","path":"/w/src"}"#)))
        XCTAssertEqual(search.spoken(now: Date()), "Searched TODO in /w/src")
        let mcp = ToolLine(item("mcp__linear__create_issue", input: try object("{}")))
        XCTAssertEqual(mcp.spoken(now: Date()), "Used linear, create_issue")
        let created = ToolLine(try claude("Write"))
        XCTAssertEqual(
            created.spoken(now: Date()), "Created qa-cap-04-wjdc-plan-the-smallest-functional-octopus.md, 22 lines added")
    }

    // MARK: Timer and duration

    func testTheTimerReadsMinutesAndSecondsThenHours() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        func timer(_ seconds: TimeInterval) -> String { ToolLine.timer(since: start, now: start.addingTimeInterval(seconds)) }
        XCTAssertEqual(timer(4), "0:04")
        XCTAssertEqual(timer(72), "1:12")
        XCTAssertEqual(timer(3723), "1:02:03")
        XCTAssertEqual(timer(0), "0:00")
        XCTAssertEqual(timer(-5), "0:00", "a clock a little behind never reads negative")
    }

    func testTheDurationReadsLikeTheBoards() {
        let table: [(Int, String?)] = [
            (0, nil), (49, nil), (50, "0.1s"), (200, "0.2s"), (1000, "1.0s"), (2300, "2.3s"), (4200, "4.2s"),
            (59_949, "59.9s"), (59_950, "1m 0s"), (72_000, "1m 12s"), (184_000, "3m 4s"),
        ]
        for (ms, text) in table { XCTAssertEqual(Format.duration(ms: ms), text, "\(ms) ms") }
        XCTAssertNil(Format.duration(ms: -5))
    }
}
