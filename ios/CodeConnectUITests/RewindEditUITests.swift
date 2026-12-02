import XCTest

/// A sent message's Edit Message on the iPhone (minor 77), against the `timeline` fixture's `fx-7`.
final class RewindEditUITests: XCTestCase {

    override func setUp() { continueAfterFailure = false }

    private func launch(_ rewind: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = [
            "-CC_FIXTURE", "timeline", "-CC_DEEPLINK", "codeconnect://session/fx-7", "-CC_FIXTURE_REWIND", rewind,
        ]
        app.launch()
        return app
    }

    private func edit(_ app: XCUIApplication, _ words: String) -> XCUIElement {
        let row = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label BEGINSWITH %@", "You said: \(words)")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 20), "the message \(words)")
        row.press(forDuration: 1.2)
        let action = app.buttons["Edit Message"]
        XCTAssertTrue(action.waitForExistence(timeout: 10), "Edit Message in its menu")
        action.tap()
        let field = app.textViews["edit-message-field"]
        XCTAssertTrue(field.waitForExistence(timeout: 10), "the Edit message panel")
        return field
    }

    /// Edit on a later message, then Edit on an earlier one without Cancel: the panel holds the earlier message's
    /// words, so its Send goes back to before the message it shows.
    func testEditingAnEarlierMessageAfterALaterOneShowsTheEarlierOnesWords() {
        let app = launch("YES")
        XCTAssertEqual(edit(app, "Now run the linter.").value as? String, "Now run the linter.")
        app.swipeDown()
        let field = edit(app, "Run the tests and fix whatever fails.")
        XCTAssertEqual(field.value as? String, "Run the tests and fix whatever fails.")
    }

    /// A hosted Claude run that has ended still rewinds: its edit takes the ended line's place with Cancel and Send.
    func testAnEndedRunsEditHasItsCancelAndSend() {
        let app = launch("ended")
        _ = edit(app, "Now run the linter.")
        XCTAssertTrue(app.buttons["edit-message-send"].exists, "the edit's Send")
        app.buttons["Cancel"].firstMatch.tap()
        XCTAssertTrue(
            app.textViews["edit-message-field"].waitForNonExistence(timeout: 10), "Cancel closes the panel")
    }
}
