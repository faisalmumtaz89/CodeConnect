import XCTest

/// A long press on a session lifts its row and offers its own actions in board C7's order, as the Mac's menu: copy its
/// working directory and its branch's name, End Session in red, which asks first and does nothing until it is
/// answered, then a new session in its project.
final class HomeRowMenuUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    func testEndingAParentNamesItsOpenSubSessions() {
        let app = XCUIApplication()
        app.launchArguments = ["-CC_FIXTURE", "started"]
        app.launch()
        let main = app.buttons["session-01M8MJ3MDP3NKB2YANVZCE93SF"]
        XCTAssertTrue(main.waitForExistence(timeout: 20))
        main.press(forDuration: 1)
        app.buttons["End Session"].tap()
        let detail = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "Its started sessions end too")).firstMatch
        XCTAssertTrue(detail.waitForExistence(timeout: 5))
        XCTAssertTrue(detail.label.contains("alpha") && detail.label.contains("beta"), detail.label)
        app.buttons["endRun.cancel"].tap()
        XCTAssertTrue(main.exists)
    }

    func testALongPressOffersTheSessionsActionsAndEndAsksFirst() {
        let app = XCUIApplication()
        // A computer that ends sessions (`stop_run`), as one whose sessions the app started does; its sessions titled by
        // their first messages, as ccd lists them.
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
        let end = app.buttons["End Session"]
        XCTAssertTrue(end.exists, "End Session, for a session that can end")
        XCTAssertLessThan(directory.frame.minY, branch.frame.minY, "Copy Working Directory, then Copy Branch Name (C7)")
        XCTAssertLessThan(end.frame.minY, newSession.frame.minY, "End Session, then New Session in its project (C7)")

        end.tap()
        let cancel = app.buttons["endRun.cancel"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 5), "End Session asks first")
        cancel.tap()
        XCTAssertFalse(cancel.waitForExistence(timeout: 2), "Cancel closes the question")
        XCTAssertTrue(row.exists, "and the session is still there")
    }
}
