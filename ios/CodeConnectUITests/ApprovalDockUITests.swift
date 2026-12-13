import XCTest

/// A waiting approval is answered where the reply box stands: Deny and Allow in the dock, the next waiting one taking
/// the dock when the first is answered. The fixture's computer confirms each answer at once and sends no ending of its
/// own, so a confirmed request leaves the dock while its row still waits for the computer's word.
final class ApprovalDockUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    private func launch() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = [
            "-CC_FIXTURE", "deck", "-CC_FIXTURE_APPROVALS", "TWO", "-CC_DEEPLINK", "codeconnect://session/fx-2",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryM",
        ]
        app.launch()
        return app
    }

    private func said(_ app: XCUIApplication, _ fragment: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", fragment)).firstMatch
    }

    /// Deny answers the first request and the second takes the dock; Allow answers the second and the dock gives the
    /// reply box back. The first request's decision card then says what was sent for each.
    func testDenyAndAllowAnswerFromTheDock() {
        let app = launch()
        let deny = app.buttons["Deny"]
        let allow = app.buttons["Allow"]
        XCTAssertTrue(deny.waitForExistence(timeout: 30), "the dock holds the first waiting request")
        XCTAssertTrue(allow.exists)
        XCTAssertTrue(said(app, "1 more waiting").exists, "the request behind it is counted")
        XCTAssertTrue(
            app.descendants(matching: .any)["approval-dock"].staticTexts["Claude asks to use Edit"].exists,
            "the dock says what it asks")

        deny.tap()
        XCTAssertTrue(
            app.descendants(matching: .any)["approval-dock"].descendants(matching: .any).matching(
                NSPredicate(format: "label CONTAINS 'git push origin fix-settings-router'")
            ).firstMatch.waitForExistence(timeout: 15),
            "the next request docks")
        XCTAssertFalse(said(app, "1 more waiting").exists, "nothing waits behind the last one")

        allow.tap()
        XCTAssertFalse(
            app.descendants(matching: .any)["approval-dock"].waitForExistence(timeout: 3),
            "no request is left to answer, so the dock is gone")
        XCTAssertTrue(app.textFields.firstMatch.waitForExistence(timeout: 10), "the reply box is back")

        let waiting = app.buttons.matching(identifier: "approval-waiting")
        XCTAssertEqual(waiting.count, 2, "each request's row still waits for the computer's word")
        waiting.element(boundBy: 0).tap()
        XCTAssertTrue(
            said(app, "Denied, confirmed by").waitForExistence(timeout: 10), "the Edit went to the computer as a Deny")
    }

    /// A card that offers it has Allow for This Session across the dock, above Deny and Allow, with the rule it grants;
    /// it answers the request as a session grant, and the next takes the dock.
    func testAllowForThisSessionAnswersFromTheDock() {
        let app = launch()
        let dock = app.descendants(matching: .any)["approval-dock"]
        XCTAssertTrue(app.buttons["Deny"].waitForExistence(timeout: 30))
        XCTAssertFalse(dock.buttons["Allow for This Session"].exists, "the Edit card does not offer it")
        app.buttons["Deny"].tap()

        let session = dock.buttons["Allow for This Session"]
        XCTAssertTrue(session.waitForExistence(timeout: 15), "the push card offers it")
        XCTAssertTrue(dock.staticTexts["Allowing for this session grants Bash(git push:*)"].exists, "it says what it grants")
        let (deny, allow) = (dock.buttons["Deny"], dock.buttons["Allow"])
        XCTAssertLessThan(session.frame.maxY, deny.frame.minY, "the grant is the row above Deny and Allow")
        XCTAssertEqual(deny.frame.minY, allow.frame.minY, accuracy: 1)
        XCTAssertEqual(session.frame.minX, deny.frame.minX, accuracy: 1)
        XCTAssertEqual(session.frame.maxX, allow.frame.maxX, accuracy: 1)

        session.tap()
        XCTAssertFalse(dock.waitForExistence(timeout: 3), "the request is answered, so the dock is gone")
        let waiting = app.buttons.matching(identifier: "approval-waiting")
        XCTAssertEqual(waiting.count, 2)
        waiting.element(boundBy: 1).tap()
        XCTAssertTrue(
            said(app, "Allowed for this session, confirmed by").waitForExistence(timeout: 10),
            "the push went to the computer as a session grant")
    }
}
