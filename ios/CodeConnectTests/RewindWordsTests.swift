import XCTest

@testable import CodeConnectKit

/// The rewind's words, one source for both apps (the owner's boards 61–64).
final class RewindWordsTests: XCTestCase {
    func testThePanelSaysTheAgentGoesBackToBeforeTheMessage() {
        XCTAssertEqual(
            RewindWords.goesBack(agent: .claude),
            "Claude Code goes back to before this message. The conversation after it is removed.")
        XCTAssertEqual(
            RewindWords.goesBack(agent: .codex),
            "Codex goes back to before this message. The conversation after it is removed.")
        XCTAssertEqual([RewindWords.editAction, RewindWords.copyAction, RewindWords.notice], ["Edit Message", "Copy Message", "Conversation rewound"])
    }
}
