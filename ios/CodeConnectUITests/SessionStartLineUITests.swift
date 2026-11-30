import XCTest

/// A session's start on one line (board 51), as the composer names its agent and model and the Mac draws it: run 15's
/// main started on claude-opus-5-5, which its summary names "Opus 5.5".
final class SessionStartLineUITests: XCTestCase {

    private let main = "01M8MJ3MDP3NKB2YANVZCE93SF"

    override func setUpWithError() throws {
        continueAfterFailure = true
    }

    private func any(_ app: XCUIApplication, _ format: String, _ value: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: format, value)).firstMatch
    }

    func testAStartReadsOnOneLineWithItsAgentAndModel() {
        let app = XCUIApplication()
        app.launchArguments = [
            "-CC_FIXTURE", "started", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryL",
            "-CC_DEEPLINK", "codeconnect://session/\(main)",
        ]
        app.launch()
        XCTAssertTrue(app.otherElements["session-title"].waitForExistence(timeout: 25), "the session")
        let start = any(app, "label BEGINSWITH %@", "Session started")
        for _ in 0..<6 where !start.exists { app.swipeDown() }
        XCTAssertTrue(start.exists, "the start's row")
        XCTAssertTrue(any(app, "label CONTAINS %@", "Session started · Claude Code · Opus 5.5").exists, start.label)
        XCTAssertFalse(any(app, "label CONTAINS %@", "claude-opus-5-5").exists, "no raw model id")
    }
}
