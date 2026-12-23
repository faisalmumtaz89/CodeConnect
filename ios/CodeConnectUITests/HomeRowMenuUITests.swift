import XCTest

/// A long press on a session lifts its row and offers its own actions in board C7's order, as the Mac's menu: copy its
/// working directory and its branch's name, Remove in red, which asks first and does nothing until it is answered, then a new session in its project.
final class HomeRowMenuUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    func testALongPressOffersTheSessionsActionsAndRemoveAsksFirst() {
        let app = XCUIApplication()
        // Its sessions titled by their first messages, as ccd lists them.
        app.launchArguments = [
            "-CC_FIXTURE", "deck", "-CC_FIXTURE_ARCHIVE", "live", "-CC_FIXTURE_TITLES", "YES",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryL",
        ]
        app.launch()
        let row = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "session-")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 25), "the home")

        row.press(forDuration: 1.0)
        let directory = app.buttons["Copy Working Directory"]
        XCTAssertTrue(directory.waitForExistence(timeout: 5), "the session's menu")
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "home-row-menu"
        shot.lifetime = .keepAlways
        add(shot)
        let branch = app.buttons["Copy Branch Name"]
        XCTAssertTrue(branch.exists, "its branch's name")
        let newSession = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "New Session in ")).firstMatch
        XCTAssertTrue(newSession.exists, "a new session in its project")
        let remove = app.buttons["Remove from CodeConnect"]
        XCTAssertTrue(remove.exists, "Remove, on a live session too")
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'End '")).firstMatch.exists)
        XCTAssertLessThan(directory.frame.minY, branch.frame.minY, "Copy Working Directory, then Copy Branch Name (C7)")
        XCTAssertLessThan(remove.frame.minY, newSession.frame.minY, "Remove, then New Session in its project (C7)")

        remove.tap()
        let cancel = app.buttons["remove.cancel"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 5), "Remove asks first")
        cancel.tap()
        XCTAssertFalse(cancel.waitForExistence(timeout: 2), "Cancel closes the question")
        XCTAssertTrue(row.exists, "and the session is still there")
    }

    /// New Session in a project opens on what it starts, the project and its computer already chosen.
    func testNewSessionInAProjectOpensWithTheProjectChosen() {
        let app = XCUIApplication()
        app.launchArguments = ["-CC_FIXTURE", "deck", "-CC_FIXTURE_ARCHIVE", "live", "-CC_FIXTURE_TITLES", "YES"]
        app.launch()
        let row = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "session-")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 25), "the home")
        row.press(forDuration: 1.0)
        let newSession = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "New Session in ")).firstMatch
        XCTAssertTrue(newSession.waitForExistence(timeout: 5), "the session's menu")
        newSession.tap()
        XCTAssertTrue(app.buttons["start-go"].waitForExistence(timeout: 10), "Start, with nothing left to choose")
        XCTAssertFalse(app.staticTexts["Which computer?"].exists)
    }
}
