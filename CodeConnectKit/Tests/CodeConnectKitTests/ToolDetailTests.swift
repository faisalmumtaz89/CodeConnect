import XCTest

@testable import CodeConnectKit

/// An opened call's detail (`ToolDetail`) built from what each family really sent: the recorded Claude session
/// (`sdk-session-events.json`, which carries the computer's `result_details`), Codex's app-server items filed as ccd
/// files them, ACP's updates, and the payload shapes the computer's own tests assert (`map.rs`, `sdk_map.rs`).
final class ToolDetailTests: XCTestCase {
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

    private func event(_ seq: Int, _ kind: String, _ source: String, _ payload: [String: Any]) throws -> Event {
        let json = """
            {"seq":\(seq),"session_uid":"s","session_id":"s","ts":"2027-01-15T08:00:00.000Z",\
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

    private func claude(_ name: String, dropDetails: Bool = false, nth: Int = 0) throws -> ToolItem {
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
        let events = try JSONDecoder().decode([Event].self, from: JSONSerialization.data(withJSONObject: rows))
        return try XCTUnwrap(tools(events).filter { $0.name == name }[nth])
    }

    /// A Codex app-server item as ccd files its call and its result.
    private func codex(_ item: [String: Any]) throws -> ToolItem {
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
        return try XCTUnwrap(tools([event(1, "tool_call", "codex", call), event(2, "tool_result", "codex", done)]).first)
    }

    private func fileChange() throws -> [String: Any] {
        let line = try lines("fixtures/codex/file-change.jsonl").first { line in
            guard line["method"] as? String == "item/completed",
                let item = (line["params"] as? [String: Any])?["item"] as? [String: Any]
            else { return false }
            return item["type"] as? String == "fileChange" && ((try? string(item))?.contains("hello.txt") ?? false)
        }
        return try XCTUnwrap(((line?["params"]) as? [String: Any])?["item"] as? [String: Any])
    }

    /// The command items of the recorded resume of a turn whose command ended with exit 6, then ran again and printed.
    private func resumedCommand(exit: Int) throws -> ToolItem {
        let file = try XCTUnwrap(json("fixtures/codex/resume-after-approved-tool-turn-0.164.0.json") as? [String: Any])
        let thread = try XCTUnwrap((file["result"] as? [String: Any])?["thread"] as? [String: Any])
        let items = try XCTUnwrap((thread["turns"] as? [[String: Any]])?.first?["items"] as? [[String: Any]])
        let item = try XCTUnwrap(items.first { $0["exitCode"] as? Int == exit })
        return try codex(item)
    }

    /// An ACP call as the host forwards it: the input of the update that names it when the call was announced empty.
    private func acp(_ file: String, call: Int, input late: Int, result: Int) throws -> ToolItem {
        let all = try lines(file)
        func update(_ index: Int) throws -> [String: Any] {
            try XCTUnwrap(((all[index]["params"] as? [String: Any])?["update"]) as? [String: Any])
        }
        let first = try update(call)
        let named = (try update(late)["rawInput"] as? [String: Any]).flatMap { $0.isEmpty ? nil : $0 }
        let done = try update(result)
        let id = try XCTUnwrap(first["toolCallId"] as? String)
        let kind = try XCTUnwrap(first["kind"] as? String)
        let names = ["read": "Read", "execute": "Run", "edit": "Edit"]
        let texts = (done["content"] as? [[String: Any]] ?? []).compactMap { ($0["content"] as? [String: Any])?["text"] as? String }
        return try XCTUnwrap(tools([
            event(1, "tool_call", "acp", [
                "tool_use_id": id, "tool_name": names[kind] ?? "tool", "tool_input": named ?? first["rawInput"] ?? [:], "kind": kind,
            ]),
            event(2, "tool_result", "acp", [
                "tool_use_id": id, "tool": kind, "status": done["status"] as Any, "aggregated_output": texts.joined(separator: "\n"),
            ]),
        ]).first)
    }

    /// An ACP call whose result carries what the computer's mapper adds to it (`map.rs` `result`).
    private func acpCall(
        _ kind: String, name: String, input: [String: Any], status: String = "completed", output: String,
        extra: [String: Any] = [:]
    ) throws -> ToolItem {
        let result = ["tool_use_id": "a1", "tool": kind, "status": status, "aggregated_output": output]
            .merging(extra) { $1 }
        return try XCTUnwrap(tools([
            event(1, "tool_call", "acp", ["tool_use_id": "a1", "tool_name": name, "tool_input": input, "kind": kind]),
            event(2, "tool_result", "acp", result),
        ]).first)
    }

    private func object(_ text: String) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
    }

    private func item(
        _ name: String, input: JSONValue? = nil, status: ToolStatus = .succeeded, output: String? = nil,
        details: ToolResultDetails? = nil, truncatedCall: Bool = false, truncatedResult: Bool = false
    ) -> ToolItem {
        ToolItem(
            toolUseID: "t", name: name, argument: ToolSummary.principalArgument(tool: name, input: input),
            status: status, input: input, output: output, isTruncated: truncatedCall,
            category: .of(name: name, source: .sdk, acpKind: nil, input: input),
            isOutputTruncated: truncatedResult, details: details, source: .sdk)
    }

    private func details(_ text: String) throws -> ToolResultDetails {
        try XCTUnwrap(ToolResultDetails(payload: object(text)))
    }

    private func texts(_ lines: [ToolDetail.Line]) -> [String] { lines.map(\.text) }

    private func numbers(_ lines: [ToolDetail.Line]) -> [Int?] { lines.map(\.number) }

    private func kinds(_ lines: [ToolDetail.Line]) -> [ToolDetail.Line.Kind] { lines.map(\.kind) }

    // MARK: Claude

    func testClaudeEditShowsItsRealPatchWithNewLineNumbers() throws {
        let detail = ToolDetail(try claude("Edit"))
        XCTAssertEqual(
            texts(detail.all),
            ["", "", "def average(values):", "    return sum(values) / len(values) + 1", "    return sum(values) / len(values)"])
        XCTAssertEqual(kinds(detail.all), [.context, .context, .context, .removed, .added])
        XCTAssertEqual(numbers(detail.all), [3, 4, 5, nil, 6], "numbered from the patch's newStart 3; a removed line has none")
        XCTAssertEqual(detail.footer, "/tmp/cc-sdk-rig/qa/capture/repo/")
        XCTAssertNil(detail.remaining)
        XCTAssertNil(detail.showMore)
        XCTAssertFalse(detail.isCutShort)
        XCTAssertTrue(try XCTUnwrap(detail.rawInput).contains("\"old_string\""))
    }

    func testClaudeEditFromAnOldComputerDrawsRemovedThenAddedWithoutNumbers() throws {
        let tool = try claude("Edit", dropDetails: true)
        XCTAssertNil(tool.details)
        let detail = ToolDetail(tool)
        XCTAssertEqual(texts(detail.all), ["len(values) + 1", "len(values)"])
        XCTAssertEqual(kinds(detail.all), [.removed, .added])
        XCTAssertEqual(numbers(detail.all), [nil, nil])
    }

    func testClaudeWriteShowsItsCreatedLinesNumberedFromOne() throws {
        let detail = ToolDetail(try claude("Write"))
        XCTAssertEqual(detail.all.count, 22)
        XCTAssertEqual(numbers(detail.all), Array(1...22))
        XCTAssertTrue(kinds(detail.all).allSatisfy { $0 == .added })
        XCTAssertEqual(detail.all[safe: 0]?.text, "# Fix average() off-by-one")
        XCTAssertEqual(detail.footer, "/tmp/cc-sdk-rig/qa/realrig/claude/plans/ \u{00B7} new file")
        XCTAssertEqual(texts(ToolDetail(try claude("Write", dropDetails: true)).all), texts(detail.all))
    }

    func testClaudeReadNumbersItsLinesFromTheResult() throws {
        let tool = try claude("Read")
        let detail = ToolDetail(tool)
        XCTAssertEqual(detail.all.count, 7)
        XCTAssertEqual(numbers(detail.all), Array(1...7))
        XCTAssertEqual(detail.all[safe: 0]?.text, "def add(a, b):")
        XCTAssertEqual(detail.all[safe: 1]?.text, "    return a + b")
        XCTAssertEqual(detail.all[safe: 6]?.text, "", "the recorded result ends with an empty line 7")
        XCTAssertTrue(kinds(detail.all).allSatisfy { $0 == .plain })
        XCTAssertEqual(detail.footer, "/tmp/cc-sdk-rig/qa/capture/repo/")
        XCTAssertEqual(ToolDetail(try claude("Read", dropDetails: true)).all, detail.all)
    }

    func testAReadWhereAnyLineLacksItsNumberIsUnnumbered() throws {
        var tool = try claude("Read")
        tool.output = "1\ta\nnot numbered\n3\tc"
        let detail = ToolDetail(tool)
        XCTAssertEqual(texts(detail.all), ["1\ta", "not numbered", "3\tc"])
        XCTAssertEqual(numbers(detail.all), [nil, nil, nil])
    }

    func testClaudeBashShowsItsCommandAndItsOutput() throws {
        let tool = try claude("Bash")
        let detail = ToolDetail(tool)
        XCTAssertEqual(detail.all.first, ToolDetail.Line(kind: .command, number: nil, text: "python3 -m unittest -v 2>&1 | tail -40"))
        let output = try XCTUnwrap(tool.output)
        XCTAssertEqual(detail.all.count, 1 + output.split(separator: "\n", omittingEmptySubsequences: false).count)
        XCTAssertEqual(detail.all[safe: 1]?.text, "test_add (test_calc.CalcTest) ... ok")
        XCTAssertNil(detail.footer, "Claude sends no exit code and no folder")
        XCTAssertNil(detail.time)
    }

    func testAFailedClaudeCommandShowsItsErrorWithoutItsCommand() throws {
        let tool = try claude("Bash", nth: 1)
        XCTAssertEqual(tool.status, .failed)
        let detail = ToolDetail(tool)
        XCTAssertFalse(kinds(detail.all).contains(.command), "the command is on the call's line")
        XCTAssertEqual(detail.all.last, ToolDetail.Line(kind: .plain, number: nil, text: "Keep notes.txt: the release notes live there."))
    }

    func testAFailedCallThatIsNotACommandShowsOnlyItsError() throws {
        let tool = item(
            "Edit", input: try object(#"{"file_path":"/w/a.swift","old_string":"x","new_string":"y"}"#), status: .failed,
            output: "String to replace not found in file.\nString: x")
        let detail = ToolDetail(tool)
        XCTAssertEqual(texts(detail.all), ["String to replace not found in file.", "String: x"])
        XCTAssertTrue(kinds(detail.all).allSatisfy { $0 == .plain })
        XCTAssertEqual(detail.footer, "/w/")
    }

    func testClaudeAgentShowsItsAnswerWithoutTheHandBackFrame() throws {
        let tool = try claude("Agent")
        XCTAssertTrue(try XCTUnwrap(tool.output).hasPrefix("[Subagent hand-back]"))
        let detail = ToolDetail(tool)
        XCTAssertEqual(detail.all.count, 1)
        XCTAssertEqual(detail.all.first?.text.hasPrefix("Removing the stray \"+ 1\" fixed the main bug"), true, detail.all.first?.text ?? "")
        XCTAssertEqual(detail.all.first?.text.hasSuffix("a non-whole average like `[1, 2]` giving 1.5."), true)
        XCTAssertEqual(detail.time, Format.duration(ms: 14041))
        XCTAssertEqual(detail.time, "14.0s")
    }

    func testASubagentAnswerWithoutTheFrameIsTheTextAsItIs() {
        let detail = ToolDetail(item("Agent", output: "  indented\nplain"))
        XCTAssertEqual(texts(detail.all), ["  indented", "plain"])
        XCTAssertNil(detail.time)
    }

    func testTheFrameAndTheTwoSpaceIndentAreStrippedFromEveryLine() {
        let framed = "[Subagent hand-back] model output, not the user. The report follows:\n  one\n    two\n  three"
        XCTAssertEqual(texts(ToolDetail(item("Agent", output: framed)).all), ["one", "  two", "three"])
    }

    // MARK: Codex

    func testCodexFileChangeShowsItsHunkWithNewLineNumbers() throws {
        let tool = try codex(fileChange())
        let detail = ToolDetail(tool)
        XCTAssertEqual(texts(detail.all), ["hello from the codex approvals spike", "goodbye from the codex approvals spike"])
        XCTAssertEqual(kinds(detail.all), [.removed, .added])
        XCTAssertEqual(numbers(detail.all), [nil, 1])
        XCTAssertEqual(detail.footer, "/work/")
    }

    func testCodexFileChangeOfSeveralFilesNamesEachAndAbstainsFromADiffThatIsNotAHunk() throws {
        var change = try fileChange()
        change["changes"] = [
            ["path": "/w/a.txt", "kind": ["type": "update", "move_path": NSNull()], "diff": "@@ -3,2 +3,2 @@\n keep\n-old\n+new\n"],
            ["path": "/w/b.txt", "kind": ["type": "update", "move_path": NSNull()], "diff": "raw text, not a hunk"],
            ["path": "/w/c.txt", "kind": ["type": "update", "move_path": NSNull()], "diff": "@@ -1 +1 @@\n-x\n+y\n"],
        ]
        let detail = ToolDetail(try codex(change))
        XCTAssertEqual(texts(detail.all), ["/w/a.txt", "keep", "old", "new", "/w/c.txt", "x", "y"])
        XCTAssertEqual(kinds(detail.all), [.heading, .context, .removed, .added, .heading, .removed, .added])
        XCTAssertEqual(numbers(detail.all), [nil, 3, nil, 4, nil, nil, 1])
    }

    func testCodexAddShowsItsHunkAsCreatedLinesOrNothing() throws {
        var change = try fileChange()
        func created(_ diff: String) throws -> ToolDetail {
            change["changes"] = [["path": "/work/new.txt", "kind": ["type": "add", "move_path": NSNull()], "diff": diff]]
            return ToolDetail(try codex(change))
        }
        let hunk = try created("@@ -0,0 +1,2 @@\n+one\n+two\n")
        XCTAssertEqual(texts(hunk.all), ["one", "two"])
        XCTAssertEqual(numbers(hunk.all), [1, 2])
        XCTAssertEqual(hunk.footer, "/work/ \u{00B7} new file")
        let raw = try created("one\ntwo\n")
        XCTAssertTrue(raw.all.isEmpty, "a new file's diff of another shape is not read")
        XCTAssertEqual(raw.footer, "/work/ \u{00B7} new file")
    }

    func testCodexCommandThatFailedWithNoOutputShowsOnlyItsExit() throws {
        let tool = try resumedCommand(exit: 6)
        XCTAssertEqual(tool.status, .failed)
        XCTAssertNil(tool.output)
        XCTAssertEqual(tool.details?.exitCode, 6)
        let detail = ToolDetail(tool)
        XCTAssertTrue(detail.all.isEmpty, "no output and no command line")
        XCTAssertEqual(detail.footer, "/work/proj/ \u{00B7} exit 6")
        XCTAssertNil(detail.time, "a measured 0 ms is no time")
    }

    func testCodexCommandOutputIsSplitAtItsCarriageReturnedLines() throws {
        let tool = try resumedCommand(exit: 0)
        let detail = ToolDetail(tool)
        XCTAssertEqual(detail.all[safe: 1]?.text, "HTTP/2 200 ")
        XCTAssertEqual(detail.all[safe: 2]?.text, "date: Sun, 25 Oct 2026 16:51:33 GMT")
        XCTAssertFalse(detail.all.contains { $0.text.contains("\r") })
        XCTAssertEqual(detail.footer, "/work/proj/ \u{00B7} exit 0")
    }

    func testACompactRequestIsOneLineWhateverItHolds() throws {
        let value = try object(#"{"b":[1,"x\ny",{}],"a":{"c":null,"d":[]},"e":true}"#)
        XCTAssertEqual(value.compactJSONString, #"{ "a": { "c": null, "d": [] }, "b": [1, "x\ny", {}], "e": true }"#)
    }

    func testCodexMcpShowsItsRequestAndItsResult() throws {
        let rows = try XCTUnwrap(json("ios/CodeConnectTests/Resources/codex-mcp-wire.json") as? [[String: Any]])
        let events = try JSONDecoder().decode([Event].self, from: JSONSerialization.data(withJSONObject: rows))
        let tool = try XCTUnwrap(tools(events).first)
        let detail = ToolDetail(tool)
        let request = try XCTUnwrap(tool.input).compactJSONString
        XCTAssertFalse(request.contains("\n"))
        XCTAssertEqual(detail.all.first, ToolDetail.Line(kind: .heading, number: nil, text: "Request"))
        XCTAssertEqual(texts(Array(detail.all.dropFirst().prefix(1))), [request])
        XCTAssertEqual(detail.all[safe: 2], ToolDetail.Line(kind: .heading, number: nil, text: "Result"))
        XCTAssertEqual(detail.all[safe: 3]?.text.hasPrefix("Message 01M7DKY862BHQ6384W79JCS1TH from "), true)
        XCTAssertEqual(try XCTUnwrap(detail.rawInput), tool.input?.prettyJSONString)
    }

    // MARK: ACP

    func testACPReadShowsItsTextUnnumbered() throws {
        let tool = try acp("fixtures/acp/opencode.jsonl", call: 2, input: 3, result: 4)
        let detail = ToolDetail(tool)
        XCTAssertEqual(detail.all, [ToolDetail.Line(kind: .plain, number: nil, text: "This is fx/a.txt. TODO: check a.")])
        XCTAssertTrue(try XCTUnwrap(detail.footer).hasSuffix("/fx/"))
    }

    func testACPExecuteShowsItsCommandAndItsOutputAsOneString() throws {
        let tool = try acp("fixtures/acp/copilot.jsonl", call: 1, input: 1, result: 2)
        let detail = ToolDetail(tool)
        XCTAssertEqual(
            texts(detail.all),
            ["cargo test", "test result: ok. 12 passed", "<shellId: sh-99 completed with exit code 0>"])
        XCTAssertEqual(kinds(detail.all), [.command, .plain, .plain])
        XCTAssertNil(detail.footer, "a computer without the exit code sends none")
    }

    /// The payload the computer's own test asserts (`map.rs` `a_command_s_exit_code_reaches_its_result`): `exit_code`
    /// at the top level of the result.
    func testACPCommandWithItsExitCodeFromTheComputersMapper() throws {
        let tool = try acpCall(
            "execute", name: "Run", input: ["command": "cargo test", "cwd": "/w/proj"], status: "failed", output: "boom",
            extra: ["exit_code": 3])
        XCTAssertEqual(tool.details?.exitCode, 3)
        let detail = ToolDetail(tool)
        XCTAssertEqual(texts(detail.all), ["boom"])
        XCTAssertEqual(detail.footer, "/w/proj/ \u{00B7} exit 3")
    }

    /// The `diffs` the computer's own test asserts (`map.rs` `an_edit_s_diffs_reach_its_result`), decoded as the
    /// result carries them.
    private func computersDiffs() throws -> [String: Any] {
        ["diffs": try XCTUnwrap(JSONSerialization.jsonObject(with: Data("""
            [{"path": "/w/a.rs", "old_text": "fn a() {}", "new_text": "fn a() { 1 }"},
             {"path": "/w/new.rs", "old_text": null, "new_text": "fn n() {}"},
             {"path": "/w/made.rs", "old_text": null, "new_text": ""}]
            """.utf8)))]
    }

    func testACPEditShowsTheOldTextRemovedThenTheNewAddedWithoutNumbers() throws {
        let tool = try acpCall("edit", name: "Edit", input: ["filePath": "/w/a.rs"], output: "x", extra: computersDiffs())
        XCTAssertEqual(tool.details?.diffs.count, 3)
        XCTAssertEqual(tool.details?.diffs[1].oldText, nil)
        XCTAssertEqual(ToolLine(tool).kind, .edit)
        let detail = ToolDetail(tool)
        XCTAssertEqual(
            texts(detail.all), ["/w/a.rs", "fn a() {}", "fn a() { 1 }", "/w/new.rs", "fn n() {}", "/w/made.rs"])
        XCTAssertEqual(kinds(detail.all), [.heading, .removed, .added, .heading, .added, .heading])
        XCTAssertEqual(numbers(detail.all), [nil, nil, nil, nil, nil, nil])
    }

    func testACPCreateShowsItsNewTextNumberedFromOne() throws {
        let diffs = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(#"[{"path": "/w/new.rs", "old_text": null, "new_text": "fn n() {}\nfn m() {}\n"}]"#.utf8)))
        let tool = try acpCall("edit", name: "Edit", input: ["filePath": "/w/new.rs"], output: "x", extra: ["diffs": diffs])
        XCTAssertEqual(ToolLine(tool).kind, .create)
        let detail = ToolDetail(tool)
        XCTAssertEqual(texts(detail.all), ["fn n() {}", "fn m() {}"])
        XCTAssertEqual(numbers(detail.all), [1, 2])
        XCTAssertEqual(detail.footer, "/w/ \u{00B7} new file")
    }

    func testACPEditWithoutDiffsFromAnOldComputerHasNoBody() throws {
        let tool = try acpCall("edit", name: "Edit", input: ["filePath": "/w/a.rs"], output: "Edit applied")
        let detail = ToolDetail(tool)
        XCTAssertTrue(detail.all.isEmpty)
        XCTAssertNotNil(detail.rawInput)
    }

    /// The details of Claude's result as the computer's mapper files them (`sdk_map.rs` `result_details`), read
    /// through the same decoder as the recording.
    func testTheComputersClaudeDetailsDecodeIntoTheDrawnDiff() throws {
        let payload = try object(
            #"{"result_details":{"type":"update","structuredPatch":[{"oldStart":10,"oldLines":2,"newStart":10,"newLines":3,"lines":[" a","-b","+c","+d"]}]}}"#)
        let tool = item(
            "Write", input: try object(#"{"file_path":"/w/a","content":"ignored"}"#), details: ToolResultDetails(payload: payload))
        XCTAssertEqual(ToolLine(tool).kind, .edit)
        let detail = ToolDetail(tool)
        XCTAssertEqual(texts(detail.all), ["a", "b", "c", "d"])
        XCTAssertEqual(numbers(detail.all), [10, nil, 11, 12])
    }

    func testAPatchThatHoldsOtherLinesThanItDeclaresIsNotNumbered() throws {
        let input = try object(#"{"file_path":"/w/a","old_string":"a","new_string":"b"}"#)
        let short = try details(#"{"result_details":{"structuredPatch":[{"oldStart":1,"oldLines":1,"newStart":1,"newLines":5,"lines":["-a","+b"]}]}}"#)
        let detail = ToolDetail(item("Edit", input: input, details: short))
        XCTAssertEqual(texts(detail.all), ["a", "b"], "drawn from the call's own old and new text")
        XCTAssertEqual(numbers(detail.all), [nil, nil])
        let odd = try details(#"{"result_details":{"structuredPatch":[{"oldStart":1,"oldLines":1,"newStart":1,"newLines":1,"lines":["-a","?b"]}]}}"#)
        XCTAssertEqual(numbers(ToolDetail(item("Edit", input: input, details: odd)).all), [nil, nil])
    }

    // MARK: The other kinds

    func testSearchAndFetchAndListShowTheirOutputAsReceived() throws {
        let search = ToolDetail(item("Grep", input: try object(#"{"pattern":"x"}"#), output: "a.swift:3:x\nb.swift:9:x"))
        XCTAssertEqual(texts(search.all), ["a.swift:3:x", "b.swift:9:x"])
        let fetch = ToolDetail(item("WebFetch", input: try object(#"{"url":"https://a.b"}"#), output: "Title\n\nBody"))
        XCTAssertEqual(texts(fetch.all), ["Title", "", "Body"])
        let list = ToolDetail(item("Glob", input: try object(#"{"pattern":"*"}"#), output: "a\nb\n"))
        XCTAssertEqual(texts(list.all), ["a", "b"])
    }

    func testWebSearchShowsRecordedStructuredResultsOrItsText() throws {
        let file = try XCTUnwrap(json("fixtures/codex/resume-web-search-0.164.0.json") as? [String: Any])
        let thread = try XCTUnwrap((file["result"] as? [String: Any])?["thread"] as? [String: Any])
        let items = try XCTUnwrap((thread["turns"] as? [[String: Any]])?.first?["items"] as? [[String: Any]])
        let search = try XCTUnwrap(items.first { $0["type"] as? String == "webSearch" })
        let input = try object(try string(["query": search["query"] as Any, "results": search["results"] as Any]))
        let detail = ToolDetail(item("WebSearch", input: input))
        XCTAssertEqual(detail.all[safe: 0], ToolDetail.Line(kind: .heading, number: nil, text: "Overview - Rust Forge"))
        XCTAssertEqual(detail.all[safe: 1], ToolDetail.Line(kind: .link, number: nil, text: "https://forge.rust-lang.org/"))
        XCTAssertEqual(detail.all.count, 2 * (search["results"] as? [Any] ?? []).count)
        let text = ToolDetail(item("WebSearch", input: try object(#"{"query":"swift"}"#), output: "one\ntwo"))
        XCTAssertEqual(texts(text.all), ["one", "two"])
    }

    func testMcpOfAFailedCallShowsOnlyItsError() throws {
        let detail = ToolDetail(item("mcp__linear__create_issue", input: try object(#"{"title":"t"}"#), status: .failed, output: "403"))
        XCTAssertEqual(texts(detail.all), ["403"])
    }

    // MARK: Plan

    private func todos(_ statuses: [String]) throws -> JSONValue {
        let rows = statuses.enumerated().map { #"{"content":"step \#($0.offset)","status":"\#($0.element)","activeForm":"Doing \#($0.offset)"}"# }
        return try object(#"{"todos":[\#(rows.joined(separator: ","))]}"#)
    }

    func testAPlanShowsItsStepsInOrderEachWithItsState() throws {
        let input = try object(
            #"{"todos":[{"content":"Fix the parser","status":"completed","activeForm":"Fixing the parser"},"#
                + #"{"content":"Add tests","status":"in_progress","activeForm":"Adding tests"},"#
                + #"{"content":"Ship it","status":"pending","activeForm":"Shipping it"},"#
                + #"{"content":"Tell everyone","status":"pending"}]}"#)
        let detail = ToolDetail(item("TodoWrite", input: input, output: "Todos have been modified successfully."))
        XCTAssertEqual(texts(detail.all), ["Fix the parser", "Add tests", "Ship it", "Tell everyone"])
        XCTAssertEqual(kinds(detail.all), [.step(.done), .step(.running), .step(.open), .step(.open)])
        XCTAssertEqual(numbers(detail.all), [nil, nil, nil, nil])
        XCTAssertNil(detail.footer)
        XCTAssertNotNil(detail.rawInput)
    }

    func testTheBoardsPlanShowsItsFiveSteps() {
        let detail = ToolDetail(ToolCallBoards.openedOthers[3])
        XCTAssertEqual(
            texts(detail.all),
            ["Read the sidebar and its model", "Group sessions by project", "Keep rows 2pt apart", "Test the sidebar", "Update the screenshots"])
        XCTAssertEqual(kinds(detail.all), [.step(.done), .step(.done), .step(.done), .step(.running), .step(.open)])
        XCTAssertNotNil(detail.rawInput)
    }

    func testAPlanOfLongTextHoldsEachStepOnOneLine() throws {
        let detail = ToolDetail(item("TodoWrite", input: try object(#"{"todos":[{"content":"a\n\tb  c","status":"pending"}]}"#)))
        XCTAssertEqual(texts(detail.all), ["a b c"])
    }

    func testAPlanWithoutAnExactSourceShowsNoStepsAndStillOffersItsRawInput() throws {
        let unknown = ToolDetail(item("TodoWrite", input: try todos(["completed", "paused"])))
        XCTAssertTrue(unknown.all.isEmpty, "a status this build does not know")
        XCTAssertNotNil(unknown.rawInput)
        XCTAssertTrue(ToolDetail(item("TodoWrite", input: try object(#"{"todos":[{"content":"a"}]}"#))).all.isEmpty)
        XCTAssertTrue(ToolDetail(item("TodoWrite", input: try object(#"{"todos":[]}"#))).all.isEmpty)
        XCTAssertTrue(ToolDetail(item("TodoWrite", input: try object("{}"))).all.isEmpty)
        let cut = ToolDetail(item("TodoWrite", input: try todos(["completed"]), truncatedCall: true))
        XCTAssertTrue(cut.all.isEmpty)
        XCTAssertNil(cut.rawInput)
        XCTAssertTrue(ToolDetail(item("TodoWrite", input: try todos(["completed"]), truncatedResult: true)).all.isEmpty)
    }

    func testALongPlanStopsAtFortyStepsAndOffersTheRest() throws {
        let detail = ToolDetail(item("TodoWrite", input: try todos(Array(repeating: "pending", count: 45))))
        XCTAssertEqual(detail.all.count, 45)
        XCTAssertEqual(detail.body.count, 40)
        XCTAssertEqual(detail.showMore, SessionWords.showMoreLines(5))
    }

    func testACodexPlanDrawsNoSteps() throws {
        let input = try object(#"{"explanation":"e","plan":[{"step":"Read","status":"completed"},{"step":"Edit","status":"pending"}]}"#)
        XCTAssertTrue(ToolDetail(item("update_plan", input: input)).all.isEmpty)
        let wire = try XCTUnwrap(json("fixtures/codex/plan-item-wire.json") as? [String: Any])
        let frames = try XCTUnwrap((wire["completed"] as? [String: Any])?["frames"] as? [[String: Any]])
        let events = try frames.map {
            try JSONDecoder().decode(Event.self, from: JSONSerialization.data(withJSONObject: try XCTUnwrap($0["event"])))
        }
        XCTAssertFalse(tools(events).contains { $0.category == .plan }, "Codex's plan reaches the timeline as prose, not as a call")
    }

    func testACallWithNoInputHasNoRawInput() {
        XCTAssertNil(ToolDetail(item("Bash", output: "x")).rawInput)
    }

    func testTextIsHeldDisplaySafe() {
        let detail = ToolDetail(item("Grep", output: "git push \u{202E}niam"))
        XCTAssertEqual(detail.all[safe: 0]?.text, "git push \u{FFFD}niam")
    }

    // MARK: Cut short

    func testAResultCutShortHasNoBodyDerivedFromIt() throws {
        var read = try claude("Read")
        read.output = nil
        read.details = nil
        read.isOutputTruncated = true
        let detail = ToolDetail(read)
        XCTAssertTrue(detail.all.isEmpty)
        XCTAssertTrue(detail.isCutShort)
        XCTAssertNotNil(detail.rawInput, "its call was whole")

        var bash = try claude("Bash")
        bash.output = nil
        bash.details = nil
        bash.isOutputTruncated = true
        XCTAssertEqual(texts(ToolDetail(bash).all), ["python3 -m unittest -v 2>&1 | tail -40"], "the command it was given is still its input")
        XCTAssertTrue(ToolDetail(bash).isCutShort)
    }

    func testACallCutShortHasNoBodyDerivedFromItsInputAndNoRawInput() throws {
        var write = try claude("Write")
        write.isTruncated = true
        var detail = ToolDetail(write)
        XCTAssertTrue(detail.all.isEmpty)
        XCTAssertNil(detail.rawInput)
        XCTAssertTrue(detail.isCutShort)

        var bash = try claude("Bash")
        bash.isTruncated = true
        detail = ToolDetail(bash)
        XCTAssertEqual(texts(detail.all).first, "test_add (test_calc.CalcTest) ... ok", "its output was whole; no command line")
        XCTAssertTrue(detail.isCutShort)
    }

    // MARK: The 40-line cap

    private func hunks(_ sizes: [Int], from starts: [Int]) -> String {
        let hunks = zip(sizes, starts).map { size, start -> String in
            let lines = (0..<size).map { index in index % 5 == 0 ? "-gone \(index)" : index % 5 == 1 ? "+new \(index)" : " keep \(index)" }
            let old = lines.filter { !$0.hasPrefix("+") }.count
            let new = lines.filter { !$0.hasPrefix("-") }.count
            let body = lines.map { "\"\($0)\"" }.joined(separator: ",")
            return #"{"oldStart":\#(start),"oldLines":\#(old),"newStart":\#(start),"newLines":\#(new),"lines":[\#(body)]}"#
        }
        return #"{"result_details":{"structuredPatch":[\#(hunks.joined(separator: ","))]}}"#
    }

    func testAMultiHunkEditOf538LinesShowsFortyAndTheRestOnRequest() throws {
        let payload = try object(hunks([100, 138, 200, 100], from: [10, 200, 500, 900]))
        let tool = item("Edit", input: try object(#"{"file_path":"/w/a.swift"}"#), details: ToolResultDetails(payload: payload))
        let detail = ToolDetail(tool)
        XCTAssertEqual(detail.all.count, 538)
        XCTAssertEqual(detail.body.count, 40)
        XCTAssertEqual(detail.body, Array(detail.all.prefix(40)))
        XCTAssertEqual(detail.remaining, 498)
        XCTAssertEqual(detail.showMore, "Show 498 more lines")
        // New-side numbering restarts at each hunk's newStart and a removed line has none.
        XCTAssertEqual(detail.all[safe: 0]?.number, nil)
        XCTAssertEqual(detail.all[safe: 1]?.number, 10)
        XCTAssertEqual(detail.all[safe: 2]?.number, 11)
        XCTAssertEqual(detail.all[safe: 100]?.number, nil)
        XCTAssertEqual(detail.all[safe: 101]?.number, 200)
        XCTAssertEqual(detail.all[safe: 438]?.number, nil)
        XCTAssertEqual(detail.all[safe: 439]?.number, 900)
        XCTAssertEqual(detail.all[safe: 537]?.number, 979, "100 lines, 20 of them removed, from 900")
    }

    func testTheCapIsExactlyFortyLines() throws {
        func detail(_ count: Int) -> ToolDetail {
            ToolDetail(item("Grep", output: (1...count).map { "line \($0)" }.joined(separator: "\n")))
        }
        XCTAssertNil(detail(40).remaining)
        XCTAssertNil(detail(40).showMore)
        XCTAssertEqual(detail(40).body.count, 40)
        XCTAssertEqual(detail(41).remaining, 1)
        XCTAssertEqual(detail(41).showMore, "Show 1 more line")
        XCTAssertEqual(detail(41).body.count, 40)
        XCTAssertEqual(detail(2).body.count, 2)
    }

    // MARK: Work and line bounds

    func testOneVeryLongLineIsCutAndCostsLinearWork() throws {
        let long = String(repeating: "x", count: 500_000)
        let started = Date()
        let output = ToolDetail(item("Bash", input: try object(#"{"command":"cat big"}"#), output: long))
        XCTAssertEqual(output.all.count, 2)
        XCTAssertEqual(output.all[safe: 1]?.text.count, ToolDetail.maxLineLength)
        let content = ToolDetail(item("Write", input: try object(try string(["file_path": "/w/a", "content": long])), details: try details(#"{"result_details":{"type":"create","structuredPatch":[]}}"#)))
        XCTAssertEqual(content.all.count, 1)
        XCTAssertEqual(content.all[safe: 0]?.text.count, ToolDetail.maxLineLength)
        let patch = ToolDetail(item("Edit", input: try object(#"{"file_path":"/w/a"}"#), details: try details(
            try string(["result_details": ["structuredPatch": [["oldStart": 1, "oldLines": 1, "newStart": 1, "newLines": 1, "lines": ["-a", "+" + long]]]]]))))
        XCTAssertEqual(patch.all.count, 2)
        XCTAssertEqual(patch.all[safe: 1]?.text.count, ToolDetail.maxLineLength)
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.0, "linear in the text, not quadratic")
        XCTAssertLessThan((try XCTUnwrap(ToolDetail(item("Bash", input: try object(try string(["command": long])), output: "x")).rawInput)).count, 10_000)
    }

    func testManyShortLinesCostLinearWork() throws {
        let text = (0..<100_000).map { "line \($0)" }.joined(separator: "\n")
        let started = Date()
        let detail = ToolDetail(item("Grep", output: text))
        XCTAssertEqual(detail.all.count, 100_000)
        XCTAssertEqual(detail.remaining, 99_960)
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.0)
    }

    func testAFallbackDiffPastTheBoundIsNotDrawn() throws {
        func edit(_ size: Int) throws -> ToolDetail {
            let side = String(repeating: "a\n", count: size / 2)
            return ToolDetail(item("Edit", input: try object(try string(["file_path": "/w/a", "old_string": side, "new_string": side + "b"]))))
        }
        let small = try edit(1_000)
        XCTAssertEqual(small.all.count, 500 + 501)
        XCTAssertEqual(small.all.filter { $0.kind == .removed }.count, 500)
        XCTAssertTrue(try edit(ToolDetail.maxFallbackDiffBytes).all.isEmpty, "two sides past the bound together")
    }

    // MARK: Laziness

    /// A `ToolDetail` is made by an app when a call is opened: `ToolDetail(tool)` is the only way to one, and nothing
    /// a `ToolItem` or a `ToolLine` holds is one, so building them parses nothing. This asserts it by the types they
    /// hold.
    func testBuildingToolItemsAndLinesBuildsNoDetail() throws {
        let bash = try claude("Bash")
        let edit = try claude("Edit")
        for index in 0..<3_000 {
            var tool = index % 2 == 0 ? bash : edit
            tool.toolUseID = "t\(index)"
            _ = ToolLine(tool)
        }
        let stored = (Array(Mirror(reflecting: bash).children) + Array(Mirror(reflecting: ToolLine(bash)).children))
            .map { String(describing: type(of: $0.value)) }
        XCTAssertFalse(stored.contains { $0.contains("ToolDetail") }, "\(stored)")
    }
}

private extension Array where Element == ToolDetail.Line {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
