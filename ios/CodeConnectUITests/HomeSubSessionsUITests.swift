import XCTest

/// A session that started sessions folds them under itself on the home: "↳ N" opens them, indented under it, each
/// without the computer its parent already shows, and a second tap folds them again. `msgLog` is ccd's recording of a
/// main (`Rebuild Settings to the new design`) with one sub-session (`Devices pane`).
final class HomeSubSessionsUITests: XCTestCase {
    private let parent = "session-01K1B3XQ8ZC0DE5FGH7JKMR3B0"
    private let child = "session-child-01K1B3XQ8ZC0DE5FGH7JKMR3B1"

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    private func row(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    /// The parent's "↳ N" control, on its second line just before its state mark: the row is one element for
    /// VoiceOver (which opens it with the row's own action), so the control is pressed where it is drawn.
    private func tapSubSessions(_ main: XCUIElement, in app: XCUIApplication) {
        let frame = main.frame
        app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: frame.maxX - 58, dy: frame.minY + frame.height * 0.68)).tap()
    }

    private func offlineFleet() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-CC_FIXTURE", "msgLog", "-CC_FIXTURE_CACHED", "120", "-CC_LINK_STATE", "unreachable"]
        app.launch()
        XCTAssertTrue(app.descendants(matching: .any)["home-offline"].waitForExistence(timeout: 25))
        return app
    }

    func testOfflineHomeOpensTheLastKnownConversation() {
        let app = offlineFleet()
        row(app, parent).tap()
        XCTAssertTrue(app.buttons["session.received.01K1B3XQ8ZC0DE5FGH7JKMS001.opens"].waitForExistence(timeout: 5))
    }

    func testOfflineHomeUnfoldsAndFoldsSubSessions() {
        let app = offlineFleet()
        let main = row(app, parent)
        tapSubSessions(main, in: app)
        XCTAssertTrue(row(app, child).waitForExistence(timeout: 5))
        tapSubSessions(main, in: app)
        XCTAssertTrue(row(app, child).waitForNonExistence(timeout: 5))
    }

    func testSubSessionsOpenUnderTheirParentAndFoldAgain() {
        let app = XCUIApplication()
        app.launchArguments = ["-CC_FIXTURE", "msgLog", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryL"]
        app.launch()

        let main = row(app, parent)
        XCTAssertTrue(main.waitForExistence(timeout: 25), "the main session's row")
        XCTAssertTrue(main.label.contains("1 sub-session"), "the parent counts its sub-session: \(main.label)")
        XCTAssertFalse(row(app, child).exists, "folded by default")

        tapSubSessions(main, in: app)
        let devices = row(app, child)
        XCTAssertTrue(devices.waitForExistence(timeout: 5), "the sub-session opens under its parent")
        XCTAssertGreaterThan(devices.frame.minY, main.frame.minY, "under its parent")
        XCTAssertFalse(devices.label.contains(", on "), "it drops the computer its parent shows: \(devices.label)")

        tapSubSessions(main, in: app)
        XCTAssertTrue(devices.waitForNonExistence(timeout: 5), "a second tap folds it again")
    }

    func testAFinishedWorktreeShowsItsRepositoryUnderItsParent() {
        let app = XCUIApplication()
        app.launchArguments = ["-CC_FIXTURE", "started", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryL"]
        app.launch()
        let main = row(app, "session-01M8MJ3MDP3NKB2YANVZCE93SF")
        XCTAssertTrue(main.waitForExistence(timeout: 25))
        XCTAssertTrue(main.label.contains("2 sub-sessions"), main.label)
        let alpha = row(app, "session-child-01M8MJ3QEGG47JQZSJ6ESY8RA4")
        XCTAssertFalse(alpha.exists)
        tapSubSessions(main, in: app)
        XCTAssertTrue(alpha.waitForExistence(timeout: 5))
        XCTAssertGreaterThan(alpha.frame.minY, main.frame.minY)
        XCTAssertTrue(alpha.label.contains("p-claude-3-keep"), alpha.label)
        XCTAssertFalse(alpha.label.contains(", on "), alpha.label)
    }
}
