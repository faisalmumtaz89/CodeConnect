import XCTest

@testable import CodeConnectKit

/// What a tool result carries into its call's item: whether the computer cut it short (apart from its call's input),
/// the details it sends beside its text, and when the call and its result were filed.
final class ToolResultTests: XCTestCase {
    private func event(
        _ seq: Int, _ kind: String, _ source: String, _ payload: String, at second: Int? = nil
    ) throws -> Event {
        let second = second ?? seq
        let json = """
            {"seq":\(seq),"session_uid":"s","session_id":"s","ts":"2027-01-15T08:00:\(String(format: "%02d", second)).000Z",\
            "kind":"\(kind)","source":"\(source)","payload":\(payload)}
            """
        return try JSONDecoder().decode(Event.self, from: Data(json.utf8))
    }

    private func tools(_ events: [Event]) -> [ToolItem] {
        TimelineBuilder.build(events).compactMap { item in
            if case .tool(let tool) = item.content { return tool }
            return nil
        }
    }

    private func read(at second: Int = 1) throws -> Event {
        try event(1, "tool_call", "hook", #"{"tool_use_id":"t1","tool_name":"Read","tool_input":{"file_path":"/w/a"}}"#, at: second)
    }

    private let cut = #"{"tool_use_id":"t1","_codeconnect_truncated":true,"_original_bytes":900000,"_preview":"{"}"#

    // MARK: Completeness

    func testACompleteCallWhoseResultWasCutShortIsCutShortOnItsOutputAlone() throws {
        let tool = try XCTUnwrap(tools([read(), event(2, "tool_result", "hook", cut)]).first)
        XCTAssertFalse(tool.isTruncated)
        XCTAssertTrue(tool.isOutputTruncated)
        XCTAssertTrue(tool.isCutShort)
        XCTAssertNil(tool.output, "a cut result is never read as an output")
        XCTAssertNotNil(tool.input, "the call's input was whole")
        XCTAssertEqual(tool.status, .succeeded)
        XCTAssertNil(tool.details)
    }

    func testACallCutShortWhoseResultIsWholeKeepsItsOutput() throws {
        let call = try event(1, "tool_call", "hook", #"{"tool_use_id":"t1","_codeconnect_truncated":true,"_preview":"{"}"#)
        let result = try event(2, "tool_result", "hook", #"{"tool_use_id":"t1","tool_name":"Read","tool_response":"contents"}"#)
        let tool = try XCTUnwrap(tools([call, result]).first)
        XCTAssertTrue(tool.isTruncated)
        XCTAssertFalse(tool.isOutputTruncated)
        XCTAssertTrue(tool.isCutShort)
        XCTAssertEqual(tool.output, "contents")
    }

    func testAResultCutShortKeepsHowItsCallEnded() throws {
        func status(_ source: String, _ payload: String) throws -> ToolItem {
            let call = try event(1, "tool_call", source, #"{"tool_use_id":"t1","tool_name":"Bash","tool_input":{"command":"x"}}"#)
            return try XCTUnwrap(tools([call, event(2, "tool_result", source, payload)]).first)
        }
        let hosted = try status("sdk", #"{"tool_use_id":"t1","is_error":true,"_codeconnect_truncated":true,"_preview":"{"}"#)
        XCTAssertEqual(hosted.status, .failed)
        XCTAssertTrue(hosted.isOutputTruncated)
        XCTAssertNil(hosted.output)
        let codex = try status("codex", #"{"tool_use_id":"t1","tool":"command","status":"completed","exit_code":2,"_codeconnect_truncated":true,"_preview":"{"}"#)
        XCTAssertEqual(codex.status, .failed, "its exit code, which the computer kept")
        XCTAssertTrue(codex.isOutputTruncated)
        XCTAssertNil(codex.details, "a result cut short carries no details")
        let stopped = try status("codex", #"{"tool_use_id":"t1","tool":"command","interrupted":true,"_codeconnect_truncated":true,"_preview":"{"}"#)
        XCTAssertEqual(stopped.status, .interrupted)
    }

    func testAResultWhoseCallWasNeverSeenAndWasCutShortIsCutShort() throws {
        let tool = try XCTUnwrap(
            tools([event(2, "tool_result", "acp", #"{"tool_use_id":"c9","tool":"read","status":"failed","_codeconnect_truncated":true,"_preview":"{"}"#)]).first)
        XCTAssertFalse(tool.callSeen)
        XCTAssertFalse(tool.isTruncated, "the call's input is not known to have been cut: it is not known")
        XCTAssertNil(tool.input)
        XCTAssertTrue(tool.isOutputTruncated)
        XCTAssertEqual(tool.status, .failed)
        XCTAssertNil(tool.output)
    }

    func testAWholeResultReplacesAnEarlierCutOneWhicheverArrivesFirst() throws {
        let whole = try event(3, "tool_result", "hook", #"{"tool_use_id":"t1","tool_name":"Read","tool_response":"contents"}"#)
        let early = try XCTUnwrap(tools([read(), event(2, "tool_result", "hook", cut), whole]).first)
        XCTAssertFalse(early.isOutputTruncated)
        XCTAssertEqual(early.output, "contents")
        let wholeFirst = try event(2, "tool_result", "hook", #"{"tool_use_id":"t1","tool_name":"Read","tool_response":"contents"}"#)
        let late = try XCTUnwrap(tools([read(), wholeFirst, event(3, "tool_result", "hook", cut)]).first)
        XCTAssertFalse(late.isOutputTruncated, "a cut copy never undoes a whole result")
        XCTAssertEqual(late.output, "contents")
        let transcript = try event(
            3, "tool_result", "transcript",
            #"{"message":{"content":[{"type":"tool_result","tool_use_id":"t1","content":"from the transcript"}]}}"#)
        let filled = try XCTUnwrap(tools([read(), event(2, "tool_result", "hook", cut), transcript]).first)
        XCTAssertEqual(filled.output, "from the transcript", "a cut result leaves no text for a whole one to be shadowed by")
        XCTAssertFalse(filled.isOutputTruncated)
    }

    // MARK: Details

    private func details(_ payload: String, source: String = "sdk") throws -> ToolResultDetails? {
        let call = try event(1, "tool_call", source, #"{"tool_use_id":"t1","tool_name":"Edit","tool_input":{}}"#)
        return tools([call, try event(2, "tool_result", source, payload)]).first?.details
    }

    private func claude(_ details: String) -> String {
        #"{"message":{"content":[{"type":"tool_result","tool_use_id":"t1","content":"ok"}]},"result_details":\#(details)}"#
    }

    func testClaudesDetailsReachTheItem() throws {
        let edit = try XCTUnwrap(try details(claude(#"""
            {"structuredPatch":[{"oldStart":3,"oldLines":4,"newStart":3,"newLines":4,
              "lines":[" "," "," def average(values):","-    return a","+    return b"]}]}
            """#)))
        XCTAssertEqual(edit.patch.count, 1)
        XCTAssertEqual(edit.patch[0].newStart, 3)
        XCTAssertEqual(edit.patch[0].lines.last, "+    return b")
        XCTAssertNil(edit.written)
        let write = try XCTUnwrap(try details(claude(#"{"type":"create","structuredPatch":[]}"#)))
        XCTAssertEqual(write.written, .create)
        XCTAssertEqual(write.patch, [])
        let lines = try XCTUnwrap(try details(claude(#"{"file":{"numLines":7,"startLine":1,"totalLines":7}}"#)))
        XCTAssertEqual(lines.lines, ToolResultDetails.Lines(numLines: 7, startLine: 1, totalLines: 7))
        let agent = try XCTUnwrap(try details(claude(#"{"totalToolUseCount":1,"totalDurationMs":14041}"#)))
        XCTAssertEqual(agent.subagentCalls, 1)
        XCTAssertEqual(agent.subagentMS, 14041)
    }

    func testAnExitCodeReachesTheItemAndNeedsNoSecondRead() throws {
        let codex = try XCTUnwrap(try details(
            #"{"tool_use_id":"t1","tool":"command","status":"completed","exit_code":3,"aggregated_output":"boom"}"#,
            source: "codex"))
        XCTAssertEqual(codex.exitCode, 3)
        let call = try event(1, "tool_call", "codex", #"{"tool_use_id":"t1","tool_name":"command","tool_input":{}}"#)
        let tool = try XCTUnwrap(tools([call, event(2, "tool_result", "codex",
            #"{"tool_use_id":"t1","tool":"command","status":"completed","exit_code":0,"aggregated_output":"fine"}"#)]).first)
        XCTAssertEqual(tool.details?.exitCode, 0, "a clean exit is a fact too")
        XCTAssertEqual(tool.status, .succeeded)
    }

    func testACPDiffsReachTheItemWithAnAbsentOldTextNil() throws {
        let acp = try XCTUnwrap(try details(
            #"{"tool_use_id":"t1","tool":"edit","status":"completed","aggregated_output":"x","diffs":[{"path":"/w/a","old_text":"one","new_text":"two"},{"path":"/w/b","old_text":null,"new_text":"new"}]}"#,
            source: "acp"))
        XCTAssertEqual(acp.diffs, [
            .init(path: "/w/a", oldText: "one", newText: "two"), .init(path: "/w/b", oldText: nil, newText: "new"),
        ])
    }

    func testAPartlyUnreadableListIsNoneRatherThanSome() throws {
        let hunks = try XCTUnwrap(try details(claude(#"{"type":"update","structuredPatch":[{"oldStart":1,"oldLines":1,"newStart":1,"newLines":1,"lines":["+a"]},{"oldStart":"x"}]}"#)))
        XCTAssertEqual(hunks.patch, [])
        XCTAssertEqual(hunks.written, .update)
        let diffs = try XCTUnwrap(try details(
            #"{"tool_use_id":"t1","tool":"edit","status":"completed","exit_code":1,"diffs":[{"path":"/w/a","new_text":"two"},{"old_text":"x"}]}"#,
            source: "acp"))
        XCTAssertEqual(diffs.diffs.map(\.path), [], "one diff unread: none are drawn")
        XCTAssertEqual(diffs.exitCode, 1)
    }

    func testAResultWithoutDetailsHasNone() throws {
        XCTAssertNil(try details(#"{"message":{"content":[{"type":"tool_result","tool_use_id":"t1","content":"ok"}]}}"#))
        XCTAssertNil(try details(claude("{}")))
        XCTAssertNil(try details(#"{"tool_use_id":"t1","tool":"edit","status":"completed","aggregated_output":"x"}"#, source: "acp"))
        XCTAssertNil(try details(#"{"tool_use_id":"t1","tool_name":"Read","tool_response":"contents"}"#, source: "hook"))
    }

    func testACutResultCarriesNoDetailsWhateverItsPayloadHolds() throws {
        XCTAssertNil(try details(#"{"tool_use_id":"t1","_codeconnect_truncated":true,"result_details":{"type":"create"},"exit_code":1}"#))
    }

    func testAnOldDaemonsResultReadsAsBefore() throws {
        let tool = try XCTUnwrap(tools([
            read(), event(2, "tool_result", "hook", #"{"tool_use_id":"t1","tool_name":"Read","duration_ms":12,"tool_response":"contents"}"#),
        ]).first)
        XCTAssertEqual(tool.output, "contents")
        XCTAssertEqual(tool.durationMS, 12)
        XCTAssertEqual(tool.status, .succeeded)
        XCTAssertFalse(tool.isCutShort)
        XCTAssertNil(tool.details)
    }

    // MARK: Timing

    func testACallKeepsWhenItsEventAndItsResultsWereFiled() throws {
        let tool = try XCTUnwrap(tools([
            read(at: 1), event(2, "tool_result", "hook", #"{"tool_use_id":"t1","tool_name":"Read","tool_response":"c"}"#, at: 4),
        ]).first)
        XCTAssertEqual(tool.startedAt, ISO8601.parse("2027-01-15T08:00:01.000Z"))
        XCTAssertEqual(tool.endedAt, ISO8601.parse("2027-01-15T08:00:04.000Z"))
        XCTAssertEqual(tool.measuredMS, 3000)
    }

    func testTheProvidersDurationWinsOverTheTimeBetweenEvents() throws {
        let tool = try XCTUnwrap(tools([
            read(at: 1),
            event(2, "tool_result", "hook", #"{"tool_use_id":"t1","tool_name":"Read","duration_ms":40,"tool_response":"c"}"#, at: 4),
        ]).first)
        XCTAssertEqual(tool.measuredMS, 40)
    }

    func testNoMeasureWhereATimeIsMissingOrTheResultPrecedesItsCall() throws {
        let orphan = try XCTUnwrap(tools([
            event(2, "tool_result", "hook", #"{"tool_use_id":"t1","tool_name":"Read","tool_response":"c"}"#, at: 4),
        ]).first)
        XCTAssertNil(orphan.startedAt, "a start is never guessed")
        XCTAssertNotNil(orphan.endedAt)
        XCTAssertNil(orphan.measuredMS)
        let running = try XCTUnwrap(tools([read()]).first)
        XCTAssertNotNil(running.startedAt)
        XCTAssertNil(running.endedAt)
        XCTAssertNil(running.measuredMS)
        let backwards = try XCTUnwrap(tools([
            read(at: 9), event(2, "tool_result", "hook", #"{"tool_use_id":"t1","tool_name":"Read","tool_response":"c"}"#, at: 4),
        ]).first)
        XCTAssertNil(backwards.measuredMS)
    }

    func testACallFiledOnlyByTheTranscriptStartsWithItsMessage() throws {
        let message = try event(
            1, "agent_message", "transcript",
            #"{"message":{"content":[{"type":"tool_use","id":"t1","name":"Read","input":{"file_path":"/w/a"}}]}}"#, at: 2)
        let result = try event(
            2, "tool_result", "transcript",
            #"{"message":{"content":[{"type":"tool_result","tool_use_id":"t1","content":"c"}]}}"#, at: 5)
        let tool = try XCTUnwrap(tools([message, result]).first)
        XCTAssertEqual(tool.measuredMS, 3000)
    }
}
