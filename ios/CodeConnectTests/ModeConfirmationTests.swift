import XCTest

@testable import CodeConnectKit

/// Decisions 214/215: the "work without asking" ask, per agent, as both apps show it (W0-6): the title, a line for each
/// thing the mode does, the note, the two answers, and the one sentence the iPhone draws from them.
final class ModeConfirmationTests: XCTestCase {

    func testClaudeBypassPermissionsWords() {
        let w = ModeConfirmation.words(for: .claude, mode: "bypassPermissions")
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
        let w = ModeConfirmation.words(for: .hermes, mode: "full-access")
        XCTAssertEqual(w.title, "Let Hermes work without asking?")
        XCTAssertEqual(w.items.map(\.words), ["May run commands or edit files without asking"])
        XCTAssertEqual(w.note, "In this session, until you change the mode back.")
        XCTAssertEqual(w.confirm, "Switch Mode")
        XCTAssertEqual(w.cancel, "Keep Asking")
    }

    // Antigravity's Auto is not "without asking": it approves what its review clears and asks about the rest, and the
    // words say so.
    func testAntigravityAutoWords() {
        let w = ModeConfirmation.words(for: .antigravity, mode: "auto")
        XCTAssertEqual(w.title, "Let Antigravity decide what to ask?")
        XCTAssertEqual(
            w.items.map(\.words),
            ["Carries out safe commands and edits files without asking", "Still asks before risky or irreversible actions"])
        XCTAssertEqual(w.note, "In this session, until you change the mode back.")
        XCTAssertEqual(w.confirm, "Switch Mode")
        XCTAssertEqual(w.cancel, "Keep Asking")
    }

    // Full Access on Antigravity is not Auto: it is asked for in the words every agent's is.
    func testAntigravityFullAccessWordsAreTheCommonOnes() {
        let w = ModeConfirmation.words(for: .antigravity, mode: "full-access")
        XCTAssertEqual(w.title, "Let Antigravity work without asking?")
        XCTAssertEqual(w.items.map(\.words), ["May run commands or edit files without asking"])
    }

    // Not going on keeps the session asking only if it asks now: from a mode that is itself marked to be confirmed
    // (Full Access, Auto) the answer is Cancel, and from one that asks it is Keep Asking.
    func testTheCancelAnswerIsNamedForWhatItDoes() {
        let asking = MenuMode(value: "default", label: "Default", confirm: false)
        let fullAccess = MenuMode(value: "full-access", label: "Full Access", confirm: true)
        let auto = MenuMode(value: "auto", label: "Auto", confirm: true)
        XCTAssertEqual(ModeConfirmation.words(for: .antigravity, mode: "auto", from: fullAccess).cancel, "Cancel")
        XCTAssertEqual(ModeConfirmation.words(for: .antigravity, mode: "full-access", from: auto).cancel, "Cancel")
        XCTAssertEqual(ModeConfirmation.words(for: .codex, mode: "full-access", from: fullAccess).cancel, "Cancel")
        XCTAssertEqual(ModeConfirmation.words(for: .claude, mode: "bypassPermissions", from: fullAccess).cancel, "Cancel")
        XCTAssertEqual(ModeConfirmation.words(for: .antigravity, mode: "auto", from: asking).cancel, "Keep Asking")
        XCTAssertEqual(ModeConfirmation.words(for: .antigravity, mode: "auto", from: nil).cancel, "Keep Asking")
    }

    // OpenCode, Oh My Pi and Grok Build have no words of their own: their no-asking modes are asked for with the words
    // every other agent's are, at a start and in a session alike.
    func testTheNoAskingModesOfOpenCodeOhMyPiAndGrokAreAskedForInTheCommonWords() {
        for agent in [AgentKind.opencode, .omp, .grok] {
            let w = ModeConfirmation.words(for: agent, mode: "full-access")
            XCTAssertEqual(w.title, "Let \(agent.displayName) work without asking?")
            XCTAssertEqual(w.items.map(\.words), ["May run commands or edit files without asking"])
            XCTAssertEqual(w.note, "In this session, until you change the mode back.")
            XCTAssertEqual(w.confirm, "Switch Mode")
            XCTAssertEqual(w.cancel, "Keep Asking")
        }
    }

    func testCodexFullAccessWords() {
        let w = ModeConfirmation.words(for: .codex, mode: "full-access")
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
            let w = ModeConfirmation.words(for: agent, mode: "full-access")
            XCTAssertFalse(w.message.lowercased().contains("safe"), w.message)
            XCTAssertTrue(w.note.hasPrefix("In this session"), w.note)
            XCTAssertTrue(w.note.contains("until you change the mode back"), w.note)
        }
    }
}
