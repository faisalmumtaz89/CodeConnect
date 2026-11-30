import XCTest

@testable import CodeConnectKit

/// A session's start on one line, as the composer names its agent and model (51): "Session started · Claude Code ·
/// Opus 5.5", for both apps (`SessionWords.started`).
final class SessionStartLineTests: XCTestCase {

    private func summary(agent: String, model: String, label: String?) throws -> SessionSummary {
        let json = """
            {"session_uid":"s","session_id":"s","cwd":"/w","lifecycle":"live","link":"attached","last_seq":1,\
            "created_at":"2026-11-30T00:00:00.000Z","updated_at":"2026-11-30T00:00:00.000Z","agent":"\(agent)",\
            "model":{"seq":1,"value":"\(model)"}\(label.map { #","model_label":"\#($0)""# } ?? "")}
            """
        return try JSONDecoder().decode(SessionSummary.self, from: Data(json.utf8))
    }

    private func start(_ model: String?) -> NoticeItem {
        NoticeItem(kind: .sessionStart, symbol: "play-circle", title: "Session started", detail: model, severity: .info)
    }

    func testAStartNamesItsAgentAndModelAsTheComposerDoes() throws {
        let claude = try summary(agent: "claude", model: "claude-opus-5-5", label: "Opus 5.5")
        XCTAssertEqual(SessionWords.started(start("claude-opus-5-5"), summary: claude), "Session started · Claude Code · Opus 5.5")
    }

    func testAModelTheSessionNoLongerRunsReadsAsReported() throws {
        let changed = try summary(agent: "claude", model: "claude-sonnet-5-5", label: "Sonnet 5.5")
        XCTAssertEqual(
            SessionWords.started(start("claude-opus-5-5"), summary: changed), "Session started · Claude Code · claude-opus-5-5")
    }

    func testACodexStartAndAStartWithNoModel() throws {
        let codex = try summary(agent: "codex", model: "gpt-6.2-astra", label: "GPT-6.2-Astra")
        XCTAssertEqual(SessionWords.started(start("gpt-6.2-astra"), summary: codex), "Session started · Codex · GPT-6.2-Astra")
        XCTAssertEqual(SessionWords.started(start(nil), summary: codex), "Session started · Codex")
    }
}
