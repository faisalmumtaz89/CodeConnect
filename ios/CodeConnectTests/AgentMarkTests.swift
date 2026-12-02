import XCTest

@testable import CodeConnectKit

/// **One mark per agent, the same in both apps**: the agent's own icon from the Kit's catalog, keyed by its wire id, and
/// for an agent without one the Mac's symbol (an asterisk for Claude, a code chevron for Codex, a symbol for each ACP
/// provider, a question mark for an agent this build does not know), each at the size it is drawn in its 18 pt circle.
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

    /// Each ACP provider gets its own icon by its wire id, beside its symbol.
    func testEachAcpProviderHasItsIcon() {
        let symbols: [(AgentKind, String, Double)] = [
            (.opencode, "terminal", 8), (.hermes, "paperplane", 8), (.omp, "function", 8.5), (.grok, "bolt", 8.5),
            (.copilot, "airplane", 8.5), (.qwenCode, "wand.and.stars", 8.5),
        ]
        for (agent, symbol, size) in symbols {
            XCTAssertEqual(
                agent.mark, AgentKind.Mark(symbol: symbol, size: size, icon: "agent-\(agent.rawValue)"), agent.rawValue)
        }
    }

    /// An agent a newer daemon names gets its icon by its wire id, before this build has a case for it.
    func testAnAgentThisBuildDoesNotDriveStillGetsItsIcon() {
        XCTAssertEqual(AgentKind.unsupported("grok").mark.icon, "agent-grok")
    }

    /// No icon, no borrowed one: an unknown agent keeps the question mark, and Kimi has no icon.
    func testAnAgentWithoutAnIconKeepsItsSymbol() {
        XCTAssertEqual(AgentKind.unsupported("newagent").mark, AgentKind.Mark(symbol: "questionmark", size: 8))
        XCTAssertNil(AgentKind.unsupported("kimi").mark.icon)
    }

    /// An agent whose id only resembles another's file name gets no icon: the catalog holds one image per agent, named
    /// for that agent alone, so "claude-brand" is a question mark, not Claude's mark.
    func testAnIdShapedLikeAnotherAgentsFileKeepsTheQuestionMark() {
        for id in ["claude-brand", "codex-brand", "antigravity-brand", "omp-brand", "qwen-code-brand"] {
            XCTAssertEqual(AgentKind.unsupported(id).mark, AgentKind.Mark(symbol: "questionmark", size: 8), id)
        }
    }
}
