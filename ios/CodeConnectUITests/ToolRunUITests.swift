import XCTest

/// A run of calls draws as one row, "Read 16 files and searched 2 times", closed until tapped; open, each
/// call follows as its own row. `fx-2` under `-CC_FIXTURE_READS 16`: 16 Reads and 2 Greps, each finished well.
final class ToolRunUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    func testARunOfReadsFoldsIntoOneRowThatOpensAndCloses() {
        let app = XCUIApplication()
        app.launchArguments = [
            "-CC_FIXTURE", "deck", "-CC_FIXTURE_READS", "16", "-CC_OPEN", "fx-2",
            "-CC_DEEPLINK", "codeconnect://session/fx-2",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryL",
        ]
        app.launch()
        let run = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "session.run.")).firstMatch
        XCTAssertTrue(run.waitForExistence(timeout: 25), "the run's row")
        XCTAssertEqual(run.label, "Read 16 files and searched 2 times")
        XCTAssertEqual(run.value as? String, "closed")
        let member = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Route7.swift")).firstMatch
        XCTAssertFalse(member.exists, "a closed run draws none of its calls")

        run.tap()
        XCTAssertTrue(member.waitForExistence(timeout: 5), "open, each call follows as its own row")
        XCTAssertEqual(run.value as? String, "open")

        run.tap()
        XCTAssertTrue(member.waitForNonExistence(timeout: 5), "closed again")
        XCTAssertEqual(run.value as? String, "closed")
    }

    /// Opening and closing each call's own details inside an open run leaves the run open. `-CC_FIXTURE_READS 1`: one
    /// Read and two Greps.
    func testClosingACallsDetailsLeavesItsRunOpen() {
        let app = XCUIApplication()
        app.launchArguments = [
            "-CC_FIXTURE", "deck", "-CC_FIXTURE_READS", "1", "-CC_OPEN", "fx-2",
            "-CC_DEEPLINK", "codeconnect://session/fx-2",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryL",
        ]
        app.launch()
        let run = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "session.run.")).firstMatch
        XCTAssertTrue(run.waitForExistence(timeout: 25), "the run's row")
        run.tap()
        // Each call's own row, by the label a tool row speaks: "Read tool call, <its file>, …".
        for (name, call) in [("Read", "Route1.swift"), ("Grep", "func route"), ("Grep", "Router(")] {
            let row = app.descendants(matching: .any).matching(
                NSPredicate(format: "label BEGINSWITH %@ AND label CONTAINS %@", "\(name) tool call", call)
            ).firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 5), call)
            // On its summary line, the top of the row: open, the row's element takes in its details too.
            let line = row.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0)).withOffset(CGVector(dx: 0, dy: 20))
            line.tap()
            sleep(1)
            line.tap()
            sleep(1)
        }
        sleep(1)
        XCTAssertEqual(run.value as? String, "open")
    }

    /// A reader at the latest stays there as the keyboard rises, with a closed run among the rows: the list keeps
    /// its tail by its rows, which a run folds 18 calls into one of.
    func testTheLatestStaysInViewAsTheKeyboardRisesOverAFoldedRun() {
        let app = XCUIApplication()
        app.launchArguments = [
            "-CC_FIXTURE", "deck", "-CC_FIXTURE_READS", "16", "-CC_OPEN", "fx-2",
            "-CC_DEEPLINK", "codeconnect://session/fx-2",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXL",
        ]
        app.launch()
        let reply = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Router.swift")).firstMatch
        XCTAssertTrue(reply.waitForExistence(timeout: 25), "the latest reply")
        // The run's waiting card is answered where the reply box stands; answering it gives the box back.
        let deny = app.buttons["Deny"]
        XCTAssertTrue(deny.waitForExistence(timeout: 10), "the waiting card")
        deny.tap()
        XCTAssertTrue(app.textViews.firstMatch.waitForExistence(timeout: 10) || app.textFields.firstMatch.exists)
        let field = app.textViews.firstMatch.exists ? app.textViews.firstMatch : app.textFields.firstMatch
        field.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10))
        sleep(2)
        XCTAssertTrue(reply.exists && reply.frame.maxY <= field.frame.minY, "the latest reply stays above the reply box")
    }
}
