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
        let boxes = app.descendants(matching: .any)
        XCTAssertTrue(
            boxes["card.toolu_read.mail.0.header"].label.hasPrefix("From “Retry the router”"),
            boxes["card.toolu_read.mail.0.header"].label)
        XCTAssertTrue(boxes["card.toolu_read.mail.1.header"].label.hasPrefix("From “Devices pane”"))
        XCTAssertTrue(boxes["card.toolu_read.mail.2.header"].label.hasPrefix("From a session"))
        // Whole: the 60-line message is never folded in the card, so Allow can't hand over lines it didn't show.
        XCTAssertFalse(boxes["card.toolu_read.mail.0.fold"].exists, "no fold in the card")
        XCTAssertTrue(boxes["card.toolu_read.mail.0.text"].label.contains("Line 60"), "the whole message")
        XCTAssertTrue(app.buttons["Allow this message read"].exists, "Allow")
        XCTAssertTrue(app.buttons["Allow this message read"].isEnabled, "no read gate on a message card (P5)")
        XCTAssertTrue(app.buttons["Deny this message read"].exists, "Deny")
    }

    func testAReadCardWithNothingWaitingSaysSo() {
        let app = openCard("msgReadEmpty")
        XCTAssertTrue(app.staticTexts["Claude asks to read a message"].waitForExistence(timeout: 10), "the heading")
        XCTAssertTrue(app.descendants(matching: .any)["card.toolu_read_empty.noMessages"].exists, "No new messages")
    }
}

extension ReadCardUITests {
    func testWaitingMessageCardsNameTheStepAndShowTheOutgoingMessage() {
        for (fixture, step) in [("msgRead", "read"), ("msgSend", "send")] {
            let app = XCUIApplication()
            app.launchArguments = ["-CC_FIXTURE", fixture, "-CC_DEEPLINK", "codeconnect://session/\(main)"]
            app.launch()
            let review = app.buttons["Review"].firstMatch
            XCTAssertTrue(review.waitForExistence(timeout: 20))
            let heading = "Claude asks to \(step) a message"
            let rows = app.descendants(matching: .any)
            let cardHeading = "Claude wants to \(step) a message"
            XCTAssertTrue(rows.matching(NSPredicate(format: "label CONTAINS %@", cardHeading)).firstMatch.exists, cardHeading)
            XCTAssertFalse(rows.matching(NSPredicate(format: "label CONTAINS 'mcp__codeconnect__'")).firstMatch.exists)
            if step == "send" {
                review.tap()
                XCTAssertTrue(app.staticTexts[heading].waitForExistence(timeout: 10))
                XCTAssertTrue(rows.matching(NSPredicate(format: "label BEGINSWITH 'To “'")).firstMatch.exists)
                XCTAssertTrue(app.staticTexts["Which checkpoint should the router use?"].exists)
                XCTAssertFalse(rows.matching(NSPredicate(format: "label CONTAINS '@this.computer' OR label CONTAINS 'mcp__codeconnect__'")).firstMatch.exists)
            }
        }
    }
}
