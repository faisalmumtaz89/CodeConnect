import XCTest

@testable import CodeConnectKit

/// The notice that a run will not ask, for the no-asking mode of every agent: Claude Code's `bypassPermissions`, and the
/// `full-access` that a Codex run's settings and an ACP run's host report (`protocol::facts::codex_mode`,
/// `protocol::acp::FULL_ACCESS`).
@MainActor
final class SilentNoticeTests: XCTestCase {
    private let words = "Full Access - this session decides for itself and will not ask you"

    func testEveryAgentsFullAccessGetsTheNotice() {
        XCTAssertEqual(SessionState.silentNotice(permissionMode: "bypassPermissions"), words, "Claude Code")
        XCTAssertEqual(SessionState.silentNotice(permissionMode: "full-access"), words, "Codex and the ACP agents")
    }

    func testEveryModeThatCanStillAskGetsNone() {
        for mode in ["default", "acceptEdits", "plan", "auto", "read-only", "build", "ask", "ask-first", "workspace_session"] {
            XCTAssertNil(SessionState.silentNotice(permissionMode: mode), mode)
        }
        XCTAssertNil(SessionState.silentNotice(permissionMode: nil))
    }
}
