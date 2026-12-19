import XCTest

@testable import CodeConnectKit

/// An approved call is one line on its call: the answered card is joined to its call, ends the run its call is in, and
/// says "Allowed" or "Denied" only for a decision CodeConnect recorded. Three decisions, each tested apart: the join
/// (`ApprovalJoin`), the boundary (`ConversationRows.runs`) and the verdict (`ToolApproval.verdict`).
///
/// Built from the recorded wires: `claude/denied-call-wire.json` (an allow, then a deny, both from the phone),
/// `codex/phone-turn-stream-0.153.4.json` (an answer from the phone, then one at the computer), `codex/declined-command-wire.json`
/// and `claude/approvals-before-34-wire.json` (answers CodeConnect could not confirm). The Codex recording is older
/// than the computer naming the item on its approval request, so the item is added to those events as the computer now
/// sends it (`withItem`).
final class ApprovalLineTests: XCTestCase {
    private let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../")
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    // MARK: Events

    private func json(_ path: String) throws -> Any {
        try JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent(path)))
    }

    private func decode(_ rows: [[String: Any]]) throws -> [Event] {
        try JSONDecoder().decode([Event].self, from: JSONSerialization.data(withJSONObject: rows))
    }

    private func claudeWire() throws -> [[String: Any]] {
        try XCTUnwrap(json("fixtures/claude/denied-call-wire.json") as? [[String: Any]])
    }

    private func codexWire(withItems: Bool = true) throws -> [[String: Any]] {
        let frames = try XCTUnwrap((json("fixtures/codex/phone-turn-stream-0.153.4.json") as? [String: Any])?["frames"] as? [[String: Any]])
        let events = frames.compactMap { $0["event"] as? [String: Any] }
        return withItems ? withItem(events) : events
    }

    /// The approval requests of a Codex recording carry the call's item, as the computer now names it: the item of the
    /// call filed just before the request.
    private func withItem(_ rows: [[String: Any]]) -> [[String: Any]] {
        var call: Any?
        return rows.map { row in
            var row = row
            if row["kind"] as? String == "tool_call" { call = row["item_id"] }
            if row["kind"] as? String == "approval_request" { row["item_id"] = call }
            return row
        }
    }

    private func only(_ rows: [[String: Any]], _ seqs: ClosedRange<Int>) -> [[String: Any]] {
        rows.filter { seqs.contains($0["seq"] as? Int ?? 0) }
    }

    private func edited(_ rows: [[String: Any]], seq: Int, _ change: (inout [String: Any]) -> Void) -> [[String: Any]] {
        rows.map { row in
            guard row["seq"] as? Int == seq else { return row }
            var row = row
            change(&row)
            return row
        }
    }

    private func payload(_ row: inout [String: Any], _ change: (inout [String: Any]) -> Void) {
        var payload = row["payload"] as? [String: Any] ?? [:]
        change(&payload)
        row["payload"] = payload
    }

    private func stamp(_ second: Double) -> String {
        let whole = Int(second)
        return String(format: "2027-01-15T08:%02d:%02d.%03dZ", whole / 60, whole % 60, Int((second - Double(whole)) * 1000 + 0.5))
    }

    private func row(
        _ seq: Int, _ kind: String, _ source: String, _ payload: [String: Any], at second: Double = 0, turn: String? = nil,
        item: String? = nil, session: String = "s"
    ) -> [String: Any] {
        var row: [String: Any] = [
            "seq": seq, "session_uid": session, "session_id": session, "ts": stamp(second), "kind": kind, "source": source,
            "payload": payload,
        ]
        if let turn { row["turn_id"] = turn }
        if let item { row["item_id"] = item }
        return row
    }

    private func call(
        _ seq: Int, _ id: String, _ input: [String: Any] = ["command": "make"], name: String = "Bash", at second: Double = 0,
        turn: String? = nil, session: String = "s"
    ) -> [String: Any] {
        row(seq, "tool_call", "hook", ["tool_use_id": id, "tool_name": name, "tool_input": input], at: second, turn: turn, session: session)
    }

    private func result(_ seq: Int, _ id: String, at second: Double, failed: Bool = false, session: String = "s") -> [String: Any] {
        row(
            seq, "tool_result", "sdk",
            ["message": ["content": [["type": "tool_result", "tool_use_id": id, "content": "ok", "is_error": failed]]]],
            at: second, session: session)
    }

    private func card(
        _ id: String, name: String = "Bash", input: [String: Any] = ["command": "make"], item: String? = nil,
        seq: Int, at second: Double, turn: String? = nil, session: String = "s"
    ) -> [String: Any] {
        row(
            seq, "approval_request", "daemon",
            [
                "card": [
                    "request_id": id, "tool_name": name, "tool_input": input, "display_text": "\(name)", "payload_hash": "h",
                    "generation": 0,
                ] as [String: Any]
            ], at: second, turn: turn, item: item, session: session)
    }

    private func answer(
        _ id: String, _ decision: [String: Any] = ["type": "allow"], by: String = "phone", seq: Int, at second: Double,
        indeterminate: Bool = false, session: String = "s"
    ) -> [String: Any] {
        var payload: [String: Any] = [
            "request_id": id, "session_id": session, "decision": decision, "resolved_by": by, "applied_via": "hook_return",
            "resolved_at": stamp(second),
        ]
        if indeterminate { payload["indeterminate"] = true }
        return row(seq, "approval_resolved", "daemon", payload, at: second, session: session)
    }

    /// A Claude call asked, approved and finished: the call, its card, the answer, its result.
    private func approved(
        _ id: String, seq: Int, start: Double = 0, asked: Double = 1, answered: Double = 3, end: Double = 3.5,
        decision: [String: Any] = ["type": "allow"], by: String = "phone", turn: String? = nil, failed: Bool = false
    ) -> [[String: Any]] {
        [
            call(seq, id, at: start, turn: turn), card(id, seq: seq + 1, at: asked),
            answer(id, decision, by: by, seq: seq + 2, at: answered), result(seq + 3, id, at: end, failed: failed),
        ]
    }

    private func items(_ rows: [[String: Any]]) throws -> [TimelineItem] { TimelineBuilder.build(try decode(rows)) }

    private func calls(_ items: [TimelineItem]) -> [ToolItem] {
        items.compactMap { if case .tool(let tool) = $0.content { tool } else { nil } }
    }

    private func cards(_ items: [TimelineItem]) -> [ApprovalItem] {
        items.compactMap { if case .approval(let card) = $0.content { card } else { nil } }
    }

    private func line(_ tool: ToolItem) -> ToolLine { ToolLine(tool) }

    // MARK: Joined and answered: Claude

    func testAnAllowedClaudeCallIsOneLineSayingAllowed() throws {
        let built = try items(only(claudeWire(), 3...6))
        let tool = try XCTUnwrap(calls(built).first)
        XCTAssertEqual(tool.approval?.verdict, .allowed)
        XCTAssertEqual(tool.approval?.requestedAt, ISO8601.parse("2026-11-15T10:31:52.059Z"))
        XCTAssertEqual(tool.approval?.answeredAt, ISO8601.parse("2026-11-15T10:31:57.019Z"))

        let drawn = TimelineBuilder.drawn(built)
        XCTAssertEqual(calls(drawn).count, 1)
        XCTAssertTrue(cards(drawn).isEmpty, "the answered card is no row of its own")
        XCTAssertEqual(line(tool).verb, "Ran")
        XCTAssertEqual(line(tool).edge, "Allowed · 0.1s", "the call's own 57 ms, the 4.96 s the person took left out")
        XCTAssertEqual(tool.measuredMS, 57)
        XCTAssertTrue(line(tool).spoken(now: t0).contains("allowed"), line(tool).spoken(now: t0))
    }

    func testTheTimelineKeepsTheAnsweredCardForWhatReadsItByItsID() throws {
        let built = try items(only(claudeWire(), 3...6))
        let kept = try XCTUnwrap(cards(built).first)
        XCTAssertTrue(kept.onItsCall)
        XCTAssertNotNil(kept.outcome, "the card still says how it was answered")
        XCTAssertFalse(kept.isPending)
    }

    func testADeniedClaudeCallWantedToRunAndSaysDenied() throws {
        let built = try items(claudeWire())
        let denied = try XCTUnwrap(calls(built).last)
        XCTAssertEqual(denied.status, .denied)
        XCTAssertEqual(denied.approval?.verdict, .denied)
        XCTAssertEqual(line(denied).verb, "Wanted to run")
        XCTAssertEqual(line(denied).edge, "Denied")
        XCTAssertTrue(line(denied).spoken(now: t0).contains("Denied"), line(denied).spoken(now: t0))
        XCTAssertTrue(cards(TimelineBuilder.drawn(built)).isEmpty)
    }

    func testAnApprovedCallThatFailedReadsAsItsFailureNotAsAllowed() throws {
        let built = try items(approved("t1", seq: 1, failed: true))
        let tool = try XCTUnwrap(calls(built).first)
        XCTAssertEqual(tool.status, .failed)
        XCTAssertEqual(tool.approval?.verdict, .allowed, "the decision is recorded; the line does not claim it")
        XCTAssertEqual(line(tool).edge, "Failed · 1.5s", "3.5 s from call to result, less the 2 s the person took")
        XCTAssertFalse(line(tool).spoken(now: t0).lowercased().contains("allowed"))
    }

    func testAnApprovedCallThatWasInterruptedReadsAsStoppedNotAsAllowed() throws {
        var rows = approved("t1", seq: 1)
        rows[3] = row(4, "tool_result", "hook", ["tool_use_id": "t1", "tool_response": ["interrupted": true]], at: 3.5)
        let tool = try XCTUnwrap(calls(items(rows)).first)
        XCTAssertEqual(tool.status, .interrupted)
        XCTAssertEqual(line(tool).edge, "Stopped · 1.5s")
    }

    func testAnAllowedCallWithNoMeasuredTimeSaysOnlyAllowed() throws {
        let rows = approved("t1", seq: 1, start: 0, asked: 0.001, answered: 0.002, end: 0.003)
        let tool = try XCTUnwrap(calls(items(rows)).first)
        XCTAssertNil(tool.measuredMS.flatMap { Format.duration(ms: $0) })
        XCTAssertEqual(line(tool).edge, "Allowed")
    }

    // MARK: Joined and answered: Codex

    func testACodexCallAnsweredFromThePhoneSaysAllowed() throws {
        let built = try items(only(codexWire(), 4...7))
        let tool = try XCTUnwrap(calls(built).first)
        XCTAssertEqual(tool.approval?.verdict, .allowed)
        XCTAssertNotNil(tool.approval?.answeredAt)
        XCTAssertEqual(TimelineBuilder.drawn(built).count, 1)
        XCTAssertEqual(line(tool).edge, "Allowed")
    }

    func testACodexCallAnsweredAtTheComputerIsOwnLineWithNoWord() throws {
        let built = try items(only(codexWire(), 14...17))
        let tool = try XCTUnwrap(calls(built).first)
        XCTAssertNotNil(tool.approval, "its card is joined: the call stands alone")
        XCTAssertNil(tool.approval?.verdict, "an answer at the computer records no decision")
        XCTAssertTrue(cards(TimelineBuilder.drawn(built)).isEmpty)
        XCTAssertFalse(line(tool).edge?.contains("Allowed") ?? false)
        XCTAssertFalse(line(tool).spoken(now: t0).lowercased().contains("allowed"))
    }

    func testADeclinedCodexCommandWantedToRunAndSaysDenied() throws {
        let rows = try only(codexWire(), 4...7)
        let declined = edited(rows, seq: 6) { row in
            payload(&row) { $0["decision"] = ["type": "option_id", "option_id": "cancel"] }
        }
        let withStatus = edited(declined, seq: 7) { row in payload(&row) { $0["status"] = "declined" } }
        let tool = try XCTUnwrap(calls(items(withStatus)).first)
        XCTAssertEqual(tool.approval?.verdict, .denied)
        XCTAssertEqual(line(tool).verb, "Wanted to run")
        XCTAssertEqual(line(tool).edge, "Denied")
    }

    func testTheRecordedDeclinedCommandWithNoCardStillSaysDenied() throws {
        let frames = try XCTUnwrap((json("fixtures/codex/declined-command-wire.json") as? [String: Any])?["frames"] as? [[String: Any]])
        let tool = try XCTUnwrap(calls(items(frames.compactMap { $0["event"] as? [String: Any] })).first)
        XCTAssertNil(tool.approval)
        XCTAssertEqual(line(tool).edge, "Denied")
    }

    // MARK: Unjoined cards stay cards

    func testACodexCardWithNoItemStaysACard() throws {
        let built = try items(only(codexWire(withItems: false), 4...7))
        XCTAssertNil(calls(built).first?.approval, "the request id is not the call's id")
        let drawn = TimelineBuilder.drawn(built)
        XCTAssertEqual(cards(drawn).count, 1)
        XCTAssertFalse(try XCTUnwrap(cards(drawn).first).onItsCall)
    }

    func testACodexMCPElicitationCardStaysACard() throws {
        var rows = try only(codexWire(), 4...7)
        rows[1]["item_id"] = nil
        let built = try items(rows)
        XCTAssertNil(calls(built).first?.approval)
        XCTAssertEqual(cards(TimelineBuilder.drawn(built)).count, 1)
    }

    func testAnACPCardWithoutTheCallsIDStaysACard() throws {
        let rows = [
            row(1, "tool_call", "acp", ["tool_use_id": "call_8f2a", "tool_name": "Run", "tool_input": ["command": "ls"], "kind": "execute"], at: 0),
            card("start-1/51", seq: 2, at: 1),
            answer("start-1/51", seq: 3, at: 2),
            row(4, "tool_result", "acp", ["tool_use_id": "call_8f2a", "tool": "execute", "status": "completed"], at: 3),
        ]
        let built = try items(rows)
        XCTAssertNil(calls(built).first?.approval)
        XCTAssertEqual(cards(TimelineBuilder.drawn(built)).count, 1)
    }

    func testAnACPCardNamingTheCallsIDJoinsIt() throws {
        let rows = [
            row(1, "tool_call", "acp", ["tool_use_id": "call_8f2a", "tool_name": "Run", "tool_input": ["command": "ls"], "kind": "execute"], at: 0),
            card("start-1/51", item: "call_8f2a", seq: 2, at: 1),
            answer("start-1/51", seq: 3, at: 2),
            row(4, "tool_result", "acp", ["tool_use_id": "call_8f2a", "tool": "execute", "status": "completed"], at: 3),
        ]
        let built = try items(rows)
        XCTAssertEqual(calls(built).first?.approval?.verdict, .allowed)
        XCTAssertTrue(cards(TimelineBuilder.drawn(built)).isEmpty)
    }

    func testAClaudeCardIsNotJoinedByTheItemOfACodexCall() throws {
        let rows = [
            row(1, "tool_call", "codex", ["tool": "command_execution", "command": "ls"], at: 0, item: "exec-1"),
            card("exec-1", seq: 2, at: 1),
            answer("exec-1", seq: 3, at: 2),
        ]
        XCTAssertNil(calls(try items(rows)).first?.approval, "a Codex call is joined by the item its request names, never the request id")
    }

    func testACardWhoseCallIsNotLoadedYetStaysACardAndFoldsOnceTheCallArrives() throws {
        let both = approved("t1", seq: 1)
        let cardOnly = Array(both.dropFirst())
        let early = try items(Array(cardOnly.prefix(2)))
        XCTAssertEqual(cards(TimelineBuilder.drawn(early)).count, 1, "its call is on a page not loaded")
        XCTAssertFalse(try XCTUnwrap(cards(early).first).onItsCall)

        let later = try items(both)
        XCTAssertEqual(calls(later).first?.approval?.verdict, .allowed)
        XCTAssertTrue(cards(TimelineBuilder.drawn(later)).isEmpty)
    }

    func testACardWhoseCallIsOnlyAResultStaysACard() throws {
        let rows = Array(approved("t1", seq: 1).dropFirst())
        let built = try items(rows)
        XCTAssertEqual(calls(built).count, 1)
        XCTAssertFalse(try XCTUnwrap(calls(built).first).callSeen)
        XCTAssertNil(calls(built).first?.approval)
        XCTAssertEqual(cards(TimelineBuilder.drawn(built)).count, 1)
    }

    func testAPendingCardStaysACardAndItsCallHasNoApproval() throws {
        let built = try items(Array(approved("t1", seq: 1).prefix(2)))
        XCTAssertNil(calls(built).first?.approval)
        XCTAssertEqual(cards(TimelineBuilder.drawn(built)).count, 1)
        XCTAssertTrue(try XCTUnwrap(cards(built).first).isPending)
    }

    func testCardsThatAreNotApprovalsOfACallAreNotJoined() throws {
        for (name, input) in [
            ("ExitPlanMode", ["plan": "do it"]), ("mcp__codeconnect__msg_send", ["to": "x"]),
            ("sessions_start", ["sessions": "x"]),
        ] as [(String, [String: Any])] {
            let rows = [
                call(1, "t1", input, name: name), card("t1", name: name, input: input, seq: 2, at: 1), answer("t1", seq: 3, at: 2),
                result(4, "t1", at: 3),
            ]
            let tool = try XCTUnwrap(calls(items(rows)).first, name)
            XCTAssertNil(tool.approval, name)
        }
    }

    // MARK: The join is to exactly one call of the same session and turn

    func testEqualIDsInTwoSessionsDoNotJoinAcrossThem() throws {
        let mine = approved("t1", seq: 1)
        let other = [call(10, "t1", at: 0, session: "other"), result(11, "t1", at: 1, session: "other")]
        let built = try items(mine + other)
        let byApproval = calls(built).map { $0.approval != nil }
        XCTAssertEqual(byApproval, [true, false], "the other session's call of the same id is not this card's")

        let onlyTheOther = try items([card("t1", seq: 1, at: 1), answer("t1", seq: 2, at: 2)] + other)
        XCTAssertNil(calls(onlyTheOther).first?.approval)
        XCTAssertEqual(cards(TimelineBuilder.drawn(onlyTheOther)).count, 1)
    }

    func testTheSameRequestDeliveredTwiceStillJoinsItsOneCall() throws {
        let rows = approved("t1", seq: 1) + [card("t1", seq: 5, at: 1)]
        let built = try items(rows)
        XCTAssertEqual(calls(built).count, 1)
        XCTAssertEqual(calls(built).first?.approval?.verdict, .allowed)
        XCTAssertTrue(cards(TimelineBuilder.drawn(built)).isEmpty)
    }

    func testACallDeliveredTwiceIsAmbiguousAndItsCardStays() throws {
        let rows = approved("t1", seq: 1) + [call(5, "t1", at: 0)]
        let built = try items(rows)
        XCTAssertEqual(calls(built).count, 2)
        XCTAssertTrue(calls(built).allSatisfy { $0.approval == nil })
        XCTAssertEqual(cards(TimelineBuilder.drawn(built)).count, 1)
    }

    func testATurnMismatchIsNotJoined() throws {
        let call = row(1, "tool_call", "codex", ["tool": "command_execution", "command": "ls"], at: 0, turn: "turn-a", item: "exec-1")
        for (turn, joined) in [("turn-a", true), ("turn-b", false), (nil, true)] as [(String?, Bool)] {
            let rows = [
                call, card("opaque", item: "exec-1", seq: 2, at: 1, turn: turn), answer("opaque", seq: 3, at: 2),
            ]
            let tool = try XCTUnwrap(calls(items(rows)).first)
            XCTAssertEqual(tool.approval != nil, joined, "card turn \(turn ?? "none")")
        }
    }

    // MARK: Boundary

    private func folded(_ built: [TimelineItem]) -> [ConversationRows.Row] {
        let drawn = TimelineBuilder.drawn(built)
        return ConversationRows.folded(drawn, places: TimelineItem.places(drawn), latest: 5)
    }

    private func read(_ seq: Int, _ id: String) -> [[String: Any]] {
        [
            call(seq, id, ["file_path": "/w/\(id)"], name: "Read", at: Double(seq)),
            result(seq + 1, id, at: Double(seq) + 0.5),
        ]
    }

    func testAnApprovedCallBreaksARunOnBothSidesAndStillCounts() throws {
        for verdictless in [false, true] {
            let rows =
                read(1, "r1") + read(3, "r2")
                + approved("t3", seq: 5, start: 5, asked: 6, answered: 7, end: 8, by: verdictless ? "timeout" : "phone")
                + read(9, "r4") + read(11, "r5")
            let rowsDrawn = folded(try items(rows))
            XCTAssertEqual(
                rowsDrawn.map { row -> String in
                    switch row {
                    case .run(let run): "run \(run.calls)"
                    case .item(let item, _): if case .tool = item.content { "line" } else { "other" }
                    case .window: "window"
                    }
                }, ["run 2", "line", "run 2"], "verdictless: \(verdictless)")
            let total = rowsDrawn.reduce(0) { sum, row in
                switch row {
                case .run(let run): sum + run.calls
                case .item(let item, _): if case .tool = item.content { sum + 1 } else { sum }
                case .window: sum
                }
            }
            XCTAssertEqual(total, 5, "the approved call still counts")
        }
    }

    func testAPendingCardStillEndsTheRunAsACardRow() throws {
        let rows = read(1, "r1") + read(3, "r2") + Array(approved("t3", seq: 5).prefix(2)) + read(9, "r4") + read(11, "r5")
        let kinds = folded(try items(rows)).map { row -> String in
            switch row {
            case .run: "run"
            case .item(let item, _): if case .approval = item.content { "card" } else { "line" }
            case .window: "window"
            }
        }
        XCTAssertEqual(kinds, ["run", "card", "run"], "its pending card stands for the call and ends the run before it")
    }

    /// A call waiting on its card has not run, on a computer as in a sandbox, paused or not: the card alone stands for
    /// it (tool calls, decision 9), so no line of the call is drawn and the run before the card does not count it. The
    /// timeline keeps the call, at work, for what reads the run.
    func testACallWaitingOnItsCardIsDrawnAsItsCardAlone() throws {
        let built = try items(read(1, "r1") + read(3, "r2") + [call(5, "t3", at: 5), card("t3", seq: 6, at: 6)])
        XCTAssertEqual(calls(built).last?.status, .running, "the timeline keeps the call, at work")
        let drawn = folded(built).map { row -> String in
            switch row {
            case .run(let run): "run: \(run.words)"
            case .item(let item, _): if case .approval = item.content { "card" } else { "line" }
            case .window: "window"
            }
        }
        XCTAssertEqual(drawn, ["run: Read 2 files", "card"], "no line of the call, and its run says nothing of it")
    }

    // MARK: Verdict

    private func outcome(_ decision: String, by: String = "phone", indeterminate: Bool = false) throws -> AnswerOutcome {
        var json: [String: Any] = [
            "request_id": "r", "session_id": "s", "decision": try XCTUnwrap(JSONSerialization.jsonObject(with: Data(decision.utf8))),
            "resolved_by": by, "applied_via": "hook_return", "resolved_at": "2027-01-15T08:00:00.000Z",
        ]
        if indeterminate { json["indeterminate"] = true }
        return try JSONDecoder().decode(AnswerOutcome.self, from: JSONSerialization.data(withJSONObject: json))
    }

    private func resolution(_ json: String) throws -> CodexResolution {
        try JSONDecoder().decode(CodexResolution.self, from: Data(json.utf8))
    }

    func testClaudesVerdictIsOnlyARecordedPhoneDecision() throws {
        let allow = #"{"type":"allow"}"#
        XCTAssertEqual(ToolApproval.verdict(outcome: try outcome(allow), resolution: nil), .allowed)
        XCTAssertEqual(ToolApproval.verdict(outcome: try outcome(#"{"type":"option_id","option_id":"acceptForSession"}"#), resolution: nil), .allowed)
        XCTAssertEqual(ToolApproval.verdict(outcome: try outcome(#"{"type":"deny"}"#), resolution: nil), .denied)
        XCTAssertEqual(ToolApproval.verdict(outcome: try outcome(#"{"type":"decline"}"#), resolution: nil), .denied)

        XCTAssertNil(ToolApproval.verdict(outcome: try outcome(allow, indeterminate: true), resolution: nil), "not confirmed to have landed")
        XCTAssertNil(ToolApproval.verdict(outcome: try outcome(allow, by: "timeout"), resolution: nil), "nobody answered")
        XCTAssertNil(ToolApproval.verdict(outcome: try outcome(allow, by: "somebody-new"), resolution: nil))
        XCTAssertNil(ToolApproval.verdict(outcome: try outcome(#"{"type":"deny"}"#, by: "timeout"), resolution: nil))
        XCTAssertNil(ToolApproval.verdict(outcome: try outcome(#"{"type":"deny"}"#, indeterminate: true), resolution: nil))
        XCTAssertNil(ToolApproval.verdict(outcome: try outcome(#"{"type":"text","text":"use the other file"}"#), resolution: nil))
        XCTAssertNil(ToolApproval.verdict(outcome: try outcome(#"{"type":"from-the-future"}"#), resolution: nil))
        XCTAssertNil(ToolApproval.verdict(outcome: try outcome(#"{"type":"option","index":2}"#), resolution: nil))
        XCTAssertNil(ToolApproval.verdict(outcome: nil, resolution: nil))
    }

    func testCodexsVerdictIsOnlyARecordedPhoneDecision() throws {
        func answered(_ option: String, by: String = "phone") throws -> CodexResolution {
            try resolution(#"{"status":"answered","by":"\#(by)","decision":{"type":"option_id","option_id":"\#(option)"}}"#)
        }
        for accept in ["accept", "acceptForSession", "acceptWithExecpolicyAmendment"] {
            XCTAssertEqual(ToolApproval.verdict(outcome: nil, resolution: try answered(accept)), .allowed, accept)
        }
        for refuse in ["cancel", "decline"] {
            XCTAssertEqual(ToolApproval.verdict(outcome: nil, resolution: try answered(refuse)), .denied, refuse)
        }
        XCTAssertNil(ToolApproval.verdict(outcome: nil, resolution: try answered("accept", by: "local")))
        XCTAssertNil(ToolApproval.verdict(outcome: nil, resolution: try answered("something-new")))
        XCTAssertNil(ToolApproval.verdict(outcome: nil, resolution: try resolution(#"{"status":"answered","by":"phone"}"#)), "no decision recorded")
        XCTAssertNil(ToolApproval.verdict(outcome: nil, resolution: try resolution(#"{"status":"timeout"}"#)))
        XCTAssertNil(ToolApproval.verdict(outcome: nil, resolution: try resolution(#"{"status":"cleared","cause":"turn_aborted"}"#)))
        XCTAssertNil(ToolApproval.verdict(outcome: nil, resolution: try resolution(#"{"status":"from-the-future"}"#)))
    }

    func testTheRecordedAnswersThatCodeConnectCouldNotConfirmAreBoundariesWithNoWord() throws {
        let wire = try XCTUnwrap(json("fixtures/claude/approvals-before-34-wire.json") as? [String: [String: Any]])
        func event(_ key: String) -> [String: Any] { wire[key] ?? [:] }
        // The held request of toolu_allowed, answered "allow" from the phone with `indeterminate`, its call beside it.
        var request = event("held_request")
        request["seq"] = 2
        var resolved = event("answered_allow")
        resolved["seq"] = 3
        let call = row(
            1, "tool_call", "hook", ["tool_use_id": "toolu_allowed", "tool_name": "Bash", "tool_input": ["command": "make zz-target"]],
            at: 0, session: "01K1B3XQ8ZC0DE5FGH7JKMNPQR")
        let tool = try XCTUnwrap(calls(items([call, request, resolved])).first)
        XCTAssertNotNil(tool.approval)
        XCTAssertNil(tool.approval?.verdict)
        XCTAssertNotEqual(line(tool).edge, "Allowed")
    }

    // MARK: Time

    private func timed(
        start: Double?, end: Double?, asked: Double? = nil, answered: Double? = nil, durationMS: Int? = nil
    ) -> ToolItem {
        ToolItem(
            toolUseID: "t", name: "Bash", argument: "make", status: .succeeded, durationMS: durationMS, input: nil, output: "ok",
            isTruncated: false, category: .command, startedAt: start.map { t0.addingTimeInterval($0) },
            endedAt: end.map { t0.addingTimeInterval($0) },
            approval: asked.map {
                ToolApproval(verdict: .allowed, requestedAt: t0.addingTimeInterval($0), answeredAt: answered.map { t0.addingTimeInterval($0) })
            })
    }

    func testAProvenWaitInsideTheCallIsLeftOutOfItsTime() {
        XCTAssertEqual(timed(start: 0, end: 10, asked: 2, answered: 8).measuredMS, 4000)
        XCTAssertEqual(timed(start: 0, end: 10, asked: 0, answered: 10).measuredMS, 0)
    }

    func testAWaitNotInsideTheCallIsCountedAsNothing() {
        XCTAssertEqual(timed(start: 5, end: 10, asked: 2, answered: 8).measuredMS, 5000, "asked before the call began")
        XCTAssertEqual(timed(start: 0, end: 10, asked: 2, answered: 12).measuredMS, 10000, "answered after it ended")
        XCTAssertEqual(timed(start: 0, end: 10, asked: 8, answered: 2).measuredMS, 10000, "answered before it was asked")
        XCTAssertEqual(timed(start: 0, end: 10, asked: 2, answered: nil).measuredMS, 10000, "no answer time")
        XCTAssertEqual(timed(start: 0, end: 10).measuredMS, 10000, "no approval")
    }

    func testTheProvidersDurationIsUsedAsItIs() {
        XCTAssertEqual(timed(start: 0, end: 10, asked: 2, answered: 8, durationMS: 1234).measuredMS, 1234)
    }

    func testATimeThatIsNotConsistentIsNil() {
        XCTAssertNil(timed(start: 10, end: 5, asked: 6, answered: 7).measuredMS)
        XCTAssertNil(timed(start: nil, end: 5, asked: 1, answered: 2).measuredMS)
        XCTAssertNil(timed(start: 0, end: nil, asked: 1, answered: 2).measuredMS)
    }
}
