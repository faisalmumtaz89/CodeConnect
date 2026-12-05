import XCTest

/// Search from the tab bar: its field takes the header's place with the keyboard up, the sessions whose titles hold
/// what is typed are listed whatever their state, counted ("4 found"), and Cancel brings the home back.
final class HomeSearchUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    private func row(_ app: XCUIApplication, _ key: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: "session-\(key)").firstMatch
    }

    func testSearchListsTheTitlesThatMatchAndCancelReturnsHome() {
        let app = XCUIApplication()
        app.launchArguments = ["-CC_FIXTURE", "deck", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryL"]
        app.launch()
        XCTAssertTrue(row(app, "fx-1").waitForExistence(timeout: 25), "the home")

        app.buttons["tab-search"].tap()
        let field = app.textFields["home-search-field"]
        XCTAssertTrue(field.waitForExistence(timeout: 5), "the field takes the header's place")
        XCTAssertFalse(app.buttons["fleet-filter-menu"].exists, "the computer menu gives way")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5), "with the keyboard up")

        XCTAssertFalse(app.buttons["tab-settings"].isHittable, "the tabs give their space to the results while typing")

        field.typeText("app-2")
        let found = app.staticTexts["home-search-found"]
        XCTAssertTrue(found.waitForExistence(timeout: 5))
        XCTAssertEqual(found.label, "1 found")
        XCTAssertTrue(row(app, "fx-2").exists, "the title that matches")
        XCTAssertFalse(row(app, "fx-1").exists, "and no other")
        XCTAssertFalse(app.staticTexts["Needs you"].exists, "one flat list, no status headings")

        app.buttons["Clear"].tap()
        XCTAssertFalse(found.waitForExistence(timeout: 2), "an empty field lists the home again")
        XCTAssertTrue(row(app, "fx-1").exists)

        field.typeText("app")
        XCTAssertTrue(found.waitForExistence(timeout: 5))
        XCTAssertEqual(found.label, "4 found", "every state: three waiting and one done")

        app.buttons["home-search-cancel"].tap()
        XCTAssertTrue(app.buttons["fleet-filter-menu"].waitForExistence(timeout: 5), "Cancel returns home")
        XCTAssertFalse(found.exists)
    }
}
