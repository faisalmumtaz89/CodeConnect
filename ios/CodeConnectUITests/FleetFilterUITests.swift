import XCTest

/// A list narrowed to one computer holds that computer's sessions and nothing else: none of the other computer's rows.
final class FleetFilterUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    private let second = "build-server-eu-west-1"

    /// A session's row, by the title its label starts with.
    private func card(_ name: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", "\(name),")).firstMatch
    }

    func testANarrowedListHoldsOnlyItsComputersRuns() {
        let app = XCUIApplication()
        app.launchArguments = [
            "-CC_FIXTURE", "deck",
            "-CC_FIXTURE_SECOND_MACHINE", second, "-CC_FIXTURE_SECOND_LIVE", "YES",
            "-CC_FILTER", second,
        ]
        app.launch()

        XCTAssertTrue(card("ml-eval", in: app).waitForExistence(timeout: 20), "the list narrowed to the second computer")
        XCTAssertEqual(app.buttons["fleet-filter-menu"].label, second, "the header names the computer shown")
        XCTAssertTrue(card("ml-eval", in: app).exists, "the second computer's project")
        XCTAssertFalse(card("app-1", in: app).exists, "the first computer's project is not in the list")

        let elsewhere = app.buttons["fleet-elsewhere"]
        XCTAssertEqual(elsewhere.label, "3 need you on other computers", "what waits elsewhere, counted")
        elsewhere.tap()
        XCTAssertTrue(card("app-1", in: app).waitForExistence(timeout: 5), "every session again")
        XCTAssertEqual(app.buttons["fleet-filter-menu"].label, "All computers")

        app.buttons["fleet-filter-menu"].tap()
        let second = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", self.second)).firstMatch
        XCTAssertTrue(second.waitForExistence(timeout: 5), "the menu's second computer")
        let hittable = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hittable == true"), object: second)
        XCTAssertEqual(XCTWaiter.wait(for: [hittable], timeout: 5), .completed)
        second.tap()
        XCTAssertTrue(card("app-1", in: app).waitForNonExistence(timeout: 5), "narrowed again from the menu")
    }

    /// A computer with no sessions, here one that is not answering: its empty line under the header, and still none of
    /// the other computer's rows.
    func testANarrowedListOfNoRunsShowsNoOtherCards() {
        let app = XCUIApplication()
        app.launchArguments = [
            "-CC_FIXTURE", "deck",
            "-CC_FIXTURE_SECOND_MACHINE", second, "-CC_FILTER", second,
        ]
        app.launch()

        let empty = app.staticTexts["None on \(second)"]
        XCTAssertTrue(empty.waitForExistence(timeout: 20), "the narrowed list's empty line")
        XCTAssertEqual(app.buttons["fleet-filter-menu"].label, second, "the header names the computer shown")
        XCTAssertFalse(card("app-1", in: app).exists, "the first computer's project is not in the list")
        XCTAssertTrue(app.buttons["fleet-elsewhere"].exists, "what waits elsewhere still shows")
    }
}

extension FleetFilterUITests {
    func testComputerChoicesOpenBelowTheirHeading() {
        let app = XCUIApplication()
        app.launchArguments = ["-CC_FIXTURE", "deck", "-CC_FIXTURE_SECOND_MACHINE", second]
        app.launch()
        let heading = app.buttons["fleet-filter-menu"]
        XCTAssertTrue(heading.waitForExistence(timeout: 15))
        let bottom = heading.frame.maxY
        heading.tap()
        let all = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'All computers' AND identifier != 'fleet-filter-menu'")).firstMatch
        XCTAssertTrue(all.waitForExistence(timeout: 5))
        XCTAssertGreaterThanOrEqual(all.frame.minY, bottom - 1)
        app.buttons["Computers"].tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 10))
    }
}
