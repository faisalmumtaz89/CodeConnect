import XCTest

/// The messages a Stop kept from the agent stand as cards above the reply box (`StoppedCardsStrip`), in the order they
/// were sent, and never in the reply box. `fx-7` under `-CC_FIXTURE_TWO_STOPPED YES`: two follow-ups, one Stop that
/// cancelled both; the fixture's computer settles a card as a real one would.
final class StoppedCardsUITests: XCTestCase {

    override func setUp() {
        continueAfterFailure = false
    }

    func testTwoStoppedMessagesAreTwoCardsInOrderAndDeleteRemovesOne() {
        let app = XCUIApplication()
        app.launchArguments = [
            "-CC_FIXTURE", "timeline", "-CC_DEEPLINK", "codeconnect://session/fx-7", "-CC_FIXTURE_TWO_STOPPED", "YES",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryL",
        ]
        app.launch()
        let strip = app.descendants(matching: .any)["session.stopped"]
        XCTAssertTrue(strip.waitForExistence(timeout: 20), "the stopped messages stand above the reply box")
        XCTAssertEqual(
            app.descendants(matching: .any)["session.stopped.heading"].label, "Not sent: stopped, 2 messages")

        let first = app.staticTexts["session.stopped.words.fx-stop-1"]
        let second = app.staticTexts["session.stopped.words.fx-stop-2"]
        XCTAssertEqual(first.label, "and update the changelog")
        XCTAssertEqual(second.label, "then bump the version")
        let timeline = app.collectionViews["session-timeline"]
        let repeats = timeline.descendants(matching: .any).matching(
            NSPredicate(format: "label CONTAINS %@ OR label CONTAINS %@", first.label, second.label))
        XCTAssertEqual(repeats.count, 0, "the two unsent messages belong only in the strip")
        XCTAssertEqual(timeline.descendants(matching: .any).matching(
            NSPredicate(format: "label ==[c] 'Stopped'")).count, 1)
        XCTAssertLessThan(first.frame.minY, second.frame.minY, "in the order they were sent")
        XCTAssertLessThan(
            strip.frame.maxY, app.buttons["session.composer.send"].firstMatch.frame.minY + 1,
            "above the reply box")
        XCTAssertTrue(app.buttons["session.stopped.sendAll"].exists, "two cards offer Send all")
        let field = app.textFields.firstMatch
        let held = (field.value as? String) ?? ""
        XCTAssertFalse(held.contains("changelog") || held.contains("version"), "the reply box is not filled: \(held)")

        app.buttons["session.stopped.delete.fx-stop-1"].tap()
        let gone = NSPredicate(format: "exists == false")
        expectation(for: gone, evaluatedWith: first)
        waitForExpectations(timeout: 10)
        XCTAssertTrue(second.exists, "the other card stays")
        XCTAssertEqual(app.descendants(matching: .any)["session.stopped.heading"].label, "Not sent: stopped")
        XCTAssertFalse(app.buttons["session.stopped.sendAll"].exists, "one card offers no Send all")
    }

