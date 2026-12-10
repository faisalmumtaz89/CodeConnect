import XCTest

@testable import CodeConnect
@testable import CodeConnectKit

/// **A Codex run that plans while its mode row reads Full Access carries a "Plan" mark** (decision 12-10): Plan keeps
/// the sandbox the run was entered with, so the mode fact reads the mode it came from, and the run's settings report
/// (`codex_settings`) is where Codex says it plans. One rule, `HostedSettings.planMark`, for the iPhone and the Mac.
@MainActor
final class PlanMarkTests: XCTestCase {

    private func summary(_ key: String, in name: String, mode: String? = nil) throws -> SessionSummary {
        let url = try XCTUnwrap(Bundle(for: type(of: self)).url(forResource: name, withExtension: "json"))
        var wire = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        var session = try XCTUnwrap(wire[key] as? [String: Any])
        if let mode {
            var fact = try XCTUnwrap(session["permission_mode"] as? [String: Any])
            fact["value"] = mode
            session["permission_mode"] = fact
        }
        wire[key] = session
        return try JSONDecoder().decode(SessionSummary.self, from: JSONSerialization.data(withJSONObject: session))
    }

    private func live(_ summary: SessionSummary, collaboration: String?) throws -> HostedSettings {
        guard case .hostedLive(let settings) = RunSettings.of(summary: summary, collaboration: collaboration) else {
            throw XCTSkip("not a live hosted run")
        }
        return settings
    }

    func testARunInFullAccessOrAnyOtherModeThatPlansIsMarked() throws {
        for mode in ["full-access", "auto", "read-only"] {
            let run = try summary("session_codex_live", in: "codex-settings-wire", mode: mode)
            XCTAssertEqual(try live(run, collaboration: "plan").selectedMode?.value, mode)
            XCTAssertTrue(try live(run, collaboration: "plan").planMark, mode)
            XCTAssertFalse(try live(run, collaboration: "default").planMark, mode)
            XCTAssertFalse(try live(run, collaboration: nil).planMark, "no report yet: \(mode)")
        }
    }

    func testAModeRowThatReadsPlanNeedsNoMarkAndAnotherAgentNever() throws {
        let plan = try summary("session_codex_live", in: "codex-settings-wire", mode: "plan")
        XCTAssertEqual(try live(plan, collaboration: "plan").selectedMode?.value, "plan")
        XCTAssertFalse(try live(plan, collaboration: "plan").planMark)
        let claude = try summary("session_hosted_live", in: "minor-39-wire")
        XCTAssertFalse(try live(claude, collaboration: "plan").planMark, "Claude Code has no such report")
    }

    /// A real Codex run on ccvm (`codex-plan-after-full-access-wire.json`: its fleet summary after Plan was chosen over
    /// Full Access, and the three settings reports the daemon filed): the mode row reads Full Access and the reports
    /// say it plans. The mark is on after the third report and not after the second.
    func testARealRunPlanningInFullAccessIsMarkedAndNotBeforePlan() throws {
        let url = try XCTUnwrap(
            Bundle(for: type(of: self)).url(forResource: "codex-plan-after-full-access-wire", withExtension: "json"))
        let wire = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let summary = try JSONDecoder().decode(
            SessionSummary.self,
            from: JSONSerialization.data(withJSONObject: try XCTUnwrap(wire["session_codex_full_access_then_plan"])))
        let events = try JSONDecoder().decode(
            [Event].self, from: JSONSerialization.data(withJSONObject: try XCTUnwrap(wire["codex_settings_events"])))
        XCTAssertEqual(events.map(\.seq), [1, 8, 9])
        let state = SessionState(sessionKey: summary.sessionKey, recordsReviewMarks: false)
        for (held, plans) in [(2, false), (3, true)] {
            for event in events.prefix(held) { state.ingest(event) }
            state.rebuildNow()
            let settings = try live(summary, collaboration: state.shown.codexCollaboration)
            XCTAssertEqual(settings.selectedMode?.value, "full-access")
            XCTAssertEqual(settings.selectedMode?.label, "Full Access")
            XCTAssertEqual(settings.planMark, plans, "after \(held) reports")
        }
    }

    private func settings(_ seq: UInt64, _ collaboration: String) throws -> Event {
        try JSONDecoder().decode(
            Event.self,
            from: Data(
                """
                {"seq":\(seq),"session_uid":"01K1B3XQ8ZC0DE5FGH7JKMNPQR","session_id":"thr-1",
                 "ts":"2026-12-10T10:00:\(String(format: "%02d", seq))Z","kind":"codex_settings",
                 "payload":{"model":"gpt-6-astra","effort":"high","approval_policy":"never",
                            "sandbox":"dangerFullAccess","collaboration_mode":"\(collaboration)"},
                 "source":"codex"}
                """.utf8))
    }

    /// The run's collaboration mode is the newest settings report's, kept as the permission mode is: a live report
    /// sets it, a later one replaces it, and none leaves it unsaid.
    func testTheCollaborationModeIsTheNewestSettingsReports() throws {
        let state = SessionState(sessionKey: "01K1B3XQ8ZC0DE5FGH7JKMNPQR", recordsReviewMarks: false)
        state.rebuildNow()
        XCTAssertNil(state.shown.codexCollaboration)
        state.ingest(try settings(1, "default"))
        state.rebuildNow()
        XCTAssertEqual(state.shown.codexCollaboration, "default")
        state.ingest(try settings(2, "plan"))
        state.rebuildNow()
        XCTAssertEqual(state.shown.codexCollaboration, "plan")
        state.ingest(try settings(3, "default"))
        state.rebuildNow()
        XCTAssertEqual(state.shown.codexCollaboration, "default", "Plan ended")
    }
}
