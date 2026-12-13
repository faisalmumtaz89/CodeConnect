import XCTest

/// A run of calls draws as one row, "Read 16 files and searched 2 times", closed until tapped; open, its latest five
/// calls follow as their own rows, and "Show all 18 calls" lists the rest. `fx-2` under `-CC_FIXTURE_READS 16`: 16 Reads
/// and 2 Greps, each finished well.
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
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "session.group.fold.")).firstMatch
        XCTAssertTrue(run.waitForExistence(timeout: 25), "the run's row")
        XCTAssertEqual(run.label, "Read 16 files and searched 2 times")
        XCTAssertEqual(run.value as? String, "Collapsed")
        func call(_ file: String) -> XCUIElement {
            app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", "Read \(file)")).firstMatch
        }
        XCTAssertFalse(call("Route16.swift").exists, "a closed run draws none of its calls")

        run.tap()
        XCTAssertTrue(call("Route16.swift").waitForExistence(timeout: 5), "open, its latest calls follow as their own rows")
        XCTAssertFalse(call("Route7.swift").exists, "the latest five, not all eighteen")
        XCTAssertEqual(run.value as? String, "Open")
        let all = app.buttons["Show all 18 calls"]
        XCTAssertTrue(all.exists, "the row that lists the rest")
        all.tap()
        XCTAssertTrue(call("Route7.swift").waitForExistence(timeout: 5), "Show all lists every call")

        run.tap()
        XCTAssertTrue(call("Route7.swift").waitForNonExistence(timeout: 5), "closed again")
        XCTAssertEqual(run.value as? String, "Collapsed")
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
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "session.group.fold.")).firstMatch
        XCTAssertTrue(run.waitForExistence(timeout: 25), "the run's row")
        run.tap()
        // Each call's own row, by the label it speaks: "Read Route1.swift", "Searched func route".
        for call in ["Read Route1.swift", "Searched func route", "Searched Router("] {
            let row = app.descendants(matching: .any).matching(
                NSPredicate(format: "identifier BEGINSWITH 'session.tool.' AND label BEGINSWITH %@", call)
            ).firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 5), call)
            row.tap()
            XCTAssertEqual(row.value as? String, "Open", call)
            row.tap()
            XCTAssertEqual(row.value as? String, "Collapsed", call)
        }
        XCTAssertEqual(run.value as? String, "Open")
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
