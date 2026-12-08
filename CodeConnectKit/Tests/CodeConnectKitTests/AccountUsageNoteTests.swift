import XCTest
@testable import CodeConnectKit

final class AccountUsageNoteTests: XCTestCase {
    func testAnAgentWithNoUsageToReportSaysSo() {
        XCTAssertEqual(AccountSwitchWords.noUsageNote(for: .grok), "Usage isn’t reported by Grok Build")
        XCTAssertEqual(AccountSwitchWords.noUsageNote(for: .qwenCode), "Usage isn’t reported by Qwen Code")
        XCTAssertEqual(AccountSwitchWords.noUsageNote(for: .opencode), "Usage isn’t reported by OpenCode")
        XCTAssertEqual(AccountSwitchWords.noUsageNote(for: .hermes), "Usage isn’t reported by Hermes")
    }

    func testAnAgentThatReportsUsageNeverSaysItDoesNot() {
        for agent in [StartAgent.claude, .codex, .antigravity, .omp, .copilot] {
            XCTAssertNil(AccountSwitchWords.noUsageNote(for: agent), agent.rawValue)
        }
    }
}
