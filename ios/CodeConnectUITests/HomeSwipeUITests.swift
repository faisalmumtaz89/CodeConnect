import XCTest

final class HomeSwipeUITests: SwipeToRemoveUITestsBase {
    private func open(_ id: String, in app: XCUIApplication, width: CGFloat) -> CGRect {
        let cell = row(app, id)
        XCTAssertTrue(cell.waitForExistence(timeout: 20))
        let shut = cell.frame
        let start = cell.coordinate(withNormalizedOffset: CGVector(dx: 0.88, dy: 0.5))
        let end = cell.coordinate(withNormalizedOffset: CGVector(dx: 0.10, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: end)
        XCTAssertEqual(cell.frame.minX, shut.minX - width, accuracy: 2, "the swipe only reveals the actions")
        return cell.frame
    }

    private func tap(_ dx: CGFloat, past cell: CGRect, in app: XCUIApplication) {
        app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: cell.maxX + dx, dy: cell.midY)).tap()
    }

    func testAllowAnswersTheWholeCommand() { answer(at: 40, outcome: "Allowed") }

    func testDenyAnswersTheWholeCommand() { answer(at: 120, outcome: "Denied") }

    func testAnsweringOnTheMacClosesTheSwipeBeforeTheNextCommand() {
        let app = XCUIApplication()
        app.launchArguments = ["-CC_FIXTURE", "twoCommands", "-CC_FIXTURE_LATE_EVENTS", "1"]
        let signals = FixtureSignals()
        signals.arm(app)
        app.launch()

        let id = "session-fx-1"
        let cell = row(app, id)
        _ = open(id, in: app, width: 160)
        XCTAssertTrue(cell.label.contains("pwd"), cell.label)
        signals.send("late-1")
        let nextCommand = NSPredicate(format: "label CONTAINS %@", "date")
        wait(for: [XCTNSPredicateExpectation(predicate: nextCommand, object: cell)], timeout: 5)
        XCTAssertEqual(cell.frame.minX, restX, accuracy: 2, "the next command needs a fresh swipe")

        let shown = open(id, in: app, width: 160)
        tap(120, past: shown, in: app)
        assertReceipt("Denied", for: cell, in: app)
    }

    private func answer(at dx: CGFloat, outcome: String) {
        let app = XCUIApplication()
        app.launchArguments = ["-CC_FIXTURE", "antigravity"]
        app.launch()
        let id = "session-01M89BDTQGTG8HPJQ7KRK60QVR"
        let cell = row(app, id)
        let shown = open(id, in: app, width: 160)
        XCTAssertTrue(cell.label.contains("cat NOTE.txt"), cell.label)
        tap(dx, past: shown, in: app)
        assertReceipt(outcome, for: cell, in: app)
    }

    private func assertReceipt(_ outcome: String, for cell: XCUIElement, in app: XCUIApplication) {
        let closed = NSPredicate { _, _ in cell.exists && abs(cell.frame.minX) < 2 }
        wait(for: [XCTNSPredicateExpectation(predicate: closed, object: nil)], timeout: 5)
        cell.tap()
        app.buttons["approval-waiting"].tap()
        let receipt = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", outcome + ", confirmed by your computer"))
        XCTAssertTrue(receipt.firstMatch.waitForExistence(timeout: 5), "the tapped answer reached the fixture computer")
    }

    func testAMessageSummaryOpensTheWholeRequest() {
        let app = XCUIApplication()
        app.launchArguments = ["-CC_FIXTURE", "msgRead", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityM"]
        app.launch()
        let shown = open("session-01K1B3XQ8ZC0DE5FGH7JKMR3B0", in: app, width: 120)
        tap(40, past: shown, in: app)
        XCTAssertTrue(app.staticTexts["Claude asks to read a message"].waitForExistence(timeout: 8))
    }

    func testAFadedCommandOpensItsDecision() {
        let app = XCUIApplication()
        app.launchArguments = ["-CC_CODEX", "card-command-worst"]
        app.launch()
        let shown = open("session-cx-1", in: app, width: 80)
        tap(40, past: shown, in: app)
        XCTAssertTrue(app.staticTexts["Decision"].waitForExistence(timeout: 6))
        let command = app.descendants(matching: .any).matching(
            NSPredicate(format: "label CONTAINS %@", "cc-label-d.0000000000000000000 spaced.txt"))
        XCTAssertTrue(command.firstMatch.exists, "the sheet shows the command from that row")
    }

    func testAQuietLiveWorktreeOffersArchive() {
        let app = XCUIApplication()
        app.launchArguments = ["-CC_FIXTURE", "single", "-CC_FIXTURE_ARCHIVE", "live"]
        app.launch()
        let id = "session-fx-4"
        let cell = row(app, id)
        XCTAssertTrue(cell.waitForExistence(timeout: 20))
        XCTAssertTrue(cell.label.contains("Done"), cell.label)
        let shown = open(id, in: app, width: 96)
        tap(48, past: shown, in: app)
        XCTAssertTrue(app.buttons["archive.confirm"].waitForExistence(timeout: 8))
        app.buttons["Cancel"].tap()
        app.launch()
        XCTAssertTrue(cell.waitForExistence(timeout: 20))
        cell.press(forDuration: 1)
        XCTAssertTrue(app.buttons["Archive"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Remove from CodeConnect"].exists, "Remove stands under Archive")
    }

    func testAFailedWorktreeHasNoSwipe() {
        let app = XCUIApplication()
        app.launchArguments = [
            "-CC_FIXTURE", "single", "-CC_FIXTURE_ARCHIVE", "live", "-CC_OPEN", "fx-4",
            "-CC_FIXTURE_FAILED", #"{"status":503,"message":"Model unavailable"}"#,
        ]
        app.launch()
        let id = "session-fx-4"
        let cell = row(app, id)
        XCTAssertTrue(cell.waitForExistence(timeout: 20))
        XCTAssertTrue(cell.label.contains("Failed"), cell.label)
        _ = open(id, in: app, width: 0)
    }

    func testACommandHeldAtTheComputerOpensItsCard() {
        let app = XCUIApplication()
        app.launchArguments = ["-CC_FIXTURE", "antigravity", "-CC_FIXTURE_HOLD", "at_mac"]
        app.launch()
        let shown = open("session-01M89BDTQGTG8HPJQ7KRK60QVR", in: app, width: 80)
        tap(40, past: shown, in: app)
        XCTAssertTrue(app.staticTexts["Decision"].waitForExistence(timeout: 6))
    }

    func testArchiveAsksFirstAndCancelKeepsTheSameWorktreeSession() {
        let app = launchFleet(["-CC_FIXTURE_ARCHIVE", "YES"])
        revealEndedRows(app)
        liftRowsClearOfTheBar(app)
        let id = "session-01K1B3XQ8ZC0DE5FGH7JKMNP01"
        let shown = open(id, in: app, width: 96)
        let confirm = app.buttons["archive.confirm"]
        XCTAssertFalse(confirm.exists)
        tap(48, past: shown, in: app)
        XCTAssertTrue(confirm.waitForExistence(timeout: 8))
        let detail = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Removes the worktree"))
        XCTAssertTrue(detail.firstMatch.exists)
        app.buttons["Cancel"].tap()
        XCTAssertFalse(confirm.exists)
        XCTAssertTrue(row(app, id).exists)
    }
}
