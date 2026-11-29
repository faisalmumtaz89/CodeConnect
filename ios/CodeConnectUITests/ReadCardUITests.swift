import XCTest

/// The read card on the phone (FIX-RULES P5, board fix-p-read-card): headed "Claude asks to read a message", each
/// message it would read whole in the received box, from its session, and answered Allow or Deny. `msgRead` is ccd's
/// recorded read card with three messages; `msgReadEmpty` the one with none.
final class ReadCardUITests: XCTestCase {

    private let main = "01K1B3XQ8ZC0DE5FGH7JKMR3B0"

    override func setUpWithError() throws {
        continueAfterFailure = true
    }

    private func openCard(_ fixture: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = [
            "-CC_FIXTURE", fixture, "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryL",
            "-CC_DEEPLINK", "codeconnect://session/\(main)",
        ]
        app.launch()
        let review = app.buttons["Review"].firstMatch
        XCTAssertTrue(review.waitForExistence(timeout: 25), "the card's row")
        review.tap()
        return app
    }

    func testTheReadCardHoldsEachMessageInItsBox() {
        let app = openCard("msgRead")
        XCTAssertTrue(app.staticTexts["Claude asks to read a message"].waitForExistence(timeout: 10), "the heading")
        XCTAssertTrue(
            app.buttons["card.toolu_read.mail.0.opens"].label.hasPrefix("From “Retry the router on 5xx”"),
            app.buttons["card.toolu_read.mail.0.opens"].label)
        XCTAssertTrue(app.buttons["card.toolu_read.mail.1.opens"].label.hasPrefix("From “Devices pane”"))
        XCTAssertTrue(app.descendants(matching: .any)["card.toolu_read.mail.2.header"].label.hasPrefix("From a session"))
        XCTAssertTrue(app.buttons["Allow this message read"].exists, "Allow")
        XCTAssertTrue(app.buttons["Deny this message read"].exists, "Deny")
    }

    func testAReadCardWithNothingWaitingSaysSo() {
        let app = openCard("msgReadEmpty")
        XCTAssertTrue(app.staticTexts["Claude asks to read a message"].waitForExistence(timeout: 10), "the heading")
        XCTAssertTrue(app.descendants(matching: .any)["card.toolu_read_empty.noMessages"].exists, "No new messages")
    }
}
