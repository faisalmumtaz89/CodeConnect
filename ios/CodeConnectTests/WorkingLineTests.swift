import XCTest

@testable import CodeConnectKit

/// The "Working… 0:45" line at a running conversation's foot (`WorkingLine`, `SessionWords.working`), for every agent.
@MainActor
final class WorkingLineTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func summary(
        agent: String = "claude", lifecycle: String = "live", link: String = "attached", blockedOn: [String] = []
    ) throws -> SessionSummary {
        let blocked = blockedOn.map { "\"\($0)\"" }.joined(separator: ",")
        let json = """
            {"session_uid":"s","session_id":"s","cwd":"/w","lifecycle":"\(lifecycle)","link":"\(link)","last_seq":3,\
            "created_at":"2027-01-15T08:00:00.000Z","updated_at":"2027-01-15T08:00:00.000Z","agent":"\(agent)",\
            "blocked_on":[\(blocked)]}
            """
        return try JSONDecoder().decode(SessionSummary.self, from: Data(json.utf8))
    }

    private func shown(_ contents: [TimelineItem.Content]) -> SessionState.Shown {
        var shown = SessionState.Shown.empty
        shown.timeline = contents.enumerated().map { index, content in
            TimelineItem(id: "i\(index)", seq: UInt64(index + 1), date: t0.addingTimeInterval(Double(index)), content: content)
        }
        return shown
    }

    private let asked = TimelineItem.Content.userMessage("look into the build")
    private let reading = TimelineItem.Content.tool(
        ToolItem(toolUseID: "t1", name: "Read", argument: "a.swift", status: .running, durationMS: nil, input: nil,
            output: nil, isTruncated: false))
    private func notice(_ kind: NoticeKind) -> TimelineItem.Content {
        .notice(NoticeItem(kind: kind, symbol: "check", title: "Turn complete", detail: nil, severity: .info))
    }

    func testARunningTurnCountsFromThePersonsMessageForEveryAgent() throws {
        for agent in ["claude", "codex", "antigravity"] {
            let line = WorkingLine.of(summary: try summary(agent: agent), shown: shown([asked, reading]), stopping: false)
            XCTAssertEqual(line, WorkingLine(since: t0), agent)
            XCTAssertEqual(SessionWords.working(since: line?.since, now: t0.addingTimeInterval(45)), "Working… 0:45", agent)
        }
    }

    func testNoLineOnceTheTurnEndsWhileACardWaitsOrWhileStopping() throws {
        XCTAssertNil(WorkingLine.of(summary: try summary(), shown: shown([asked, reading, notice(.turnComplete)]), stopping: false))
        XCTAssertNil(WorkingLine.of(summary: try summary(blockedOn: ["a1"]), shown: shown([asked, reading]), stopping: false))
        XCTAssertNil(WorkingLine.of(summary: try summary(), shown: shown([asked, reading]), stopping: true))
        XCTAssertNil(WorkingLine.of(summary: try summary(lifecycle: "exited"), shown: shown([asked, reading]), stopping: false))
    }

    func testNoClockWithTheLinkDownOrNoMessageStartingTheTurn() throws {
        XCTAssertEqual(
            WorkingLine.of(summary: try summary(link: "detached"), shown: shown([asked, reading]), stopping: false),
            WorkingLine(since: nil))
        // A turn no message of the person's started (another session's mail, a scheduled prompt): its last message
        // belongs to an earlier turn.
        XCTAssertEqual(
            WorkingLine.of(summary: try summary(), shown: shown([asked, notice(.turnComplete), reading]), stopping: false),
            WorkingLine(since: nil))
        XCTAssertEqual(SessionWords.working(since: nil, now: t0), "Working…")
    }

    /// Several turns: the clock is the running turn's, from its first message; a message sent while it works joins it,
    /// and a command typed does not start it.
    func testTheClockIsTheRunningTurnsFromItsFirstMessage() throws {
        let command = TimelineItem.Content.userMessage("/compact", isCommand: true)
        let followUp = TimelineItem.Content.userMessage("also the docs")
        for (contents, start, why) in [
            ([asked, reading, notice(.turnComplete), command, asked, reading], 4.0, "after a finished turn"),
            ([asked, notice(.turnInterrupted), asked, reading], 2.0, "after an interrupted turn"),
            ([asked, notice(.sessionEnded), asked, reading], 2.0, "after the session ended"),
            ([asked, reading, followUp, reading], 0.0, "a message sent while it works"),
        ] as [([TimelineItem.Content], Double, String)] {
            XCTAssertEqual(
                WorkingLine.of(summary: try summary(), shown: shown(contents), stopping: false),
                WorkingLine(since: t0.addingTimeInterval(start)), why)
        }
    }

    func testAStartingRunCountsFromItsStart() throws {
        let line = WorkingLine.of(summary: try summary(lifecycle: "starting"), shown: nil, stopping: false)
        XCTAssertEqual(line?.since, ISO8601.parse("2027-01-15T08:00:00.000Z"))
    }

    func testTheClocksWords() {
        XCTAssertEqual(SessionWords.working(since: t0, now: t0), "Working… 0:00")
        XCTAssertEqual(SessionWords.working(since: t0, now: t0.addingTimeInterval(723)), "Working… 12:03")
        XCTAssertEqual(SessionWords.working(since: t0, now: t0.addingTimeInterval(3723)), "Working… 1:02:03")
        XCTAssertEqual(SessionWords.working(since: t0, now: t0.addingTimeInterval(-5)), "Working… 0:00", "never negative")
    }
}
