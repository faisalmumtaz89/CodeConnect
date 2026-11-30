import XCTest

@testable import CodeConnectKit

/// **A stopped turn ends in one "Interrupted" row, for every agent, and never "Turn complete"**: from each agent's own
/// end of the turn (Codex `status: "interrupted"`, an ACP agent's `stop_reason: "cancelled"`, Claude's
/// `terminal_reason` `aborted_*`), not doubled by the row Claude's own interrupt marker draws.
@MainActor
final class TurnInterruptedTests: XCTestCase {

    private func event(_ seq: UInt64, _ kind: String, _ source: String, _ payload: [String: JSONValue]) throws -> Event {
        let json = """
            {"seq":\(seq),"session_id":"cc-1","ts":"2026-11-30T20:00:0\(seq).000Z",
             "kind":"\(kind)","source":"\(source)","payload":\(JSONValue.object(payload).canonicalJSONString)}
            """
        return try JSONDecoder().decode(Event.self, from: Data(json.utf8))
    }

    /// The turn-end rows both apps draw (`TimelineBuilder.drawn`, which hides "Turn complete" after an agent message
    /// or an "Interrupted" row).
    private func turnEnds(_ events: [Event]) -> [NoticeKind] {
        TimelineBuilder.drawn(TimelineBuilder.build(events)).compactMap { item in
            guard case .notice(let notice) = item.content,
                notice.kind == .turnComplete || notice.kind == .turnInterrupted
            else { return nil }
            return notice.kind
        }
    }

    /// The daemon's own events for a Codex turn a Stop ended (`declined-command-wire.json`: its turn ended
    /// `interrupted`).
    func testAStoppedCodexTurnEndsInOneInterruptedRow() throws {
        let file = try XCTUnwrap(WireRecording.json("declined-command-wire") as? [String: Any])
        let frames = try XCTUnwrap(file["frames"] as? [[String: Any]])
        let events = try WireRecording.decode(frames.compactMap { $0["event"] as? [String: Any] })
        XCTAssertEqual(turnEnds(events), [.turnInterrupted])
    }

    func testAStoppedAntigravityTurnEndsInOneInterruptedRow() throws {
        let events = [
            try event(1, "agent_message", "acp", ["text": .string("Reading the files")]),
            try event(2, "turn_complete", "acp", ["stop_reason": .string("cancelled")]),
        ]
        XCTAssertEqual(turnEnds(events), [.turnInterrupted])
        let row = TimelineBuilder.drawn(TimelineBuilder.build(events)).last?.content
        XCTAssertEqual(row, .notice(NoticeItem(kind: .turnInterrupted, symbol: "stop-circle", title: "Stopped", detail: nil, severity: .info)))
    }

    func testAnAntigravityTurnThatEndedOnItsOwnIsComplete() throws {
        let events = [
            try event(1, "agent_message", "acp", ["text": .string("Done")]),
            try event(2, "turn_complete", "acp", ["stop_reason": .string("end_turn")]),
        ]
        XCTAssertEqual(turnEnds(events), [], "after an agent message \"Turn complete\" is hidden, as today")
    }

    /// Claude's interrupt draws its own row from its marker; the aborted turn end after it adds none.
    func testAClaudeTurnAbortedAfterItsMarkerDrawsOneInterruptedRow() throws {
        let events = [
            try event(1, "user_message", "transcript", [
                "type": .string("user"),
                "message": .object([
                    "role": .string("user"),
                    "content": .array([.object(["type": .string("text"), "text": .string("[Request interrupted by user]")])]),
                ]),
            ]),
            try event(2, "turn_complete", "sdk", [
                "subtype": .string("error_during_execution"), "is_error": .bool(true),
                "terminal_reason": .string("aborted_streaming"),
            ]),
        ]
        XCTAssertEqual(turnEnds(events), [.turnInterrupted])
    }

    /// With no marker (an SDK run whose stop the transcript never saw), the aborted end draws the row itself.
    func testAClaudeAbortedTurnEndWithoutAMarkerIsInterrupted() throws {
        let events = [
            try event(1, "turn_complete", "sdk", [
                "subtype": .string("error_during_execution"), "is_error": .bool(true),
                "terminal_reason": .string("aborted_tools"),
            ])
        ]
        XCTAssertEqual(turnEnds(events), [.turnInterrupted])
    }

    // MARK: The list row: stopped, until a turn ends on its own (`FleetRow.wasStopped`)

    private func shown(_ events: [Event]) -> SessionState.Shown {
        var shown = SessionState.Shown()
        shown.timeline = TimelineBuilder.build(events)
        return shown
    }

    func testAStoppedTurnMarksItsRunStoppedUntilATurnEndsOnItsOwn() throws {
        let stopped = [
            try event(1, "agent_message", "acp", ["text": .string("Reading the files")]),
            try event(2, "turn_complete", "acp", ["stop_reason": .string("cancelled")]),
        ]
        XCTAssertTrue(FleetStatusRule.wasStopped(shown(stopped)))
        let carriedOn = stopped + [
            try event(3, "user_message", "acp", ["text": .string("carry on")]),
            try event(4, "agent_message", "acp", ["text": .string("Done")]),
            try event(5, "turn_complete", "acp", ["stop_reason": .string("end_turn")]),
        ]
        XCTAssertFalse(FleetStatusRule.wasStopped(shown(carriedOn)))
    }

    func testARunWhoseTurnEndedOnItsOwnIsNotStopped() throws {
        let done = [
            try event(1, "agent_message", "acp", ["text": .string("Done")]),
            try event(2, "turn_complete", "acp", ["stop_reason": .string("end_turn")]),
        ]
        XCTAssertFalse(FleetStatusRule.wasStopped(shown(done)))
        XCTAssertFalse(FleetStatusRule.wasStopped(nil))
    }
}
