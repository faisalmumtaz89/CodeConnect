import XCTest

/// `SwipeToRemoveUITests`'s tests that measure time: the band's expansion against a ceiling, and its calibration.
/// They have a class of their own, the serial rule's (ios/README.md).
final class SwipeToRemoveSerialUITests: SwipeToRemoveUITestsBase {
    /// The worst real fleet on record: 45 ended runs, every one materialized
    /// the moment the band expands (its VStack is deliberately eager). A smoke
    /// ceiling, not a benchmark — XCUITest wall-clock includes quiescence waits
    /// and the 180ms expansion animation, and Apple's own guidance is that
    /// responsiveness is proven with on-device profiling, not a simulator. What
    /// this catches is the failure worth catching in CI: expansion degrading
    /// from "an animation" to "a stall".
    func testExpandingFortyFiveEndedRowsIsNotAStall() {
        let app = XCUIApplication()
        app.launchArguments = ["-CC_FIXTURE", "ended45"]
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 30))

        let show = app.buttons.matching(NSPredicate(format: "label ENDSWITH %@", " more in Done")).firstMatch
        XCTAssertTrue(show.waitForExistence(timeout: 20))
        let rows = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "session-01K1B3XQ"))

        // Done opens 25 at a time: the first reveal is the 25 rows timed; a second lists all 45.
        show.scrollClearOfTheBar(in: app)
        let before = show.label
        let started = Date()
        show.tap()
        let next = app.buttons.matching(
            NSPredicate(format: "label ENDSWITH %@ AND label != %@", " more in Done", before)
        ).firstMatch
        XCTAssertTrue(next.waitForExistence(timeout: 5), "Done opened 25 more")
        let elapsed = Date().timeIntervalSince(started)
        next.scrollClearOfTheBar(in: app)
        next.tap()
        XCTAssertTrue(app.buttons["Show fewer"].waitForExistence(timeout: 5), "Done opened to its end")
        let deadline = Date().addingTimeInterval(5)
        while rows.count < 45, Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
        XCTAssertEqual(rows.count, 45, "45 ended rows must all exist once Done is opened; the list is eager")
        print("MEASURE ended45 first reveal (25 rows) wall-clock: \(Int(elapsed * 1000))ms")
        XCTAssertLessThan(elapsed, 3.0, "opening Done degraded from an animation to a stall")
    }

    /// The control for the measurement above: identical instrument, 8 rows.
    /// The difference between the two isolates the marginal cost of 37 extra
    /// rows from the harness's own overhead (existence queries, quiescence,
    /// the fixed 180ms animation).
    func testExpandingEightRowsCalibratesTheInstrument() {
        let app = launchFleet()
        let show = app.buttons.matching(NSPredicate(format: "label ENDSWITH %@", " more in Done")).firstMatch
        XCTAssertTrue(show.waitForExistence(timeout: 20))
        let last = "session-01K1B3XQ8ZC0DE5FGH7JKMNP07"

        show.scrollClearOfTheBar(in: app)
        let started = Date()
        show.tap()
        XCTAssertTrue(row(app, last).waitForExistence(timeout: 5))
        let elapsed = Date().timeIntervalSince(started)
        print("MEASURE ended8 expansion wall-clock: \(Int(elapsed * 1000))ms")
    }
}
