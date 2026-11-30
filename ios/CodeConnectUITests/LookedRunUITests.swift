import XCTest

/// A run of calls that only looked draws as one row, "Read 16 files, searched 2 times", closed until tapped; open, each
/// call follows as its own row. `fx-2` under `-CC_FIXTURE_READS 16`: 16 Reads and 2 Greps, each finished well.
final class LookedRunUITests: XCTestCase {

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
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "session.looked.")).firstMatch
        XCTAssertTrue(run.waitForExistence(timeout: 25), "the run's row")
        XCTAssertEqual(run.label, "Read 16 files, searched 2 times")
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
        let field = app.textViews.firstMatch.exists ? app.textViews.firstMatch : app.textFields.firstMatch
        field.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10))
        sleep(2)
        XCTAssertTrue(reply.exists && reply.frame.maxY <= field.frame.minY, "the latest reply stays above the reply box")
    }
}
