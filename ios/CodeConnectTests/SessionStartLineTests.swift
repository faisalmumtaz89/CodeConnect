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
        NoticeItem(kind: .sessionStart, symbol: "info", title: "Session started", detail: model, severity: .info)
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

    private func event(_ seq: UInt64, _ kind: String, _ source: String, _ payload: String) throws -> Event {
        try JSONDecoder().decode(Event.self, from: Data("""
            {"seq":\(seq),"session_uid":"s","session_id":"s","ts":"2026-12-18T16:30:0\(seq)Z","kind":"\(kind)",
             "source":"\(source)","payload":\(payload)}
            """.utf8))
    }

    /// The rows of `events` as the conversation draws them, its start in its words for `summary`.
    private func drawn(_ events: [Event], _ summary: SessionSummary) -> [String] {
        TimelineBuilder.build(events).map { item in
            switch item.content {
            case .userMessage(let text, _): return "you:\(text)"
            case .notice(let notice) where notice.kind == .sessionStart: return SessionWords.started(notice, summary: summary)
            default: return "other"
            }
        }
    }

    /// A session opens with its start, then the person's first message, for every agent, and its start names the model
    /// the agent started on. ccd files a hosted Claude start's message before Claude's start, which names its model; a
    /// Codex start after Codex's settings, which name its model, and before the message.
    func testAStartOpensTheConversationAndNamesItsModelForEveryAgent() throws {
        let claude = [
            try event(1, "link_state", "daemon", #"{"link":"attached","reason":"agent host linked"}"#),
            try event(2, "user_message", "daemon", #"{"text":"Load-test the router"}"#),
            try event(3, "session_start", "sdk", #"{"model":"claude-opus-5-5","permissionMode":"default","source":"startup"}"#),
        ]
        XCTAssertEqual(
            drawn(claude, try summary(agent: "claude", model: "claude-opus-5-5", label: "Opus 5.5")),
            ["Session started · Claude Code · Opus 5.5", "you:Load-test the router"])
        let codex = [
            try event(
                1, "codex_settings", "codex",
                #"{"approval_policy":"on-request","collaboration_mode":"default","effort":null,"model":"gpt-6-luna","sandbox":"workspaceWrite"}"#),
            try event(2, "link_state", "daemon", #"{"link":"attached","reason":"agent host linked"}"#),
            try event(3, "session_start", "codex", #"{"cli_version":"0.170.0","cwd":"/w","thread_id":"t-1"}"#),
            try event(4, "user_message", "codex", #"{"interrupted":false,"text":"Load-test the router"}"#),
        ]
        XCTAssertEqual(
            drawn(codex, try summary(agent: "codex", model: "gpt-6-luna", label: "GPT-6-Luna")),
            ["Session started · Codex · GPT-6-Luna", "you:Load-test the router"])
    }

    /// A session's start is marked as every notice is, with the info mark, on the Mac and the iPhone alike (board 51),
    /// never with its agent's mark.
    func testAStartIsMarkedAsEveryNotice() throws {
        let rows = TimelineBuilder.build([
            try event(1, "user_message", "daemon", #"{"text":"Load-test the router"}"#),
            try event(2, "session_start", "sdk", #"{"model":"claude-opus-5-5","permissionMode":"default","source":"startup"}"#),
        ])
        let starts = rows.compactMap { row -> NoticeItem? in
            guard case .notice(let notice) = row.content, notice.kind == .sessionStart else { return nil }
            return notice
        }
        XCTAssertEqual(starts.map(\.symbol), ["info"])
    }
}
