import XCTest

/// A session's ask to start sessions, on the phone (board 49, pick 1 A; FIX-RULES P4 and pick 4 B). `startAsk` is the
/// recorded run whose ask waits; `askKept` is the same ask after ccd's own Keep in This Session, answered on a Mac.
final class StartAskUITests: XCTestCase {

    private let main = "01M8MJ3MDP3NKB2YANVZCE93SF"

    override func setUpWithError() throws {
        continueAfterFailure = true
    }

    private func launch(_ fixture: String, deeplink: String? = nil, link: String? = nil) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = [
            "-CC_FIXTURE", fixture, "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryL",
        ]
        if let deeplink { app.launchArguments += ["-CC_DEEPLINK", deeplink] }
        if let link { app.launchArguments += ["-CC_LINK_STATE", link] }
        app.launch()
        return app
    }

    private func labelled(_ app: XCUIApplication, beginningWith words: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", words)).firstMatch
    }

    /// The waiting main's list row names the ask, with no tool name and no risk tag.
    func testTheListRowNamesTheAsk() {
        let app = launch("startAsk")
        let row = app.buttons["session-\(main)"]
        XCTAssertTrue(row.waitForExistence(timeout: 25), "the waiting main's row")
        XCTAssertTrue(row.label.contains("Start 2 sessions?"), row.label)
        XCTAssertFalse(row.label.contains("sessions_start"), row.label)
        XCTAssertFalse(row.label.contains("MEDIUM"), row.label)
        XCTAssertFalse(row.label.contains("risk"), "no risk spoken: \(row.label)")
        XCTAssertTrue(app.descendants(matching: .any)["deck-bar"].exists, "the Deck's bar, for an ask alone")
    }

    /// A stale link closes Keep and Start, as it closes every answer.
    func testAStaleLinkClosesTheAsksAnswers() {
        let app = launch("startAsk", deeplink: "codeconnect://session/\(main)", link: "stale")
        let row = labelled(app, beginningWith: "Start 2 sessions?")
        XCTAssertTrue(row.waitForExistence(timeout: 25), "the ask's row")
        row.buttons["Review"].tap()
        let start = app.buttons["Start 2 Sessions"]
        XCTAssertTrue(start.waitForExistence(timeout: 10), "Start")
        XCTAssertFalse(start.isEnabled, "Start, on a stale link")
        XCTAssertFalse(app.buttons["Keep in This Session"].isEnabled, "Keep, on a stale link")
    }

    /// The ask's row reads as the ask, and its sheet holds the whole ask and its two answers, with no risk tag and no
    /// Deny with a reason.
    func testTheSheetHoldsTheWholeAskAndItsTwoAnswers() {
        let app = launch("startAsk", deeplink: "codeconnect://session/\(main)")
        let row = labelled(app, beginningWith: "Start 2 sessions?")
        XCTAssertTrue(row.waitForExistence(timeout: 25), "the ask's row")
        row.buttons["Review"].tap()
        let start = app.buttons["Start 2 Sessions"]
        XCTAssertTrue(start.waitForExistence(timeout: 10), "Start")
        XCTAssertTrue(start.isEnabled, "Start works at once")
        XCTAssertTrue(app.buttons["Keep in This Session"].exists, "Keep in This Session")
        XCTAssertTrue(app.staticTexts["Start 2 sessions?"].exists, "the heading")
        XCTAssertTrue(app.staticTexts["Starts from f6719fa on cc/settings"].exists, "the reviewed commit")
        XCTAssertTrue(labelled(app, beginningWith: "alpha").exists, "the first session")
        XCTAssertFalse(app.buttons["Deny with a reason"].exists)
        XCTAssertFalse(labelled(app, beginningWith: "Risk").exists, "no risk tag")
        XCTAssertFalse(labelled(app, beginningWith: "Claude asks to use").exists, "no tool heading")
    }

    /// The conversation draws no `sessions_start` call: the ask stands in for it (P3).
    func testTheConversationDrawsNoStartCall() {
        let app = launch("startAsk", deeplink: "codeconnect://session/\(main)")
        XCTAssertTrue(labelled(app, beginningWith: "Start 2 sessions?").waitForExistence(timeout: 25), "the ask's row")
        XCTAssertFalse(labelled(app, beginningWith: "mcp__codeconnect__sessions_start").exists)
    }

    /// Kept in the session on a Mac, the ask's row says so, and not "Denied".
    func testAKeptAsksRowSaysNothingStartedAndWhere() {
        let app = launch("askKept", deeplink: "codeconnect://session/\(main)")
        let row = labelled(app, beginningWith: "Start 2 sessions?")
        XCTAssertTrue(row.waitForExistence(timeout: 25), "the kept ask's row")
        XCTAssertTrue(row.label.contains("Nothing started · kept in this session from a Mac"), row.label)
        XCTAssertFalse(row.label.contains("Denied"), row.label)
    }
}