    /// A card's Edit opens its words in a field whose Send is `session.stopped.editSend.<rid>` (the one id scheme, as
    /// the Mac's), and while it is open no other card's Edit can be pressed.
    func testEditingOneCardIsTheOnlyEdit() {
        let app = XCUIApplication()
        app.launchArguments = [
            "-CC_FIXTURE", "timeline", "-CC_DEEPLINK", "codeconnect://session/fx-7", "-CC_FIXTURE_TWO_STOPPED", "YES",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryL",
        ]
        app.launch()
        let edit = app.buttons["session.stopped.edit.fx-stop-1"]
        XCTAssertTrue(edit.waitForExistence(timeout: 20), "the first card's Edit")
        edit.tap()
        XCTAssertTrue(app.descendants(matching: .any)["session.stopped.field.fx-stop-1"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["session.stopped.editSend.fx-stop-1"].exists, "the edit's Send")
        XCTAssertFalse(app.buttons["session.stopped.edit.fx-stop-2"].isEnabled, "the other card's Edit waits")
        XCTAssertFalse(
            app.buttons["session.stopped.sendAll"].isEnabled, "Send all waits too: it would send the words as they were")
    }

    /// A card whose Send landed stays, every button of it waiting, until its settle comes back and it goes: a second
    /// tap in between would type its words twice. The fixture holds the settle until the test's `settle` signal.
    func testASentCardWaitsForItsSettle() {
        let app = XCUIApplication()
        app.launchArguments = [
            "-CC_FIXTURE", "timeline", "-CC_DEEPLINK", "codeconnect://session/fx-7", "-CC_FIXTURE_TWO_STOPPED", "YES",
            "-cc.debug.sendText", "sent", "-CC_FIXTURE_SETTLE_HELD", "YES",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryL",
        ]
        let signals = FixtureSignals()
        signals.arm(app)
        app.launch()
        let send = app.buttons["session.stopped.send.fx-stop-1"]
        XCTAssertTrue(send.waitForExistence(timeout: 20), "the first card's Send")
        send.tap()
        sleep(2)
        XCTAssertTrue(app.staticTexts["session.stopped.words.fx-stop-1"].exists, "the card waits for its settle")
        XCTAssertFalse(send.isEnabled, "its Send waits too, so its words go once")
        XCTAssertFalse(app.buttons["session.stopped.delete.fx-stop-1"].isEnabled, "and its Delete")
        signals.send("settle")
        let gone = NSPredicate(format: "exists == false")
        expectation(for: gone, evaluatedWith: app.staticTexts["session.stopped.words.fx-stop-1"])
        waitForExpectations(timeout: 10)
    }

    /// Words an edit sends that the reply box would refuse (a settings command) are refused with the reply box's
    /// reason, shown under the open editor, not only once it is closed.
    func testAnEditsRefusalShowsUnderItsField() {
        let app = XCUIApplication()
        app.launchArguments = [
            "-CC_FIXTURE", "timeline", "-CC_DEEPLINK", "codeconnect://session/fx-7", "-CC_FIXTURE_TWO_STOPPED", "YES",
            "-cc.debug.sendText", "sent", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryL",
        ]
        app.launch()
        let edit = app.buttons["session.stopped.edit.fx-stop-1"]
        XCTAssertTrue(edit.waitForExistence(timeout: 20), "the first card's Edit")
        edit.tap()
        let field = app.descendants(matching: .any)["session.stopped.field.fx-stop-1"]
        XCTAssertTrue(field.waitForExistence(timeout: 5), "the card's field")
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 30) + "/model")
        app.buttons["session.stopped.editSend.fx-stop-1"].tap()
        let reason = app.staticTexts["session.stopped.reason.fx-stop-1"]
        XCTAssertTrue(reason.waitForExistence(timeout: 10), "the refusal's reason")
        XCTAssertTrue(field.exists, "under the editor, still open")
    }

    /// The card being edited is settled from another device and the strip empties; a card that comes after it can be
    /// edited and sent: nothing of the old edit holds it. `fx-7` under `-CC_FIXTURE_CARD_RETURNS`, its last three
    /// events held for the test's `late-<i>` signals.
    func testACardAfterAnEmptiedStripCanBeEdited() {
        let app = XCUIApplication()
        app.launchArguments = [
            "-CC_FIXTURE", "timeline", "-CC_DEEPLINK", "codeconnect://session/fx-7", "-CC_FIXTURE_CARD_RETURNS", "YES",
            "-CC_FIXTURE_LATE_EVENTS", "3", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryL",
        ]
        let signals = FixtureSignals()
        signals.arm(app)
        app.launch()
        let edit = app.buttons["session.stopped.edit.fx-stop-1"]
        XCTAssertTrue(edit.waitForExistence(timeout: 20), "the card's Edit")
        edit.tap()
        XCTAssertTrue(app.descendants(matching: .any)["session.stopped.field.fx-stop-1"].waitForExistence(timeout: 5))
        signals.send("late-1")
        let strip = app.descendants(matching: .any)["session.stopped"]
        expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: strip)
        waitForExpectations(timeout: 10)
        signals.send("late-2")
        signals.send("late-3")
        let next = app.buttons["session.stopped.edit.fx-stop-3"]
        XCTAssertTrue(next.waitForExistence(timeout: 10), "the new card")
        XCTAssertTrue(next.isEnabled, "its Edit, with no edit left open")
    }
}
