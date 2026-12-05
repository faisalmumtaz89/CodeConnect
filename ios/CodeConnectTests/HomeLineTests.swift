import XCTest

@testable import CodeConnectKit

/// The home row's second line says, by state, what a session asks (amber), what failed (red), the tool a running one
/// is using or else its state (grey), and nothing for a finished one, whose line is its project and computer.
final class HomeLineTests: XCTestCase {
    private func row(_ status: FleetStatus, subtitle: String = "", activity: FleetActivity? = nil) -> FleetRow {
        let json = """
            {"session_uid":"s","session_id":"s","cwd":"/web","lifecycle":"running","link":"attached",\
            "last_seq":3,"created_at":"2026-07-31T09:14:00.000Z","updated_at":"2026-07-31T09:14:00.000Z"}
            """
        // swiftlint:disable:next force_try
        let summary = try! JSONDecoder().decode(SessionSummary.self, from: Data(json.utf8))
        return FleetRow(
            summary: summary, status: status, subtitle: subtitle, activity: activity,
            label: RunLabel(project: "web", qualifier: nil), capability: .control, blockedCount: 0,
            lastActivityAt: nil, cachedAt: nil, machineID: "m1", machineName: "Studio")
    }

    private func card(_ tool: String, _ input: JSONValue) -> ApprovalCard {
        let display = "\(tool)\n\(input.canonicalJSONString)"
        let draft = ApprovalCard(
            requestID: "r", payloadHash: "", toolName: tool, toolInput: input, displayText: display,
            permissionSuggestions: nil, permissionMode: nil, risk: nil)
        return ApprovalCard(
            requestID: "r", payloadHash: draft.sha256OfDisplayText, toolName: tool, toolInput: input,
            displayText: display, permissionSuggestions: nil, permissionMode: nil, risk: nil)
    }

    private func line(_ row: FleetRow, ask: ApprovalCard? = nil) -> String? { HomeLine.line(row, ask: ask)?.text }

    func testACommandApprovalSaysWhatItAsksToRun() {
        let ask = card("Bash", .object(["command": .string("git push --force origin main\necho done")]))
        XCTAssertEqual(line(row(.blocked), ask: ask), "Asks to run git push --force origin main")
        XCTAssertEqual(HomeLine.line(row(.blocked), ask: ask)?.tone, .asks)
    }

    func testAnyOtherToolSaysItsNameAndWhatItIsOn() {
        let ask = card("Write", .object(["file_path": .string("/Users/dev/app/Feature.swift"), "content": .string("x")]))
        XCTAssertEqual(line(row(.blocked), ask: ask), "Asks to use Write · /Users/dev/app/Feature.swift")
    }

    func testOnlyAWholeCommandOrSinglePathCanBeAnsweredOnTheRow() {
        for (tool, input, whole) in [
            ("Bash", ["command": "pwd"], true), ("Read", ["file_path": "README.md"], true),
            ("Bash", ["command": "pwd\nls"], false), ("Write", ["file_path": "a", "content": "b"], false),
            ("Read", ["file_path": "a", "offset": "2"], false), ("WebFetch", ["url": "https://example.org"], false),
            ("file change", ["path": "a"], false),
        ] {
            let ask = card(tool, .object(input.mapValues(JSONValue.string)))
            XCTAssertEqual(HomeLine.showsWholeAsk(ask, line: line(row(.blocked), ask: ask)), whole, tool)
            XCTAssertFalse(HomeLine.showsWholeAsk(ask, line: HomeLine.limitReached))
        }
    }

    func testAQuestionSaysItsOwnWords() {
        let ask = card(
            "AskUserQuestion",
            .object([
                "questions": .array([
                    .object([
                        "question": .string("Which checkpoint should I pin?"), "header": .string("Pin"),
                        "multiSelect": .bool(false),
                        "options": .array([.object(["label": .string("qwen-7b")]), .object(["label": .string("none")])]),
                    ])
                ])
            ]))
        XCTAssertEqual(line(row(.blocked), ask: ask), "Which checkpoint should I pin?")
    }

    /// `blocked_on` arrives before its card: the line says the session waits, never a guess at what for.
    func testAWaitWhoseCardHasNotArrivedSaysItWaits() {
        XCTAssertEqual(line(row(.blocked)), FleetStatus.blocked.label)
    }

    func testAFailureSaysItsFirstLineInRed() {
        let failed = row(.failed, subtitle: "xcodebuild failed · 2 errors\nerror: no such module")
        XCTAssertEqual(line(failed), "xcodebuild failed · 2 errors")
        XCTAssertEqual(HomeLine.line(failed, ask: nil)?.tone, .failed)
        XCTAssertEqual(line(row(.failed)), FleetStatus.failed.label)
    }

    func testASessionWithNoFirstMessageWaitsForIt() {
        XCTAssertEqual(line(row(.idle)), HomeLine.firstMessage)
    }

    func testARunningSessionSaysWhatItIsDoing() {
        // Its last line may be the person's own words: with no tool under way it says its state.
        XCTAssertEqual(line(row(.running, subtitle: "you: and update the changelog")), FleetStatus.running.label)
        XCTAssertEqual(line(row(.running, activity: FleetActivity(tool: "Bash", argument: "swift test"))), "swift test")
        XCTAssertEqual(
            line(row(.running, activity: FleetActivity(tool: "Read", argument: "README.md"))), "Read README.md")
        XCTAssertEqual(line(row(.running)), FleetStatus.running.label)
        XCTAssertEqual(HomeLine.line(row(.running), ask: nil)?.tone, .quiet)
    }

    func testAFinishedSessionHasNoStateLine() {
        for status in [FleetStatus.done, .doneUnreviewed, .ended] { XCTAssertNil(line(row(status)), "\(status)") }
    }
}
