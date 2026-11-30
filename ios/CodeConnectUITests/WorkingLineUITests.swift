import XCTest

/// "Working… 0:45" at the foot of a running conversation (`WorkingLine`), and nothing at a finished one's. Under
/// `-CC_FIXTURE stacked`, `fx-5`'s turn is running and `fx-4`'s has finished.
final class WorkingLineUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    private func open(_ key: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = [
            "-CC_FIXTURE", "stacked", "-CC_DEEPLINK", "codeconnect://session/\(key)",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryL",
        ]
        app.launch()
        XCTAssertTrue(app.collectionViews["session-timeline"].waitForExistence(timeout: 25), "the conversation")
        return app
    }

    func testARunningTurnShowsWorkingAtItsFoot() {
        let line = open("fx-5").descendants(matching: .any)["session.working"]
        XCTAssertTrue(line.waitForExistence(timeout: 10), "the working line")
        XCTAssertEqual(line.label, "Working")
    }

    func testAFinishedTurnShowsNone() {
        let app = open("fx-4")
        XCTAssertFalse(app.descendants(matching: .any)["session.working"].waitForExistence(timeout: 3))
    }
}
