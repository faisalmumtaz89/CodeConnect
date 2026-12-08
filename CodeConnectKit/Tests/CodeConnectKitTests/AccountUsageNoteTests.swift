import XCTest
@testable import CodeConnectKit

final class AccountUsageNoteTests: XCTestCase {
    private func facts(_ body: String) throws -> AccountFacts {
        try JSONDecoder().decode(AccountFacts.self, from: Data(#"{"read_at":"today",\#(body)}"#.utf8))
    }

    func testAPlanAloneSaysItsAgentReportsNoUsage() throws {
        let planOnly = try facts(#""plan":"SuperGrok""#)
        XCTAssertEqual(
            AccountSwitchWords.noUsageNote(for: .grok, facts: planOnly), "Usage isn’t reported by Grok")
        XCTAssertEqual(
            AccountSwitchWords.noUsageNote(for: .copilot, facts: planOnly), "Usage isn’t reported by GitHub Copilot")
    }

    func testAnAgentThatReadsNothingSaysSo() {
        XCTAssertEqual(
            AccountSwitchWords.noUsageNote(for: .opencode, facts: nil), "Usage isn’t reported by OpenCode")
    }

    func testFiguresAndNoLimitsNeedNoNote() throws {
        let window = try facts(#""windows":[{"used_percent":13,"window_minutes":10080,"resets_at":1}]"#)
        let unlimited = try facts(#""limits_available":false"#)
        XCTAssertNil(AccountSwitchWords.noUsageNote(for: .omp, facts: window))
        XCTAssertNil(AccountSwitchWords.noUsageNote(for: .copilot, facts: unlimited))
    }

    func testNoFiguresFromAnAgentThatAlwaysReportsIsAReadThatFailedNotAReportOfNone() throws {
        let planOnly = try facts(#""plan":"max""#)
        for agent in [StartAgent.claude, .codex, .antigravity] {
            XCTAssertNil(AccountSwitchWords.noUsageNote(for: agent, facts: nil), agent.rawValue)
            XCTAssertNil(AccountSwitchWords.noUsageNote(for: agent, facts: planOnly), agent.rawValue)
        }
    }
}
