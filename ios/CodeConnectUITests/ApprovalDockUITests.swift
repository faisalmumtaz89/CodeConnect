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

    /// The first request, an Edit, offers Deny and Review: a file change is allowed on its decision card, which shows
    /// the change. Deny answers it and the second takes the dock; Allow answers the second and the dock gives the reply
    /// box back. The first request's decision card then says what was sent for each.
    func testDenyAndAllowAnswerFromTheDock() {
        let app = launch()
        let dock = app.descendants(matching: .any)["approval-dock"]
        let deny = dock.buttons["Deny"]
        let allow = dock.buttons["Allow"]
        XCTAssertTrue(deny.waitForExistence(timeout: 30), "the dock holds the first waiting request")
        XCTAssertTrue(dock.staticTexts["Claude asks to use Edit"].exists, "the dock says what it asks")
        XCTAssertTrue(dock.buttons["Review"].exists, "a file change opens its decision card")
        XCTAssertFalse(allow.exists, "a file change is not allowed from the dock")
        XCTAssertTrue(said(app, "1 more waiting").exists, "the request behind it is counted")

        deny.tap()
        XCTAssertTrue(
            dock.descendants(matching: .any).matching(
                NSPredicate(format: "label CONTAINS 'git push origin fix-settings-router'")
            ).firstMatch.waitForExistence(timeout: 15),
            "the next request docks")
        XCTAssertFalse(said(app, "1 more waiting").exists, "nothing waits behind the last one")
        XCTAssertTrue(allow.exists, "the push offers Allow")

        allow.tap()
        XCTAssertFalse(dock.waitForExistence(timeout: 3), "no request is left to answer, so the dock is gone")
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

    /// While the computer is out of reach the dock's answers wait and say why once, as the decision card does: under
    /// Allow, since what stops Deny stops Allow; beside Review, under Deny. Must-fail: cbc8f4fa says it under Deny and
    /// under Allow.
    func testAnOfflineComputerIsSaidOnceInTheDock() {
        for (session, approvals, beside) in [("fx-1", [String](), "Allow"), ("fx-2", ["-CC_FIXTURE_APPROVALS", "TWO"], "Review")] {
            let app = XCUIApplication()
            app.launchArguments = [
                "-CC_FIXTURE", "deck", "-CC_FIXTURE_LINK", "offline", "-CC_DEEPLINK", "codeconnect://session/\(session)",
                "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryM",
            ] + approvals
            app.launch()
            let dock = app.descendants(matching: .any)["approval-dock"]
            XCTAssertTrue(dock.buttons[beside].waitForExistence(timeout: 30), "the dock holds \(session)'s request")
            XCTAssertFalse(dock.buttons["Deny"].isEnabled, "Deny waits for the computer")
            let why = dock.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", "Can’t reach"))
            XCTAssertEqual(why.count, 1, "beside \(beside), the reason is said once")
            app.terminate()
        }
    }
}
