import XCTest

/// A started session's header (board 52, pick 2 B): "Started by “…”" on its own strip under the bar, which opens its
/// main, and the bar's place line naming the repository's project, not the worktree folder. `started` is the recorded
/// main and the two sessions its ask started, alpha (Claude) and beta (Codex).
final class StartedSessionHeaderUITests: XCTestCase {

    private let alpha = "01M8HNA4KC4YBV951C1Q2CWV81"
    private let mainTitle = "KIT-MAIN pass 3: start two sessions."

    override func setUpWithError() throws {
        continueAfterFailure = true
    }

    private func launch(_ key: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = [
            "-CC_FIXTURE", "started", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryL",
            "-CC_DEEPLINK", "codeconnect://session/\(key)",
        ]
        app.launch()
        return app
    }

    func testAStartedSessionsStripNamesItsMainAndOpensIt() {
        let app = launch(alpha)
        let title = app.otherElements["session-title"]
        XCTAssertTrue(title.waitForExistence(timeout: 25), "the bar's title")
        XCTAssertTrue(title.label.contains("p-claude-3-keep,"), title.label)
        XCTAssertFalse(title.label.contains("cc+settings"), title.label)
        let strip = app.buttons["session-started-by"]
        XCTAssertTrue(strip.waitForExistence(timeout: 5), "the strip")
        XCTAssertEqual(strip.label, "Started by “\(mainTitle)”")
        strip.tap()
        let opened = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == 'session-title' AND label BEGINSWITH %@", mainTitle)
        ).firstMatch
        XCTAssertTrue(opened.waitForExistence(timeout: 10), "the strip opens the main")
    }

    /// The main itself has no strip.
    func testAMainHasNoStrip() {
        let app = launch("01M8HNA10Z5QM6XNW42GFNC0Q7")
        XCTAssertTrue(app.otherElements["session-title"].waitForExistence(timeout: 25))
        XCTAssertFalse(app.buttons["session-started-by"].exists)
    }
}
