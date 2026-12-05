import XCTest

/// The home's states around its list: with no computer reached, one card on top says so, New Session is dimmed and a
/// session's long press offers nothing; with no session yet, one instruction and the computers ready for one, and
/// Search dimmed.
final class HomeStatesUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    func testNoComputerReachedShowsTheCardAndTurnsActionsOff() {
        let app = XCUIApplication()
        app.launchArguments = [
            "-CC_FIXTURE", "deck", "-CC_LINK_STATE", "unreachable",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryL",
        ]
        app.launch()
        let card = app.descendants(matching: .any)["home-offline"]
        XCTAssertTrue(card.waitForExistence(timeout: 25), "the card on top")
        XCTAssertTrue(card.label.contains("Can’t reach your computers"), card.label)
        XCTAssertTrue(card.label.contains("pull to retry"), card.label)
        XCTAssertFalse(app.buttons["start-entry"].isEnabled, "New Session is dimmed")

        let row = app.descendants(matching: .any).matching(identifier: "session-fx-1").firstMatch
        XCTAssertTrue(row.exists, "the last known sessions stay listed")
        let closedX = row.frame.minX
        row.swipeLeft()
        XCTAssertTrue(row.exists, "a swipe keeps the session list open")
        XCTAssertEqual(row.frame.minX, closedX, accuracy: 2, "an offline swipe reveals no actions")
        row.press(forDuration: 1.0)
        XCTAssertFalse(app.buttons["Copy Working Directory"].waitForExistence(timeout: 2), "no actions while away")
    }

    func testNoSessionYetSaysWhatToDoAndDimsSearch() {
        let app = XCUIApplication()
        app.launchArguments = ["-CC_FIXTURE", "empty", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryL"]
        app.launch()
        XCTAssertTrue(app.staticTexts["No sessions yet"].waitForExistence(timeout: 25), "the instruction")
        XCTAssertTrue(app.staticTexts["Ready on Mac Studio"].exists)
        XCTAssertFalse(app.buttons["Start an agent"].exists, "New Session is the tab bar's alone")
        XCTAssertFalse(app.buttons["tab-search"].isEnabled, "nothing to search yet")
        XCTAssertTrue(app.buttons["start-entry"].isEnabled, "New Session can act")
    }
}
