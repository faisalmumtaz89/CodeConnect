import XCTest

@testable import CodeConnectKit

/// Decisions 214/215: the "work without asking" ask, per agent, as both apps show it (W0-6): the title, a line for each
/// thing the mode does, the note, the two answers, and the one sentence the iPhone draws from them.
final class ModeConfirmationTests: XCTestCase {

    func testClaudeBypassPermissionsWords() {
        let w = ModeConfirmation.words(for: .claude)
        XCTAssertEqual(w.title, "Let Claude work without asking?")
        XCTAssertEqual(w.items.map(\.words), ["May run commands or edit files without asking"])
        XCTAssertEqual(w.note, "In this session, until you change the mode back.")
        XCTAssertEqual(w.confirm, "Switch Mode")
        XCTAssertEqual(w.cancel, "Keep Asking")
        XCTAssertEqual(
            w.message,
            "May run commands or edit files without asking. In this session, until you change the mode back.")
    }

    // An ACP agent's own mode is not Claude's: the button names the switch, not Claude's mode.
    func testAcpAgentWords() {
        let w = ModeConfirmation.words(for: .hermes)
        XCTAssertEqual(w.title, "Let Hermes work without asking?")
        XCTAssertEqual(w.items.map(\.words), ["May run commands or edit files without asking"])
        XCTAssertEqual(w.note, "In this session, until you change the mode back.")
        XCTAssertEqual(w.confirm, "Switch Mode")
        XCTAssertEqual(w.cancel, "Keep Asking")
    }

    // Antigravity's Auto is not "without asking": it approves what its review clears and asks about the rest, and the
    // words say so.
    func testAntigravityAutoWords() {
        let w = ModeConfirmation.words(for: .antigravity)
        XCTAssertEqual(w.title, "Let Antigravity decide what to ask?")
        XCTAssertEqual(
            w.items.map(\.words),
            ["Carries out safe commands and edits files without asking", "Still asks before risky or irreversible actions"])
        XCTAssertEqual(w.note, "In this session, until you change the mode back.")
        XCTAssertEqual(w.confirm, "Switch Mode")
        XCTAssertEqual(w.cancel, "Keep Asking")
    }

    // A mode the agent is launched in (`MenuMode.launch`) cannot be changed back: its confirmation never says it can, for
    // any agent, and says what is true instead. A mode that can be switched back keeps the common sentence.
    func testALaunchModeIsNeverConfirmedWithTheSentenceThatSaysItCanBeChangedBack() {
        let launch = MenuMode(value: "full-access", label: "Full Access", confirm: true, launch: true)
        let switchable = MenuMode(value: "bypassPermissions", label: "Bypass permissions", confirm: true)
        for agent in [AgentKind.opencode, .omp, .grok, .claude, .codex, .antigravity, .hermes] {
            let w = ModeConfirmation.words(for: agent, mode: launch)
            XCTAssertEqual(w.note, "For this whole session. To be asked again, start another.", "\(agent)")
            XCTAssertFalse(w.message.contains("change the mode back"), "\(agent): \(w.message)")
            XCTAssertTrue(
                ModeConfirmation.words(for: agent, mode: switchable).note.contains("change the mode back"), "\(agent)")
        }
        for agent in [AgentKind.opencode, .omp, .grok] {
            let w = ModeConfirmation.words(for: agent, mode: launch)
            XCTAssertEqual(w.title, "Let \(agent.displayName) work without asking?")
            XCTAssertEqual(w.items.map(\.words), ["May run commands or edit files without asking"])
            XCTAssertEqual(w.confirm, "Switch Mode")
            XCTAssertEqual(w.cancel, "Keep Asking")
        }
    }

    // The mark rides the wire as `launch`, absent reading false.
    func testTheLaunchMarkIsRead() throws {
        let marked = try JSONDecoder().decode(
            MenuMode.self, from: Data(#"{"value":"yolo","label":"Yolo","confirm":true,"launch":true}"#.utf8))
        XCTAssertTrue(marked.launch)
        let plain = try JSONDecoder().decode(MenuMode.self, from: Data(#"{"value":"plan","label":"Plan"}"#.utf8))
        XCTAssertFalse(plain.launch)
    }

    func testCodexFullAccessWords() {
        let w = ModeConfirmation.words(for: .codex)
        XCTAssertEqual(w.title, "Give Codex full access?")
        XCTAssertEqual(
            w.items.map(\.words),
            ["Runs commands and edits files without asking", "Works outside this project’s folder", "Uses the network"])
        XCTAssertEqual(w.note, "In this session, until you change the mode back.")
        XCTAssertEqual(w.confirm, "Give Full Access")
        XCTAssertEqual(w.cancel, "Keep Asking")
    }

    // Only what is true (97, decision 221): no safety claim, bounded to this run and until the mode is changed back.
    func testTheWordsClaimNoSafetyAndAreBoundedToThisRun() {
        for agent in [AgentKind.claude, .codex] {
            let w = ModeConfirmation.words(for: agent)
            XCTAssertFalse(w.message.lowercased().contains("safe"), w.message)
            XCTAssertTrue(w.note.hasPrefix("In this session"), w.note)
            XCTAssertTrue(w.note.contains("until you change the mode back"), w.note)
        }
    }
}
