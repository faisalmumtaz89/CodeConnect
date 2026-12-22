import XCTest

@testable import CodeConnectKit

/// **A run whose agent's process is gone reads as the quiet session it is**: its last turn's result, no row for its
/// process's end, and its place and age in the list unmoved. Only an end that failed draws a row and reads Failed.
@MainActor
final class QuietSessionTests: XCTestCase {
    private func event(_ seq: UInt64, _ kind: String, _ payload: String, source: String = "daemon") throws -> Event {
        try JSONDecoder().decode(
            Event.self,
            from: Data(
                """
                {"seq":\(seq),"session_uid":"u-1","session_id":"u-1","ts":"2026-12-20T10:0\(seq):00.000Z",
                 "kind":"\(kind)","source":"\(source)","payload":\(payload)}
                """.utf8))
    }

    private func summary(lifecycle: String = "exited", relaunchable: Bool = true) throws -> SessionSummary {
        try JSONDecoder().decode(
            SessionSummary.self,
            from: Data(
                """
                {"session_uid":"u-1","session_id":"u-1","cwd":"/work/app","lifecycle":"\(lifecycle)","link":"detached",
                 "last_seq":9,"created_at":"2026-12-20T10:00:00.000Z","updated_at":"2026-12-20T10:00:00.000Z",
                 "relaunchable":\(relaunchable)}
                """.utf8))
    }

    private func state(_ events: [Event]) async -> SessionState {
        let state = SessionState(sessionKey: "u-1")
        for event in events { state.ingest(event) }
        await state.settleForTesting()
        return state
    }

    private func turn() throws -> [Event] {
        [
            try event(1, "user_message", #"{"text":"fix the login"}"#),
            try event(2, "turn_complete", "{}", source: "hook"),
        ]
    }

    /// Every end that says nothing went wrong: the daemon's idle stop, an older person's End, the agent's own exit.
    private let quietEnds = [
        #"{"exit_code":null,"reason":"Stopped: its process ended"}"#,
        #"{"exit_code":null,"reason":"Stopped","ended_by":"person"}"#,
        #"{"exit_code":0,"reason":"exited"}"#,
    ]

    private func titles(_ state: SessionState) -> [String] {
        state.timeline.compactMap { if case .notice(let notice) = $0.content { notice.title } else { nil } }
    }

    func testAQuietEndDrawsNoRowAndMovesNothing() async throws {
        let before = await state(try turn())
        for end in quietEnds {
            let after = await state(try turn() + [try event(3, "session_end", end)])
            XCTAssertEqual(after.timeline.map(\.content), before.timeline.map(\.content), end)
            XCTAssertEqual(after.shown.lastActivityAt, before.shown.lastActivityAt, end)
            for (reviewed, status) in [(UInt64(0), FleetStatus.doneUnreviewed), (9, .done)] {
                XCTAssertEqual(
                    FleetStatusRule.status(summary: try summary(), shown: after.shown, reviewedSeq: reviewed), status, end)
            }
        }
    }

    /// The relaunch the next message makes is no row either, nor is the link's letting go and coming back.
    func testTheRelaunchAfterAQuietEndDrawsOnlyTheMessage() async throws {
        let after = await state(
            try turn() + [
                try event(3, "session_end", quietEnds[0]),
                try event(4, "link_state", #"{"link":"detached","reason":"agent host gone"}"#),
                try event(5, "user_message", #"{"text":"and the logout"}"#),
                try event(6, "session_start", #"{"source":"resume"}"#),
                try event(7, "link_state", #"{"link":"attached","reason":"agent host linked"}"#),
            ])
        XCTAssertEqual(titles(after), ["Turn complete"])
        XCTAssertEqual(after.timeline.last?.seq, 5)
    }

    /// Never working, whatever its last row is: the process that would work is gone.
    func testARunStoppedMidTurnIsDoneNeverRunning() async throws {
        let asked = await state([try event(1, "user_message", #"{"text":"fix the login"}"#), try event(2, "session_end", quietEnds[0])])
        XCTAssertEqual(FleetStatusRule.status(summary: try summary(), shown: asked.shown, reviewedSeq: 0), .doneUnreviewed)
        XCTAssertEqual(FleetStatusRule.status(summary: try summary(), shown: nil, reviewedSeq: 0), .done, "nothing loaded")
    }

    func testAnEndThatFailedKeepsItsRowAndReadsFailedUntilTheSessionGoesOn() async throws {
        let crash = try turn() + [try event(3, "session_end", #"{"exit_code":7}"#)]
        let failed = await state(crash)
        XCTAssertEqual(titles(failed).last, "Session ended (exit 7)")
        XCTAssertEqual(FleetStatusRule.status(summary: try summary(), shown: failed.shown, reviewedSeq: 9), .failed)
        let carriedOn = await state(
            crash + [
                try event(4, "user_message", #"{"text":"again"}"#), try event(5, "turn_complete", "{}", source: "hook"),
                try event(6, "session_end", quietEnds[0]),
            ])
        XCTAssertEqual(FleetStatusRule.status(summary: try summary(), shown: carriedOn.shown, reviewedSeq: 9), .done)
    }

    /// A child's report says it was stopped or removed, in the daemon's words, and one an older daemon filed never says
    /// the person ended it.
    func testAChildsReportNeverSaysThePersonEndedIt() throws {
        for (filed, drawnAs) in [("you ended it", "stopped"), ("stopped", "stopped"), ("removed", "removed")] {
            let notice = try event(
                1, "notification",
                #"{"notification_type":"report","message":"m","from_uid":"c","outcome":"\#(filed)","at":"2026-12-20T10:00:00.000Z","text":"","commits":2,"branch":"b"}"#)
            guard case .notice(let drawn)? = TimelineBuilder.build([notice]).first?.content else { return XCTFail("no notice") }
            XCTAssertEqual(drawn.title, "From a started session · \(drawnAs)")
            let report = try XCTUnwrap(drawn.report)
            XCTAssertEqual(StartAskWords.left(report), "\(drawnAs.capitalized) · 2 commits on b")
        }
    }

    /// Its sandbox item stays: a quiet session moves as any session does.
    func testAQuietSessionStillOffersToMove() throws {
        func block(_ relaunchable: Bool) throws -> SessionSandbox? {
            SessionSandbox.of(
                try summary(relaunchable: relaunchable), home: "lumen5090", homeMinor: Wire.sandboxStartMinor, homeOffline: false,
                startedOpen: false, record: nil, paused: false, vcpuMS: 0, chosen: .e2b)
        }
        XCTAssertEqual(try block(true)?.move.title, "Move to E2B")
        XCTAssertNil(try block(false), "one that cannot go on has nothing to move")
    }
}
