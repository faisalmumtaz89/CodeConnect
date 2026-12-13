import XCTest

/// "Show N more lines" on a tool's output at the tail keeps the reader where they were.
///
/// The output's top is above the screen when its "Show N more lines" is tapped at the tail. The remainder opens in a
/// full-screen sheet, and closing it with Done leaves the timeline as it was: line 1 of the output is where the reader
/// saw it, not carried off to the last line.
///
/// Scrolling is coordinate drags in the trailing margin, for the reasons
/// `SessionFollowUITests` gives.
final class SessionShowAllUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    func testShowAllAtTheTailKeepsLineOneWhereItWas() {
        let app = XCUIApplication()
        app.launchArguments = [
            "-CC_FIXTURE", "longOutput",
            "-CC_DEEPLINK", "codeconnect://session/fx-5",
            // The fixture holds its last event back until `late-1`, which this test never sends: the tail it
            // reads is the one the tap finds.
            "-CC_FIXTURE_LATE_EVENTS", "1",
        ]
        let signals = FixtureSignals()
        signals.arm(app)
        app.launch()
        let timeline = app.collectionViews["session-timeline"]
        XCTAssertTrue(timeline.waitForExistence(timeout: 20))
        // The command is the last call of a folded run: open it, which leaves the tail, then go down to it.
        app.openToolRuns()

        // Open the command's output, then come back to the tail by hand.
        let row = app.buttons.matching(
            NSPredicate(format: "label CONTAINS %@", "cargo test soak")).firstMatch
        for _ in 0..<8 where !(row.exists && row.isHittable) { timeline.swipeUp(velocity: .slow) }
        XCTAssertTrue(row.waitForExistence(timeout: 10), "the fixture's command is the tail row")
        row.tap()
        for _ in 0..<8 {
            drag(timeline, fromY: 0.65, toY: 0.15)
        }

        // The same output wraps to a different line count at each available width.
        let more = timeline.buttons.matching(NSPredicate(format: "label MATCHES[c] 'show [0-9]+ more lines'")).firstMatch
        let lineOne = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "pass_01 ")).firstMatch
        let later = app.buttons.matching(
            NSPredicate(format: "label CONTAINS %@", "./soak/report.sh")).firstMatch
        XCTAssertTrue(
            waitUntil(timeout: 5) {
                more.exists && more.isHittable
                    && more.frame.maxY <= timeline.frame.maxY
            },
            "at the tail, the output's \"Show N more lines\" is on screen")
        XCTAssertTrue(lineOne.exists, "the output's first line is laid out")
        let before = lineOne.frame.minY
        XCTAssertLessThan(
            before, timeline.frame.minY,
            "the output's top is above the screen, the geometry this test is about")
        XCTAssertFalse(later.exists, "the tap comes before the held-back event")

        more.tap()
        let done = app.buttons["session.detail.sheet.done"]
        XCTAssertTrue(done.waitForExistence(timeout: 5), "the sheet opens with its Done")
        done.tap()
        XCTAssertTrue(
            waitUntil(timeout: 5) { !done.exists },
            "Done closes the sheet")

        XCTAssertTrue(lineOne.exists, "line 1 is still laid out")
        XCTAssertEqual(
            lineOne.frame.minY, before, accuracy: 1,
            "line 1 stays where the reader saw it, not carried off to the last line")
    }

    private func drag(_ timeline: XCUIElement, fromY: CGFloat, toY: CGFloat) {
        let start = timeline.coordinate(withNormalizedOffset: CGVector(dx: 0.97, dy: fromY))
        let end = timeline.coordinate(withNormalizedOffset: CGVector(dx: 0.97, dy: toY))
        start.press(
            forDuration: 0.05, thenDragTo: end,
            withVelocity: .default, thenHoldForDuration: 0.25)
    }

    private func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        }
        return condition()
    }
}
