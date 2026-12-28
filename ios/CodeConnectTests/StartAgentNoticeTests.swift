import XCTest

@testable import CodeConnectKit

/// **What the start form says about an agent that can't start** (screen 31, one rule for every agent): the model menu
/// leaves it out; the form names, in the computer's own sentence, each one that is installed but signed out, and when
/// none can start, every one. One that can't start for another reason is also named when it has an account here; else it is
/// not mentioned: one agent is enough.
final class StartAgentNoticeTests: XCTestCase {
    private let choices = StartModels.choices([StartModelChoice(agent: .claude, model: nil, label: "Default", detail: nil)])

    private func notices(
        _ states: [(StartAgent, StartModels)], withAccount: Set<StartAgent> = []
    ) -> [StartContext.AgentNotice] {
        StartContext.notices(states, withAccount: withAccount)
    }

    func testASignedOutAgentIsNamedWhileAnotherCanStart() {
        XCTAssertEqual(
            notices([(.claude, choices), (.codex, .signedOut("Codex on Studio isn’t signed in.")), (.antigravity, choices)]),
            [.init(agent: .codex, sentence: "Codex on Studio isn’t signed in.")])
        XCTAssertEqual(
            notices([(.claude, .signedOut("Claude Code on Studio isn’t signed in.")), (.codex, choices)]),
            [.init(agent: .claude, sentence: "Claude Code on Studio isn’t signed in.")])
    }

    /// An agent the computer can't start for another reason (not installed, or below the floor: its answer doesn't say
    /// which) is not mentioned while another can start.
    func testAnAgentThatCantStartIsSilentWhileAnotherCan() {
        XCTAssertEqual(notices([(.claude, choices), (.codex, .missing("Codex isn’t installed on Studio."))]), [])
        XCTAssertEqual(notices([(.claude, .missing("Claude Code isn’t installed on Studio.")), (.codex, choices)]), [])
    }

    /// One the person has an account for says why it can't start, though another can.
    func testAnAgentWithAnAccountSaysWhyItCantStart() {
        let old = "Claude Code 2.1.223 on Studio is too old."
        let states: [(StartAgent, StartModels)] = [(.claude, .missing(old)), (.codex, choices)]
        XCTAssertEqual(notices(states, withAccount: [.claude, .codex]), [.init(agent: .claude, sentence: old)])
        XCTAssertEqual(notices(states, withAccount: [.codex]), [])
    }

    func testWhenNoneCanStartEveryOneSaysWhy() {
        XCTAssertEqual(
            notices([
                (.claude, .missing("Claude Code isn’t installed on Studio.")),
                (.codex, .signedOut("Codex on Studio isn’t signed in.")),
            ]),
            [
                .init(agent: .claude, sentence: "Claude Code isn’t installed on Studio."),
                .init(agent: .codex, sentence: "Codex on Studio isn’t signed in."),
            ])
    }

    /// While the computer hasn't answered, nothing is said yet.
    /// Hermes runs shell commands without asking first, so the menu, its row and the chosen start say so; every other
    /// agent asks, and nothing is said.
    func testOnlyHermesIsSaidToRunCommandsWithoutAsking() {
        XCTAssertEqual(StartAgent.hermes.runsWithoutAsking, "Runs commands without asking")
        XCTAssertEqual(StartAgent.hermes.runsWithoutAskingSentence, "Hermes runs commands without asking you first.")
        for agent in StartAgent.allCases where agent != .hermes {
            XCTAssertNil(agent.runsWithoutAsking, agent.rawValue)
            XCTAssertNil(agent.runsWithoutAskingSentence, agent.rawValue)
        }
    }

    func testNothingIsSaidWhileChecking() {
        XCTAssertEqual(notices([(.claude, .checking), (.codex, .checking)]), [])
        XCTAssertEqual(notices([(.claude, .checking), (.codex, .signedOut("Codex on Studio isn’t signed in."))]), [])
    }
}
