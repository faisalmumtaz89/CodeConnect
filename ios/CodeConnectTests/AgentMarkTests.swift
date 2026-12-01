import XCTest

@testable import CodeConnectKit

/// **One mark per agent, the same in both apps**: the agent's own icon from the Kit's catalog, keyed by its wire id, and
/// for an agent without one the Mac's symbol (an asterisk for Claude, a code chevron for Codex, a sparkle for
/// Antigravity, a question mark for an agent this build does not know), each at the size it is drawn in its 18 pt
/// circle.
final class AgentMarkTests: XCTestCase {
    func testEachAgentHasItsIconAndTheMacsSymbol() {
        XCTAssertEqual(
            AgentKind.claude.mark, AgentKind.Mark(symbol: "asterisk", size: 9, icon: "agent-claude"))
        XCTAssertEqual(
            AgentKind.codex.mark,
            AgentKind.Mark(symbol: "chevron.left.forwardslash.chevron.right", size: 7.5, icon: "agent-codex"))
        XCTAssertEqual(
            AgentKind.antigravity.mark, AgentKind.Mark(symbol: "sparkle", size: 8.5, icon: "agent-antigravity"))
    }

    /// An agent a newer daemon names gets its icon by its wire id, before this build has a case for it.
    func testAnAgentThisBuildDoesNotDriveStillGetsItsIcon() {
        for id in ["opencode", "hermes", "omp", "grok", "copilot", "droid", "qwen-code", "devin"] {
            XCTAssertEqual(AgentKind.unsupported(id).mark.icon, "agent-\(id)", id)
        }
    }

    /// No icon, no borrowed one: an unknown agent keeps the question mark, and Kimi has no icon.
    func testAnAgentWithoutAnIconKeepsItsSymbol() {
        XCTAssertEqual(AgentKind.unsupported("newagent").mark, AgentKind.Mark(symbol: "questionmark", size: 8))
        XCTAssertNil(AgentKind.unsupported("kimi").mark.icon)
    }
}
