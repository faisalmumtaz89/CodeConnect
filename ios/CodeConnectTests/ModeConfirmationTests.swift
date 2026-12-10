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

    // OpenCode's Full access, Oh My Pi's Yolo and Grok Build's Always approve are how the agent is launched, so they
    // hold for the whole session and no mode switch undoes them; the note says so, not "until you change the mode back".
    func testTheNoAskingModesOfOpenCodeOhMyPiAndGrokHoldForTheWholeSession() {
        for agent in [AgentKind.opencode, .omp, .grok] {
            let w = ModeConfirmation.words(for: agent)
            XCTAssertEqual(w.title, "Let \(agent.displayName) work without asking?")
            XCTAssertEqual(w.items.map(\.words), ["May run commands or edit files without asking"])
            XCTAssertEqual(w.note, "For this whole session. To be asked again, start another.")
            XCTAssertEqual(w.confirm, "Switch Mode")
        }
        XCTAssertEqual(
            ModeConfirmation.words(for: .hermes).note, "In this session, until you change the mode back.")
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
