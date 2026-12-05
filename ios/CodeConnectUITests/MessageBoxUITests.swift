import XCTest

/// Messages between sessions on the phone (Release 4; FIX-RULES P2): a brief and every report sit in the received box,
/// from its session, with how a report's turn ended and when; a message the session sent is one row at its latest
/// state; the mail calls and wakes that carried them draw nothing; and a report whose read was denied draws nothing.
/// `msgLog` and `msgLogDenied` are ccd's recorded log (`r4-mail.json`); `reported` and `started` are the R3 recording.
final class MessageBoxUITests: XCTestCase {

    private let main = "01K1B3XQ8ZC0DE5FGH7JKMR3B0"
    private let report = "01K1B3XQ8ZC0DE5FGH7JKMS001"

    override func setUpWithError() throws {
        continueAfterFailure = true
    }

    private func launch(_ fixture: String, _ key: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = [
            "-CC_FIXTURE", fixture, "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryL",
            "-CC_DEEPLINK", "codeconnect://session/\(key)",
        ]
        app.launch()
        return app
    }

    private func any(_ app: XCUIApplication, _ format: String, _ value: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: format, value)).firstMatch
    }

    /// A report sits in its message's box, once; a sent message is its row; no mail call or wake is drawn.
    func testAReportIsItsMessagesBoxAndTheMailCallsAreGone() {
        let app = launch("msgLog", main)
        let header = app.buttons["session.received.\(report).opens"]
        XCTAssertTrue(header.waitForExistence(timeout: 25), "the report's box")
        XCTAssertTrue(header.label.hasPrefix("From “Devices pane” · Finished · "), header.label)
        XCTAssertEqual(
            app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'From “Devices pane”'")).count, 1, "the report once")
        XCTAssertEqual(app.staticTexts.matching(NSPredicate(format: "label == 'Done: the devices pane.'")).count, 1)
        let sent = any(app, "identifier == %@", "session.sent.01K1B3XQ8ZC0DE5FGH7JKMS003")
        XCTAssertTrue(sent.waitForExistence(timeout: 5), "the sent message's row")
        XCTAssertTrue(sent.label.hasPrefix("Message to “Retry the router” · Delivered "), sent.label)
        // Its recipient and state don't fit one line, so the state goes under the recipient: the row is a line taller
        // than one whose recipient and state do ("Message to a session · Not sent"), each with a one-line text.
        let oneLine = any(app, "identifier == %@", "session.sent.01K1B3XQ8ZC0DE5FGH7JKMS005")
        XCTAssertTrue(oneLine.waitForExistence(timeout: 5), "the row that fits one line")
        XCTAssertGreaterThan(sent.frame.height, oneLine.frame.height + 10, "the state under a recipient kept whole")
        XCTAssertFalse(any(app, "label CONTAINS %@", "msg_read").exists, "no mail call")
        XCTAssertFalse(any(app, "label BEGINSWITH %@", "Reading CodeConnect messages").exists, "no wake")
    }

    func testSentMessageBodyOpensItsRecipient() {
        let app = launch("msgLog", main)
        let receipt = app.buttons["session.sent.01K1B3XQ8ZC0DE5FGH7JKMS003"]
        XCTAssertTrue(receipt.waitForExistence(timeout: 15))
        XCTAssertEqual(receipt.value as? String, "Retry the router on 5xx?")
        print("Sent recipient button", receipt.frame, "value", receipt.value ?? "")
        let body = app.staticTexts["Retry the router on 5xx?"].firstMatch
        if body.exists {
            XCTAssertTrue(receipt.frame.contains(CGPoint(x: body.frame.midX, y: body.frame.midY)))
            body.tap()
        } else {
            receipt.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.75)).tap()
        }
        let title = app.otherElements.matching(
            NSPredicate(format: "identifier == 'session-title' AND label BEGINSWITH %@", "Retry the router")
        ).firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 10))
    }

    /// A report whose read was denied never reached the main: nothing is drawn for it.
    func testAReportWhoseReadWasDeniedDrawsNothing() {
        let app = launch("msgLogDenied", main)
        XCTAssertTrue(app.otherElements["session-title"].waitForExistence(timeout: 25))
        XCTAssertTrue(app.buttons["session.received.01K1B3XQ8ZC0DE5FGH7JKMS000.opens"].waitForExistence(timeout: 10))
        XCTAssertFalse(any(app, "label BEGINSWITH %@", "From “Devices pane”").exists)
        XCTAssertFalse(any(app, "label CONTAINS %@", "Done: the devices pane.").exists, "the report's words")
    }

    /// A report from before messages named their id is a box too.
    func testAnEarlierReportIsABox() {
        let app = launch("reported", "01M8MJ3MDP3NKB2YANVZCE93SF")
        let header = any(app, "label BEGINSWITH %@", "From “alpha” · Finished · ")
        XCTAssertTrue(header.waitForExistence(timeout: 25), "the report's box")
    }

    /// A finished main shows its project and computer. Open it to read who reported back.
    func testOpeningAFinishedMainShowsItsReportsSender() {
        let app = XCUIApplication()
        app.launchArguments = ["-CC_FIXTURE", "reported", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryL"]
        app.launch()
        let row = app.buttons["session-01M8MJ3MDP3NKB2YANVZCE93SF"]
        XCTAssertTrue(row.waitForExistence(timeout: 25), "the main's row")
        XCTAssertTrue(row.label.contains("Done, p-claude-3-keep, on Mac Studio"), row.label)
        row.tap()
        let header = any(app, "label BEGINSWITH %@", "From “alpha” · Finished · ")
        XCTAssertTrue(header.waitForExistence(timeout: 10), "the report names its sender")
    }

    /// A started session opens with who started it, at one time, and its brief in the box, from its main, never YOU.
    func testAStartedSessionsBriefIsFromItsMain() {
        let app = launch("started", "01M8MJ3QEGG47JQZSJ6ESY8RA4")
        let line = app.descendants(matching: .any)["session.startedByLine"]
        XCTAssertTrue(line.waitForExistence(timeout: 25), "the opening line")
        XCTAssertTrue(line.label.hasPrefix("Started by “KIT-MAIN pass 3: start two sessions.” · you approved at "), line.label)
        // The sender by its short title, as the Mac's brief box names it.
        XCTAssertTrue(any(app, "label BEGINSWITH %@", "From “KIT-MAIN pass 3:”").exists, "the brief")
        XCTAssertFalse(app.staticTexts["YOU"].exists, "no YOU on the brief")
    }
}
